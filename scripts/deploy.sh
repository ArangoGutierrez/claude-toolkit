#!/usr/bin/env bash
set -euo pipefail

# A git hook exports GIT_DIR and the like for its own repo; this script asks others.
for var in $(git rev-parse --local-env-vars 2>/dev/null); do unset "$var"; done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- Exclude lists (runtime data, not config) ---

CLAUDE_EXCLUDES=(
  .git/
  .DS_Store
  debug/
  projects/
  teams/
  tasks/
  todos/
  cache/
  file-history/
  session-env/
  shell-snapshots/
  paste-cache/
  telemetry/
  backups/
  ide/
  plans/
  history.jsonl
  stats-cache.json
  plugins/cache/
  plugins/known_marketplaces.json
  plugins/marketplaces/
  settings.local.json
  settings.json
  mcp-needs-auth-cache.json
  policy-limits.json
  remote-settings.json
  plugins/.last_inuse_sweep
  plugins/installed_plugins.json
  # Generated, never authored. Unanchored so it matches at ANY depth:
  # skills/*/__pycache__ was reported as deploy drift on every run.
  __pycache__/
  .pytest_cache/
  # The programs and run state the Claude desktop app keeps for sessions over
  # ssh. Anchored: a skill may be named "remote".
  /remote/
)

# Backup scope is config only. Runtime data that regenerates (venvs, caches,
# shell snapshots, file history) and session transcripts (projects/, the
# largest part of ~/.claude) stay out of the pre-deploy tarball. Bare names
# match at any depth in both archive roots (.claude and .cursor).
BACKUP_EXCLUDES=(
  panel/.venv
  .pytest_cache
  __pycache__
  cache
  shell-snapshots
  paste-cache
  file-history
  projects
  # IDE lock and socket state; a sandboxed reader is denied it, which made tar
  # abort the whole backup.
  ide
  # Cursor's installed extensions and MCP server packages, and its local
  # ai-tracking database: Cursor reinstalls or regenerates them, so they are
  # not config. About 0.8 GB uncompressed on 2026-12-03, most of each backup.
  .cursor/extensions
  .cursor/mcp-servers
  .cursor/ai-tracking
  # The Claude desktop app's own programs and run state for sessions over ssh;
  # the app installs them again. About 1 GB uncompressed on one such machine on
  # 2026-12-24, most of each backup there. Not a bare "remote": a skill may
  # have that name.
  .claude/remote
)

# Keep the newest BACKUP_KEEP backup tarballs; older ones are deleted once a new
# one is written. Before this every deploy added 30 MB to 1.3 GB and nothing
# removed them (7.6 GB on 2026-12-03). DOTFILES_BACKUP_KEEP overrides; 0 keeps all.
BACKUP_KEEP="${DOTFILES_BACKUP_KEEP:-10}"

# The tar that writes the backup; the tests point DOTFILES_BACKUP_TAR at a stub.
# GNU tar (Linux) and bsdtar (macOS) give exit 1 different meanings, so
# do_backup reads its --version to tell them apart.
BACKUP_TAR="${DOTFILES_BACKUP_TAR:-/usr/bin/tar}"

CURSOR_EXCLUDES=(
  .git/
  .DS_Store
  extensions/
  projects/
  ai-tracking/
  snapshots/
  ide_state.json
  argv.json
  unified_repo_list.json
  worktrees/
  blocklist
  .deploy-version
  docs/
  skills/
)

# --- Overlay exclusions (a local overlay repo owns its tracked .claude and .cursor paths) ---
# scripts/deploy-overlay.local (untracked; see .gitignore) holds ONE line: the
# absolute path of a sibling repo whose tracked .claude/ and .cursor/ paths must
# never be deployed from THIS repo (the overlay owns them). The exclusion set is
# computed LIVE from the overlay's git index at deploy time — never a
# snapshot. Fail-closed: a configured-but-unresolvable overlay aborts the
# deploy (exit 4); an absent pointer is a no-op (upstream-only installs).
#
# Tracking alone cannot express a DELETION: an overlay that removes a file
# stops tracking it, which drops its exclusion, so this repo deploys its own
# copy back and the deletion undoes itself. The overlay declares the deletions
# it means in a manifest at its root ($OVERLAY_DELETIONS_MANIFEST) — versioned
# in the overlay beside the deletions it describes, never machine-local state.
OVERLAY_DELETIONS_MANIFEST=".claude-deploy-deletions"
OVERLAY_REPO=""                # the overlay's folder, once checked
OVERLAY_EXCLUDE_FILE=""        # rsync patterns for .claude/
OVERLAY_CURSOR_EXCLUDE_FILE="" # rsync patterns for .cursor/
trap 'rm -f "${OVERLAY_EXCLUDE_FILE:-}" "${OVERLAY_CURSOR_EXCLUDE_FILE:-}"' EXIT

build_overlay_excludes() {
  local pointer="$SCRIPT_DIR/deploy-overlay.local"
  [[ -f "$pointer" ]] || return 0
  local overlay_repo
  overlay_repo="$(head -n1 "$pointer" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  if [[ -z "$overlay_repo" || ! -d "$overlay_repo" ]]; then
    echo "ERROR: overlay pointer $pointer names a missing directory: '$overlay_repo'" >&2
    exit 4
  fi
  # An overlay must track something under .claude/; .cursor/ paths are optional.
  # Line checks on $listing use [[ ]] patterns: macOS /bin/bash 3.2 writes a
  # here-string to a temp file, which a sandbox can refuse.
  local listing
  listing="$(git -C "$overlay_repo" -c core.quotePath=false ls-files -- '.claude/*' '.cursor/*' 2>/dev/null)" || listing=""
  if [[ $'\n'"$listing" != *$'\n'.claude/* ]]; then
    echo "ERROR: overlay repo $overlay_repo: 'git ls-files .claude/*' failed or returned nothing; refusing to deploy over overlay-owned paths" >&2
    exit 4
  fi
  OVERLAY_REPO="$overlay_repo"
  OVERLAY_EXCLUDE_FILE="$(mktemp "${TMPDIR:-/tmp}/deploy-overlay.XXXXXX")"
  OVERLAY_CURSOR_EXCLUDE_FILE="$(mktemp "${TMPDIR:-/tmp}/deploy-overlay-cursor.XXXXXX")"
  # Each tree gets its own list, anchored at that tree's transfer root (leading
  # /): an unanchored rsync pattern matches at ANY depth and would over-exclude
  # same-named deeper files (e.g. /rules/x.md must not shadow team/rules/x.md).
  # In the C locale: macOS sed stops at a name that is not UTF-8.
  printf '%s\n' "$listing" | LC_ALL=C sed -n -e 's|^\.claude/|/|p' > "$OVERLAY_EXCLUDE_FILE"
  printf '%s\n' "$listing" | LC_ALL=C sed -n -e 's|^\.cursor/|/|p' > "$OVERLAY_CURSOR_EXCLUDE_FILE"
  local n
  if ! $CURSOR_ONLY; then
    n="$(wc -l < "$OVERLAY_EXCLUDE_FILE" | tr -d ' ')"
    echo ">> overlay: excluding $n overlay-owned paths in .claude/ (from $overlay_repo)"
  fi
  if ! $CLAUDE_ONLY; then
    n="$(wc -l < "$OVERLAY_CURSOR_EXCLUDE_FILE" | tr -d ' ')"
    echo ">> overlay: excluding $n overlay-owned paths in .cursor/ (from $overlay_repo)"
  fi
  append_overlay_deletions "$overlay_repo" "$listing"
}

# Append the overlay's declared deletions to the exclude file. The manifest is
# one repo-relative path per line; blank lines and lines whose first non-space
# character is '#' are ignored (gitignore's comment rule, so a '#' inside a
# filename is never mistaken for one). Entries must name a path under .claude/
# or .cursor/ and must not traverse upward: an exclude list that reaches
# arbitrary paths would silently shadow unrelated files, so a bad entry aborts
# fail-closed. Each entry goes to its own tree's exclude file.
append_overlay_deletions() {
  local overlay_repo="$1" listing="$2"
  local manifest="$overlay_repo/$OVERLAY_DELETIONS_MANIFEST"
  [[ -f "$manifest" ]] || return 0
  local line entry exclude_file declared=0
  # `|| [[ -n "$line" ]]` so a final line without a trailing newline still counts.
  while IFS= read -r line || [[ -n "$line" ]]; do
    entry="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$entry" || "${entry:0:1}" == "#" ]] && continue
    case "$entry" in
      .claude/?*) exclude_file="$OVERLAY_EXCLUDE_FILE" ;;
      .cursor/?*) exclude_file="$OVERLAY_CURSOR_EXCLUDE_FILE" ;;
      *)
        echo "ERROR: overlay deletion manifest $manifest: entry must start with '.claude/' or '.cursor/': '$entry'" >&2
        exit 4 ;;
    esac
    case "/$entry/" in
      */../*)
        echo "ERROR: overlay deletion manifest $manifest: entry must not contain '..': '$entry'" >&2
        exit 4 ;;
    esac
    if [[ $'\n'"$listing"$'\n' == *$'\n'"$entry"$'\n'* ]]; then
      echo "WARNING: overlay deletion manifest lists a still-tracked path: $entry" >&2
    fi
    # Same leading-slash anchoring the tracked paths get: an unanchored rsync
    # pattern matches at ANY depth and would over-exclude same-named files.
    printf '/%s\n' "${entry#*/}" >> "$exclude_file"
    declared=$((declared + 1))
  done < "$manifest"
  if [[ $declared -gt 0 ]]; then
    echo ">> overlay: honouring $declared declared deletion(s) (from $manifest)"
  fi
}

# --- Defaults ---
DRY_RUN=false
FORCE=false
CLAUDE_ONLY=false
CURSOR_ONLY=false
NO_PLUGINS=false
DELETE=false

usage() {
  cat <<'EOF'
Usage: deploy.sh [OPTIONS]

Deploy .claude/ and .cursor/ from the repo to ~/.

Options:
  --dry-run        Show what would be done without making changes
  --force          Skip backup step
  --claude-only    Deploy only .claude/
  --cursor-only    Deploy only .cursor/
  --no-plugins     Exclude plugins/ from .claude deployment
  --delete         Also remove files this repo used to ship, if unchanged
  -h, --help       Show this help message
EOF
  exit 0
}

# --- Parse flags ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)     DRY_RUN=true; shift ;;
    --force)       FORCE=true; shift ;;
    --claude-only) CLAUDE_ONLY=true; shift ;;
    --cursor-only) CURSOR_ONLY=true; shift ;;
    --no-plugins)  NO_PLUGINS=true; shift ;;
    --delete)      DELETE=true; shift ;;
    -h|--help)     usage ;;
    *)             echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if $CLAUDE_ONLY && $CURSOR_ONLY; then
  echo "Error: --claude-only and --cursor-only are mutually exclusive." >&2
  exit 1
fi

# --- Files this repo used to ship (--delete) ---
# rsync runs without --delete, so a file dropped from the repo stays live. The
# --delete option is not rsync's, which removes whatever the repo lacks: most of
# ~/.claude is not from here (sessions, jobs, key files, your own skills). A
# file goes only when this repo has dropped it and git still holds exactly its
# content, so nothing is lost with it.
DROPPED=""  # "<blob>TAB<path>" for each version of a file this repo no longer ships

# Read what --delete judges by before anything is written. A path that git still
# tracks ships, even while its file is missing from the checkout.
load_dropped() {
  $DELETE || return 0
  local tracked
  tracked="$(git -C "$REPO_DIR" -c core.quotePath=false ls-files -- .claude .cursor)" || tracked=""
  if [[ -z "$tracked" ]] || ! DROPPED="$(
    { printf '%s\n' "$tracked"
      git -C "$REPO_DIR" -c core.quotePath=false log --relative --no-renames --format= --raw --no-abbrev -- .claude .cursor
    } | LC_ALL=C awk -F'\t' '
      !/^:/ { tracked[$0]; next }
      !($2 in tracked) { split($1, f, " "); print f[3] "\t" $2; print f[4] "\t" $2 }' | LC_ALL=C sort -u)"; then
    echo "ERROR: --delete needs the git history of $REPO_DIR" >&2
    exit 4
  fi
}

# deploys <tree>: true when this run deploys .claude or .cursor.
deploys() { if [[ "$1" == .claude ]]; then ! $CURSOR_ONLY; else ! $CLAUDE_ONLY; fi; }

# registered_in <file> <name>: true when the settings file mentions the name.
# A text match, not a JSON walk: commands spell the folder as ~, $HOME or
# /Users/..., and a false match only keeps a file.
registered_in() {
  local text
  [[ -e "$1" ]] || return 1
  text="$(tr -d '\\' < "$1")" || return 0  # bash 3.2 takes a second to do this itself
  [[ "$text" == *"$2"* ]]
}

# keep_reason <path>: why a dropped live file must stay; nothing when it may go.
keep_reason() {
  local entry="$1" live="$HOME/$1" tree="${1%%/*}" root parent folder f name file blob
  root="$(cd "$HOME/$tree" && pwd -P)"
  parent="$(cd "$(dirname "$live")" && pwd -P)"
  folder="$(dirname "$entry")"
  # The link may lead to a file that still ships under its other name.
  if [[ "$parent" != "$root${folder#"$tree"}" ]]; then echo "reached through a symlink"; return; fi
  for f in .claude/settings.json .claude/settings.local.json .cursor/hooks.json; do
    # A file of the entry's own tree may name it relative to that tree; Claude and
    # Cursor have hooks of the same name, so the other tree's must name it in full.
    if [[ "$f" == "$tree"/* ]]; then name="${entry#*/}"; else name="$entry"; fi
    # In dry-run, judge by the hooks.json this deploy would put in place.
    file="$HOME/$f"
    if $DRY_RUN && deploys .cursor && [[ "$f" == .cursor/hooks.json && -e "$REPO_DIR/$f" ]] && ! overlay_owns_cursor /hooks.json; then file="$REPO_DIR/$f"; fi
    if registered_in "$file" "$name"; then echo "$file still registers it"; return; fi
  done
  blob="$(git -C "$REPO_DIR" hash-object --no-filters -- "$live")"
  if [[ $'\n'"$DROPPED"$'\n' != *$'\n'"$blob"$'\t'"$entry"$'\n'* ]]; then
    echo "changed since this repo shipped it"
  elif ! GIT_NO_LAZY_FETCH=1 git -C "$REPO_DIR" cat-file -e "$blob" 2>/dev/null; then
    echo "this clone lacks its content"
  fi
}

# remove_live <path> <reason>: say why the live file stays or, without a reason,
# remove it and the folders that leaves empty. Fails when it should go and does not.
remove_live() {
  local entry="$1" why="$2" dir
  if [[ -n "$why" ]]; then
    echo "   KEEP $entry: $why"
  elif $DRY_RUN; then
    echo "   [dry-run] Would remove $entry"
  else
    /bin/rm -f -- "$HOME/$entry" || true
    if [[ -e "$HOME/$entry" ]]; then
      echo "   ERROR: could not remove $entry" >&2
      return 1
    fi
    echo "   Removed $entry"
    dir="$(dirname "$entry")"
    while [[ "$dir" == */* ]] && rmdir "$HOME/$dir" 2>/dev/null; do dir="$(dirname "$dir")"; done
  fi
}

# remove_dropped: remove the live files that this repo used to ship, or say why
# they stay. Quiet about files that never shipped (the exclude list), still ship,
# or belong to the overlay by now.
remove_dropped() {
  $DELETE || return 0
  echo ">> Files this repo no longer ships (--delete)"
  local tree entry box i failed=0 live=() why=()
  box="$(mktemp -d "${TMPDIR:-/tmp}/deploy-dropped.XXXXXX")"
  mkdir -p "$box/in/.claude" "$box/in/.cursor" "$box/out"
  while IFS= read -r entry; do
    [[ -f "$HOME/$entry" && ! -L "$HOME/$entry" && ! -e "$REPO_DIR/$entry" ]] || continue
    # The exclude list has the overlay's files as patterns, and a[1].md is not
    # the pattern for its own name.
    [[ -n "$OVERLAY_REPO" && -e "$OVERLAY_REPO/$entry" ]] && continue
    mkdir -p "$(dirname "$box/in/$entry")"
    : > "$box/in/$entry"
  done < <(printf '%s\n' "$DROPPED" | LC_ALL=C awk -F'\t' '!seen[$2]++ { print $2 }')
  # rsync itself drops what the deploy leaves out, so those rules exist once.
  for tree in .claude .cursor; do
    deploys "$tree" || continue
    set_exclude_args "$tree"
    /usr/bin/rsync -r "${EXCLUDE_ARGS[@]}" "$box/in/$tree/" "$box/out/$tree/"
  done
  # Judge every file before any goes: when hooks.json is dropped too, the hooks it
  # names stay for this run, as dry-run says.
  while IFS= read -r entry; do
    live+=("${entry#./}")
    why+=("$(keep_reason "${entry#./}")")
  done < <(cd "$box/out" && find . -type f | LC_ALL=C sort)
  rm -rf "$box"
  [[ ${#live[@]} -gt 0 ]] || echo "   nothing to remove"
  for ((i = 0; i < ${#live[@]}; i++)); do
    remove_live "${live[i]}" "${why[i]}" || failed=$((failed + 1))
  done
  [[ $failed -eq 0 ]] || exit 1
}

# --- Helpers ---

# set_exclude_args <tree>: EXCLUDE_ARGS becomes what the deploy of .claude or
# .cursor leaves out.
EXCLUDE_ARGS=()
set_exclude_args() {
  local pattern
  EXCLUDE_ARGS=()
  if [[ "$1" == .claude ]]; then
    for pattern in "${CLAUDE_EXCLUDES[@]}"; do EXCLUDE_ARGS+=(--exclude "$pattern"); done
    if $NO_PLUGINS; then EXCLUDE_ARGS+=(--exclude "plugins/"); fi
    if [[ -n "$OVERLAY_EXCLUDE_FILE" ]]; then EXCLUDE_ARGS+=(--exclude-from "$OVERLAY_EXCLUDE_FILE"); fi
  else
    for pattern in "${CURSOR_EXCLUDES[@]}"; do EXCLUDE_ARGS+=(--exclude "$pattern"); done
    if [[ -n "$OVERLAY_CURSOR_EXCLUDE_FILE" ]]; then EXCLUDE_ARGS+=(--exclude-from "$OVERLAY_CURSOR_EXCLUDE_FILE"); fi
    # Merged by merge_cursor_mcp, not copied.
    EXCLUDE_ARGS+=(--exclude /mcp.json)
  fi
}

run_rsync() {
  local src="$1" dest="$2"
  shift 2
  local extra_args=("$@")

  local rsync_args=(-av --itemize-changes)
  if $DRY_RUN; then
    rsync_args+=(--dry-run)
  fi
  rsync_args+=("${extra_args[@]}")
  rsync_args+=("$src" "$dest")

  /usr/bin/rsync "${rsync_args[@]}"
}

# --- Backup ---

do_backup() {
  if $FORCE; then
    echo ">> Skipping backup (--force)"
    return
  fi

  local backup_dir="$HOME/.config/dotfiles-backup"
  /bin/mkdir -p "$backup_dir"
  local timestamp
  timestamp="$(date +%Y%m%d-%H%M%S)"
  local tarball="$backup_dir/dotfiles-backup-${timestamp}.tar.gz"

  local tar_args=()
  if ! $CURSOR_ONLY && [[ -d "$HOME/.claude" ]]; then
    tar_args+=(".claude")
  fi
  if ! $CLAUDE_ONLY && [[ -d "$HOME/.cursor" ]]; then
    tar_args+=(".cursor")
  fi

  if [[ ${#tar_args[@]} -eq 0 ]]; then
    echo ">> Nothing to back up (target directories do not exist yet)"
    return
  fi

  local gnu_tar=false
  case "$("$BACKUP_TAR" --version 2>/dev/null || true)" in
    *"GNU tar"*) gnu_tar=true ;;
  esac

  local tar_opts=()
  # Live sessions change files under ~/.claude while tar reads them, and GNU tar
  # prints one line per such file. bsdtar rejects this flag.
  if $gnu_tar; then
    tar_opts+=(--warning=no-file-changed)
  fi
  for pattern in "${BACKUP_EXCLUDES[@]}"; do
    tar_opts+=(--exclude "$pattern")
  done

  echo ">> Backing up to $tarball"
  if $DRY_RUN; then
    echo "   [dry-run] Would create tarball of: ${tar_args[*]} (excluding: ${BACKUP_EXCLUDES[*]})"
  else
    # -C, not a cd: a failed cd returns 1, which would pass for GNU tar's 1.
    local rc=0
    "$BACKUP_TAR" czf "$tarball" -C "$HOME" "${tar_opts[@]}" "${tar_args[@]}" || rc=$?
    if [[ $rc -eq 1 ]] && $gnu_tar; then
      # GNU tar's 1 means "some files differ": they changed while it read them,
      # and the archive is still written. bsdtar's 1, and any other code, is an error.
      echo "   WARNING: files changed while tar read them (GNU tar exit 1); the archive is written, changed files may be partial" >&2
    elif [[ $rc -ne 0 ]]; then
      echo "ERROR: backup failed: tar exited $rc; nothing deployed (--force skips the backup)" >&2
      exit "$rc"
    fi
    echo "   Backup created: $tarball"
  fi
  prune_backups "$backup_dir"
}

# Delete all but the newest BACKUP_KEEP dotfiles-backup-<stamp>.tar.gz in <dir>.
# The timestamped names sort by time, and only that exact name shape is
# touched. In dry-run the backup it would have written counts as a kept one.
prune_backups() {
  local dir="$1" keep="$BACKUP_KEEP" f
  if ! [[ "$keep" =~ ^[0-9]+$ ]]; then
    echo "   DOTFILES_BACKUP_KEEP='$keep' is not a number; no backups pruned" >&2
    return 0
  fi
  [[ "$keep" -eq 0 ]] && return 0
  $DRY_RUN && keep=$((keep - 1))
  local all=()
  for f in "$dir"/dotfiles-backup-*.tar.gz; do
    f="${f##*/}"
    [[ "$f" =~ ^dotfiles-backup-[0-9]{8}-[0-9]{6}\.tar\.gz$ ]] && all+=("$f")
  done
  local drop=$(( ${#all[@]} - keep ))
  [[ $drop -gt 0 ]] || return 0
  for f in "${all[@]:0:$drop}"; do
    if $DRY_RUN; then
      echo "   [dry-run] Would prune $f"
    else
      /bin/rm -f -- "$dir/$f"
      echo "   Pruned old backup: $f"
    fi
  done
}

# --- Deploy ---

deploy_claude() {
  local src="$REPO_DIR/.claude/"
  local dest="$HOME/.claude/"

  if [[ ! -d "$src" ]]; then
    echo ">> Skipping .claude/ (not found in repo)"
    return
  fi

  echo ">> Deploying .claude/"
  set_exclude_args .claude
  run_rsync "$src" "$dest" "${EXCLUDE_ARGS[@]}"
}

deploy_cursor() {
  local src="$REPO_DIR/.cursor/"
  local dest="$HOME/.cursor/"

  if [[ ! -d "$src" ]]; then
    echo ">> Skipping .cursor/ (not found in repo)"
    return
  fi

  echo ">> Deploying .cursor/"
  set_exclude_args .cursor
  run_rsync "$src" "$dest" "${EXCLUDE_ARGS[@]}"
  if overlay_owns_cursor /mcp.json; then
    # The merge lets a repo server replace the live one of the same name, so
    # merging here would override the overlay's server until it deploys again.
    echo "   mcp.json is overlay-owned; not merged"
  else
    merge_cursor_mcp
  fi
}

# overlay_owns_cursor </path>: true when the overlay tracks that file of .cursor/
# or declares it deleted. The exclude pattern keeps rsync off the file; this
# keeps the mcp.json merge off it too.
overlay_owns_cursor() {
  [[ -n "$OVERLAY_CURSOR_EXCLUDE_FILE" ]] && grep -qxF -- "$1" "$OVERLAY_CURSOR_EXCLUDE_FILE"
}

# Cursor and other tools add servers to the live mcp.json, and a whole-file
# copy dropped them. A repo server replaces the live one of the same name; a
# live-only server stays.
merge_cursor_mcp() {
  local src="$REPO_DIR/.cursor/mcp.json" dest="$HOME/.cursor/mcp.json"
  [[ -f "$src" ]] || return 0
  if $DRY_RUN; then
    echo "   [dry-run] Would merge $src into $dest"
    return 0
  fi
  python3 - "$src" "$dest" <<'PYEOF'
import json, os, sys, tempfile
src, dest = sys.argv[1], sys.argv[2]
repo = json.load(open(src))
live = json.load(open(dest)) if os.path.exists(dest) else {}
servers = dict(live.get("mcpServers", {}))
servers.update(repo.get("mcpServers", {}))
kept = len(servers) - len(repo.get("mcpServers", {}))
merged = dict(live)
merged.update(repo)
merged["mcpServers"] = servers
mode = os.stat(dest).st_mode & 0o777 if os.path.exists(dest) else 0o644
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(dest), prefix=".mcp.json.")
with os.fdopen(fd, "w") as f:
    json.dump(merged, f, indent=2)
    f.write("\n")
os.chmod(tmp, mode)
os.replace(tmp, dest)
print("   Merged mcp.json: %d server(s) from the repo, %d kept from live" % (len(servers) - kept, kept))
PYEOF
}

# --- Verification ---

verify() {
  echo ""
  echo ">> Verification"
  local errors=0

  # Check key files exist
  local key_files=()
  if ! $CURSOR_ONLY; then
    key_files+=("$HOME/.claude/settings.json" "$HOME/.claude/CLAUDE.md")
  fi
  if ! $CLAUDE_ONLY; then
    key_files+=("$HOME/.cursor/mcp.json" "$HOME/.cursor/rules")
  fi

  for f in "${key_files[@]}"; do
    if [[ -e "$f" ]]; then
      echo "   OK   $f"
    else
      echo "   MISS $f"
      errors=$((errors + 1))
    fi
  done

  # Check hooks are executable. settings.json and hooks.json run each hook by
  # path, so every file needs the exec bit except Markdown docs (*.md, such as
  # README.md), which are never run. Any other file type is still checked.
  local hook_dirs=()
  if ! $CURSOR_ONLY && [[ -d "$HOME/.claude/hooks" ]]; then
    hook_dirs+=("$HOME/.claude/hooks")
  fi
  if ! $CLAUDE_ONLY && [[ -d "$HOME/.cursor/hooks" ]]; then
    hook_dirs+=("$HOME/.cursor/hooks")
  fi

  # Either list below can be empty, and bash 3.2 (macOS) calls an empty array
  # unbound under set -u. The + form expands to nothing instead.
  for hdir in ${hook_dirs[@]+"${hook_dirs[@]}"}; do
    while IFS= read -r -d '' hook; do
      if [[ -x "$hook" ]]; then
        echo "   OK   $hook (executable)"
      else
        echo "   WARN $hook (not executable)"
        errors=$((errors + 1))
      fi
    done < <(/usr/bin/find "$hdir" -type f ! -name '*.md' -print0 2>/dev/null)
  done

  # Validate JSON files
  local json_files=()
  if ! $CURSOR_ONLY; then
    for jf in "$HOME/.claude/settings.json" "$HOME/.claude/policy-limits.json" "$HOME/.claude/remote-settings.json"; do
      [[ -f "$jf" ]] && json_files+=("$jf")
    done
  fi
  if ! $CLAUDE_ONLY; then
    for jf in "$HOME/.cursor/mcp.json" "$HOME/.cursor/hooks.json"; do
      [[ -f "$jf" ]] && json_files+=("$jf")
    done
  fi

  for jf in ${json_files[@]+"${json_files[@]}"}; do
    if python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$jf" 2>/dev/null; then
      echo "   OK   $jf (valid JSON)"
    else
      echo "   FAIL $jf (invalid JSON)"
      errors=$((errors + 1))
    fi
  done

  if [[ $errors -eq 0 ]]; then
    echo "   All checks passed."
  else
    echo "   $errors issue(s) found."
  fi
}

# --- Main ---

echo "=== dotfiles deploy ==="
if $DRY_RUN; then
  echo "    (dry-run mode)"
fi
echo ""

load_dropped
do_backup
build_overlay_excludes

if ! $CURSOR_ONLY; then
  deploy_claude
fi
if ! $CLAUDE_ONLY; then
  deploy_cursor
fi
# After the settings files are in place, so a hook they no longer name may go.
remove_dropped

if ! $DRY_RUN; then
  verify
fi

echo ""
echo "Done."
