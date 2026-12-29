#!/usr/bin/env bash
# deploy_test.sh — harness for deploy.sh: overlay exclusions + runtime-state guard.
# The subject is resolved SCRIPT_DIR-relative (repo copy, never the deployed one)
# and copied into a fixture repo so $SCRIPT_DIR/$HOME resolution stays hermetic.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJECT="$SCRIPT_DIR/deploy.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/deploy-test.XXXXXX")" || { echo "FAIL: no temp folder"; exit 1; }
TMP="$(cd "$TMP" && pwd)"  # macOS ends $TMPDIR in a slash, and messages are compared by path
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check_rc() { # <desc> <expected_rc> <actual_rc>
  if [ "$2" -eq "$3" ]; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1 (expected rc=$2 got rc=$3)"; fi
}
check_has() { # <desc> <fixed-string> <file>
  if grep -qF "$2" "$3"; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1 (missing: $2)"; fi
}
check_absent() { # <desc> <fixed-string> <file>
  if grep -qF "$2" "$3"; then fail=$((fail+1)); echo "FAIL: $1 (present: $2)"; else pass=$((pass+1)); echo "PASS: $1"; fi
}

# rsync marks a new file with ">f" and plus signs: 7 from openrsync (macOS), 9
# from GNU rsync. A fixed string could only ever match one of the two.
check_sent() { # <desc> <path> <file>
  if grep -qE "^>f[+]+ $2\$" "$3"; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1 (not sent: $2)"; fi
}
check_not_sent() { # <desc> <path> <file>
  if grep -qE "^>f[+]+ $2\$" "$3"; then fail=$((fail+1)); echo "FAIL: $1 (sent: $2)"; else pass=$((pass+1)); echo "PASS: $1"; fi
}

make_fixture() { # <name>; creates $TMP/<name>/{repo,home}; copies SUBJECT in
  local d="$TMP/$1"
  mkdir -p "$d/repo/scripts" "$d/repo/.claude/rules" "$d/repo/.claude/plugins" "$d/home/.claude"
  command cp -f "$SUBJECT" "$d/repo/scripts/deploy.sh"
  echo 'toolkit CLAUDE'  > "$d/repo/.claude/CLAUDE.md"
  echo 'toolkit rule'    > "$d/repo/.claude/rules/learned-anti-patterns.md"
  echo 'toolkit rule 2'  > "$d/repo/.claude/rules/toolkit-only.md"
  echo 'generic only'    > "$d/repo/.claude/generic-only.md"
  echo '{}'              > "$d/repo/.claude/plugins/installed_plugins.json"
  echo '{}'              > "$d/repo/.claude/policy-limits.json"
}
make_overlay() { # <dir>; a git repo TRACKING .claude paths (index suffices for ls-files)
  local o="$1"
  mkdir -p "$o/.claude/rules"
  git -C "$o" init -q
  echo 'private CLAUDE' > "$o/.claude/CLAUDE.md"
  echo 'private rule'   > "$o/.claude/rules/learned-anti-patterns.md"
  git -C "$o" add .claude
}
write_deletions() { # <overlay-dir> <line>...; writes the overlay's deletion manifest
  local o="$1"; shift
  printf '%s\n' "$@" > "$o/.claude-deploy-deletions"
}
g() { git -C "$1" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null "${@:2}"; }
commit_repo() { g "$TMP/$1/repo" init -q; g "$TMP/$1/repo" add -A; g "$TMP/$1/repo" commit -qm one; } # <case>; --delete reads the history
run_deploy() { # <fixture-dir> <out-file> [extra args...]; returns deploy rc
  local d="$1" out="$2"; shift 2
  local rc=0
  HOME="$d/home" bash "$d/repo/scripts/deploy.sh" --dry-run --force --claude-only "$@" > "$out" 2>&1 || rc=$?
  echo "$rc"
}

# ── Case A: no pointer → normal deploy, overlap paths transfer ──
make_fixture a
rc=$(run_deploy "$TMP/a" "$TMP/a.out")
check_rc  "A: no pointer exits 0" 0 "$rc"
check_has "A: CLAUDE.md transfers without overlay" "CLAUDE.md" "$TMP/a.out"

# ── Case B: pointer → overlay-tracked paths excluded, others transfer ──
make_fixture b
make_overlay "$TMP/b/overlay"
printf '%s\n' "$TMP/b/overlay" > "$TMP/b/repo/scripts/deploy-overlay.local"
rc=$(run_deploy "$TMP/b" "$TMP/b.out")
check_rc     "B: pointer exits 0" 0 "$rc"
check_not_sent "B: overlay-owned CLAUDE.md excluded" "CLAUDE.md" "$TMP/b.out"
check_absent "B: overlay-owned rules file excluded" "rules/learned-anti-patterns.md" "$TMP/b.out"
check_has    "B: non-overlay file still transfers" "generic-only.md" "$TMP/b.out"
check_has    "B: exclusion count reported" "overlay: excluding 2 overlay-owned paths" "$TMP/b.out"

# ── Case C: pointer to a missing directory → fail-closed abort ──
make_fixture c
printf '%s\n' "$TMP/c/does-not-exist" > "$TMP/c/repo/scripts/deploy-overlay.local"
rc=$(run_deploy "$TMP/c" "$TMP/c.out")
check_rc  "C: missing overlay dir aborts rc=4" 4 "$rc"
check_has "C: abort names the pointer problem" "ERROR: overlay pointer" "$TMP/c.out"

# ── Case D: pointer to a non-git directory → fail-closed abort ──
make_fixture d
mkdir -p "$TMP/d/notarepo"
printf '%s\n' "$TMP/d/notarepo" > "$TMP/d/repo/scripts/deploy-overlay.local"
rc=$(run_deploy "$TMP/d" "$TMP/d.out")
check_rc  "D: non-git overlay aborts rc=4" 4 "$rc"
check_has "D: abort names ls-files failure" "failed or returned nothing" "$TMP/d.out"

# ── Case E: runtime-state files never transfer, even without a pointer ──
make_fixture e
rc=$(run_deploy "$TMP/e" "$TMP/e.out")
check_rc     "E: exits 0" 0 "$rc"
check_absent "E: installed_plugins.json never transfers" "installed_plugins.json" "$TMP/e.out"
check_absent "E: policy-limits.json never transfers" "policy-limits.json" "$TMP/e.out"

# ── Case F: overlay DELETED a path but declares nothing → toolkit copy returns ──
# The behaviour the manifest exists to override: deleting a file from the overlay
# untracks it, which drops its exclusion, so this repo writes its own copy back.
make_fixture f
make_overlay "$TMP/f/overlay"
printf '%s\n' "$TMP/f/overlay" > "$TMP/f/repo/scripts/deploy-overlay.local"
rc=$(run_deploy "$TMP/f" "$TMP/f.out")
check_rc     "F: absent manifest exits 0" 0 "$rc"
check_has    "F: undeclared deletion still transfers" "generic-only.md" "$TMP/f.out"
check_absent "F: absent manifest reports no deletions" "declared deletion" "$TMP/f.out"
check_has    "F: absent manifest leaves the tracked count alone" "overlay: excluding 2 overlay-owned paths" "$TMP/f.out"

# ── Case G: manifest declares the deletion → the toolkit copy is excluded ──
make_fixture g
make_overlay "$TMP/g/overlay"
printf '%s\n' "$TMP/g/overlay" > "$TMP/g/repo/scripts/deploy-overlay.local"
write_deletions "$TMP/g/overlay" ".claude/generic-only.md"
rc=$(run_deploy "$TMP/g" "$TMP/g.out")
check_rc     "G: manifest exits 0" 0 "$rc"
check_absent "G: declared deletion is excluded" "generic-only.md" "$TMP/g.out"
check_has    "G: undeclared toolkit file still transfers" "rules/toolkit-only.md" "$TMP/g.out"
check_has    "G: declared deletions get their own line" "overlay: honouring 1 declared deletion" "$TMP/g.out"
check_has    "G: tracked count keeps its old meaning" "overlay: excluding 2 overlay-owned paths" "$TMP/g.out"

# ── Case H: comments, blank lines and padding ignored; real entries survive ──
make_fixture h
make_overlay "$TMP/h/overlay"
printf '%s\n' "$TMP/h/overlay" > "$TMP/h/repo/scripts/deploy-overlay.local"
write_deletions "$TMP/h/overlay" \
  "# .claude/rules/toolkit-only.md is commented out and must NOT be excluded" \
  "" \
  "   " \
  "  .claude/generic-only.md  "
rc=$(run_deploy "$TMP/h" "$TMP/h.out")
check_rc     "H: comments and blanks exit 0" 0 "$rc"
check_has    "H: only the real entry is counted" "overlay: honouring 1 declared deletion" "$TMP/h.out"
check_absent "H: padded entry is trimmed and excluded" "generic-only.md" "$TMP/h.out"
check_has    "H: commented path is not excluded" "rules/toolkit-only.md" "$TMP/h.out"

# ── Case I: entry still tracked by the overlay → warn, exclude anyway, exit 0 ──
make_fixture i
make_overlay "$TMP/i/overlay"
printf '%s\n' "$TMP/i/overlay" > "$TMP/i/repo/scripts/deploy-overlay.local"
write_deletions "$TMP/i/overlay" ".claude/CLAUDE.md"
rc=$(run_deploy "$TMP/i" "$TMP/i.out")
check_rc     "I: still-tracked entry exits 0" 0 "$rc"
check_has    "I: still-tracked entry warns by name" "WARNING: overlay deletion manifest lists a still-tracked path: .claude/CLAUDE.md" "$TMP/i.out"
check_not_sent "I: still-tracked entry stays excluded" "CLAUDE.md" "$TMP/i.out"

# ── Case J: entry outside .claude/ → fail-closed abort (no arbitrary excludes) ──
make_fixture j
make_overlay "$TMP/j/overlay"
printf '%s\n' "$TMP/j/overlay" > "$TMP/j/repo/scripts/deploy-overlay.local"
write_deletions "$TMP/j/overlay" "docs/deployment.md"
rc=$(run_deploy "$TMP/j" "$TMP/j.out")
check_rc     "J: out-of-scope entry aborts rc=4" 4 "$rc"
check_has    "J: abort names the manifest" "ERROR: overlay deletion manifest" "$TMP/j.out"
check_has    "J: abort quotes the offending entry" "entry must start with '.claude/' or '.cursor/': 'docs/deployment.md'" "$TMP/j.out"
check_absent "J: aborted deploy transfers nothing" "rules/toolkit-only.md" "$TMP/j.out"

# ── Case K: parent traversal → fail-closed abort ──
make_fixture k
make_overlay "$TMP/k/overlay"
printf '%s\n' "$TMP/k/overlay" > "$TMP/k/repo/scripts/deploy-overlay.local"
write_deletions "$TMP/k/overlay" ".claude/../outside.md"
rc=$(run_deploy "$TMP/k" "$TMP/k.out")
check_rc     "K: traversal entry aborts rc=4" 4 "$rc"
check_has    "K: abort quotes the traversal entry" "entry must not contain '..': '.claude/../outside.md'" "$TMP/k.out"

# ── Case L: empty manifest → no-op, never an error ──
make_fixture l
make_overlay "$TMP/l/overlay"
printf '%s\n' "$TMP/l/overlay" > "$TMP/l/repo/scripts/deploy-overlay.local"
: > "$TMP/l/overlay/.claude-deploy-deletions"
rc=$(run_deploy "$TMP/l" "$TMP/l.out")
check_rc     "L: empty manifest exits 0" 0 "$rc"
check_absent "L: empty manifest reports no deletions" "declared deletion" "$TMP/l.out"
check_has    "L: empty manifest leaves the tracked count alone" "overlay: excluding 2 overlay-owned paths" "$TMP/l.out"
check_has    "L: empty manifest still deploys other files" "generic-only.md" "$TMP/l.out"

# ── Case BK: the backup skips runtime data and keeps only the newest N ──
# A real deploy (no --dry-run, no --force) against a fixture HOME. Without the
# excludes, transcripts, the panel venv and Cursor's installs made every
# backup 0.3 to 1.3 GB, and nothing deleted old ones (F-027, 2026-12-03).
seed_home() { # <home>: config, the runtime dirs to skip, 5 old backups, 1 other file
  local h="$1" i
  mkdir -p "$h/.claude/skills/s" "$h/.claude/projects/p" "$h/.claude/panel/.venv/lib" \
           "$h/.claude/remote/bin" "$h/.claude/skills/remote" \
           "$h/.cursor/extensions/e" "$h/.cursor/mcp-servers/m" "$h/.cursor/ai-tracking" \
           "$h/.config/dotfiles-backup"
  echo keep > "$h/.claude/skills/s/SKILL.md"
  echo t    > "$h/.claude/projects/p/t.jsonl"
  echo v    > "$h/.claude/panel/.venv/lib/x.py"
  echo b    > "$h/.claude/remote/bin/claude"
  echo r    > "$h/.claude/skills/remote/SKILL.md"
  echo '{}' > "$h/.cursor/mcp.json"
  echo e    > "$h/.cursor/extensions/e/x"
  echo m    > "$h/.cursor/mcp-servers/m/x"
  echo a    > "$h/.cursor/ai-tracking/db"
  for i in 01 02 03 04 05; do : > "$h/.config/dotfiles-backup/dotfiles-backup-202601${i}-000000.tar.gz"; done
  : > "$h/.config/dotfiles-backup/git-hooks-pre-push.20261013"
}
backups() { (cd "$1/.config/dotfiles-backup" && ls -1 | grep -E '^dotfiles-backup-[0-9]{8}-[0-9]{6}\.tar\.gz$' | sort); }
newest_listing() { /usr/bin/tar tzf "$1/.config/dotfiles-backup/$(backups "$1" | tail -1)" > "$2"; }
check_eq() { # <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1 (expected '$2' got '$3')"; fi
}
check_lacks() { # <desc> <fixed-string> <file>
  if grep -qF "$2" "$3"; then fail=$((fail+1)); echo "FAIL: $1 (present: $2)"; else pass=$((pass+1)); echo "PASS: $1"; fi
}

make_fixture bk1
seed_home "$TMP/bk1/home"
rc=0; HOME="$TMP/bk1/home" DOTFILES_BACKUP_KEEP=3 bash "$TMP/bk1/repo/scripts/deploy.sh" --claude-only > "$TMP/bk1.out" 2>&1 || rc=$?
check_rc    "BK: claude deploy with backup exits 0" 0 "$rc"
check_eq    "BK: keeps the 3 newest backups" 3 "$(backups "$TMP/bk1/home" | wc -l | tr -d ' ')"
check_eq    "BK: deletes the 3 oldest" "dotfiles-backup-20260104-000000.tar.gz dotfiles-backup-20260105-000000.tar.gz" "$(backups "$TMP/bk1/home" | head -2 | tr '\n' ' ' | sed 's/ $//')"
check_eq    "BK: leaves other files in the backup dir" yes "$([ -e "$TMP/bk1/home/.config/dotfiles-backup/git-hooks-pre-push.20261013" ] && echo yes || echo no)"
newest_listing "$TMP/bk1/home" "$TMP/bk1.tar"
check_has   "BK: backup holds config" ".claude/skills/s/SKILL.md" "$TMP/bk1.tar"
check_lacks "BK: backup skips transcripts" ".claude/projects" "$TMP/bk1.tar"
check_lacks "BK: backup skips the panel venv" ".claude/panel/.venv" "$TMP/bk1.tar"
check_lacks "BK: backup skips the desktop app's remote files" ".claude/remote" "$TMP/bk1.tar"
check_has   "BK: backup keeps other folders named remote" ".claude/skills/remote/SKILL.md" "$TMP/bk1.tar"

make_fixture bk2
seed_home "$TMP/bk2/home"
rc=0; HOME="$TMP/bk2/home" DOTFILES_BACKUP_KEEP=3 bash "$TMP/bk2/repo/scripts/deploy.sh" --cursor-only > "$TMP/bk2.out" 2>&1 || rc=$?
check_rc    "BK: cursor deploy with backup exits 0" 0 "$rc"
newest_listing "$TMP/bk2/home" "$TMP/bk2.tar"
check_has   "BK: backup holds Cursor config" ".cursor/mcp.json" "$TMP/bk2.tar"
check_lacks "BK: backup skips Cursor extensions" ".cursor/extensions" "$TMP/bk2.tar"
check_lacks "BK: backup skips Cursor MCP server installs" ".cursor/mcp-servers" "$TMP/bk2.tar"
check_lacks "BK: backup skips Cursor ai-tracking" ".cursor/ai-tracking" "$TMP/bk2.tar"

make_fixture bk3
seed_home "$TMP/bk3/home"
rc=0; HOME="$TMP/bk3/home" DOTFILES_BACKUP_KEEP=3 bash "$TMP/bk3/repo/scripts/deploy.sh" --claude-only --dry-run > "$TMP/bk3.out" 2>&1 || rc=$?
check_rc  "BK: dry-run exits 0" 0 "$rc"
check_eq  "BK: dry-run deletes nothing" 5 "$(backups "$TMP/bk3/home" | wc -l | tr -d ' ')"
check_has "BK: dry-run names what it would prune" "Would prune dotfiles-backup-20260103-000000.tar.gz" "$TMP/bk3.out"
check_lacks "BK: dry-run counts the backup it would write" "Would prune dotfiles-backup-20260104-000000.tar.gz" "$TMP/bk3.out"

make_fixture bk4
seed_home "$TMP/bk4/home"
rc=0; HOME="$TMP/bk4/home" DOTFILES_BACKUP_KEEP=0 bash "$TMP/bk4/repo/scripts/deploy.sh" --claude-only > "$TMP/bk4.out" 2>&1 || rc=$?
check_rc "BK: keep=0 exits 0" 0 "$rc"
check_eq "BK: keep=0 deletes nothing" 6 "$(backups "$TMP/bk4/home" | wc -l | tr -d ' ')"

# ── Case M: a Cursor deploy merges mcp.json instead of replacing it ──
# Cursor and other tools add servers to the live file, and a whole-file copy
# dropped them. The repo's servers win by name, live-only servers stay, with
# --delete too.
seed_mcp() { # <fixture-dir>: repo has a, b; live has b (stale), c
  mkdir -p "$1/repo/.cursor" "$1/home/.cursor"
  echo '{"mcpServers":{"a":{"command":"repo-a"},"b":{"command":"repo-b"}}}' > "$1/repo/.cursor/mcp.json"
  echo '{"mcpServers":{"b":{"command":"live-b"},"c":{"url":"https://live-c"}}}' > "$1/home/.cursor/mcp.json"
}
servers() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["mcpServers"]; print(" ".join(k + "=" + (v.get("command") or v.get("url")) for k,v in sorted(s.items())))' "$1"; }

make_fixture m1; seed_mcp "$TMP/m1"
rc=0; HOME="$TMP/m1/home" bash "$TMP/m1/repo/scripts/deploy.sh" --force --cursor-only > "$TMP/m1.out" 2>&1 || rc=$?
check_rc "M: cursor deploy exits 0" 0 "$rc"
check_eq "M: repo servers win by name, live-only servers stay" "a=repo-a b=repo-b c=https://live-c" "$(servers "$TMP/m1/home/.cursor/mcp.json")"

make_fixture m2; seed_mcp "$TMP/m2"; commit_repo m2
rc=0; HOME="$TMP/m2/home" bash "$TMP/m2/repo/scripts/deploy.sh" --force --cursor-only --delete > "$TMP/m2.out" 2>&1 || rc=$?
check_rc "M: --delete deploy exits 0" 0 "$rc"
check_eq "M: --delete keeps live-only servers too" "a=repo-a b=repo-b c=https://live-c" "$(servers "$TMP/m2/home/.cursor/mcp.json")"

make_fixture m3; seed_mcp "$TMP/m3"
rc=0; HOME="$TMP/m3/home" bash "$TMP/m3/repo/scripts/deploy.sh" --force --cursor-only --dry-run > "$TMP/m3.out" 2>&1 || rc=$?
check_rc "M: dry-run exits 0" 0 "$rc"
check_eq "M: dry-run leaves the live file alone" "b=live-b c=https://live-c" "$(servers "$TMP/m3/home/.cursor/mcp.json")"

make_fixture m4; seed_mcp "$TMP/m4"; rm "$TMP/m4/home/.cursor/mcp.json"
rc=0; HOME="$TMP/m4/home" bash "$TMP/m4/repo/scripts/deploy.sh" --force --cursor-only > "$TMP/m4.out" 2>&1 || rc=$?
check_rc "M: deploy with no live file exits 0" 0 "$rc"
check_eq "M: no live file gets the repo copy" "a=repo-a b=repo-b" "$(servers "$TMP/m4/home/.cursor/mcp.json")"

# ── Case CU: the overlay owns its tracked .cursor paths too ──
# Only .claude paths were excluded, so a toolkit deploy replaced the overlay's
# Cursor hooks, hooks.json and schemas with the toolkit's copies, and they stayed
# replaced until the overlay deployed again.
make_cursor_fixture() { # <name>: make_fixture plus a toolkit .cursor tree and a live overlay-deployed one
  local d="$TMP/$1"
  make_fixture "$1"
  mkdir -p "$d/repo/.cursor/hooks" "$d/repo/.cursor/rules" "$d/home/.cursor/hooks"
  # Sizes differ from the live copies: equal size and mtime pass rsync's quick
  # check, which would hide a missing exclusion.
  echo '{"from":"the toolkit"}' > "$d/repo/.cursor/hooks.json"
  echo 'format from the toolkit' > "$d/repo/.cursor/hooks/format.sh"
  echo 'toolkit generic'    > "$d/repo/.cursor/rules/generic.mdc"
  echo 'toolkit only'       > "$d/repo/.cursor/rules/toolkit-only.mdc"
  echo '{"from":"overlay"}' > "$d/home/.cursor/hooks.json"
  echo 'overlay format'     > "$d/home/.cursor/hooks/format.sh"
  echo 'overlay only'       > "$d/home/.cursor/hooks/overlay-only.sh"
}
make_cursor_overlay() { # <dir>: make_overlay plus tracked .cursor paths, one the toolkit lacks
  local o="$1"
  make_overlay "$o"
  mkdir -p "$o/.cursor/hooks"
  echo '{"from":"overlay"}' > "$o/.cursor/hooks.json"
  echo 'overlay format'     > "$o/.cursor/hooks/format.sh"
  echo 'overlay only'       > "$o/.cursor/hooks/overlay-only.sh"
  git -C "$o" add .cursor
}
point_at() { printf '%s\n' "$2" > "$TMP/$1/repo/scripts/deploy-overlay.local"; } # <case> <overlay-dir>
live() { cat "$TMP/$1/home/.cursor/$2" 2>/dev/null || echo MISSING; } # <case> <path under .cursor>

make_cursor_fixture cu1; make_cursor_overlay "$TMP/cu1/overlay"; point_at cu1 "$TMP/cu1/overlay"
rc=0; HOME="$TMP/cu1/home" bash "$TMP/cu1/repo/scripts/deploy.sh" --dry-run --force --cursor-only > "$TMP/cu1.out" 2>&1 || rc=$?
check_rc     "CU: cursor dry-run with an overlay exits 0" 0 "$rc"
check_absent "CU: overlay-owned hooks.json excluded" "hooks.json" "$TMP/cu1.out"
check_absent "CU: overlay-owned hooks/format.sh excluded" "hooks/format.sh" "$TMP/cu1.out"
check_has    "CU: non-overlay Cursor file still transfers" "rules/generic.mdc" "$TMP/cu1.out"
check_has    "CU: .cursor exclusion count reported" "overlay: excluding 3 overlay-owned paths in .cursor/" "$TMP/cu1.out"
check_absent "CU: a cursor-only deploy does not report .claude exclusions" "paths in .claude/" "$TMP/cu1.out"

make_cursor_fixture cu2; make_cursor_overlay "$TMP/cu2/overlay"; point_at cu2 "$TMP/cu2/overlay"
rc=0; HOME="$TMP/cu2/home" bash "$TMP/cu2/repo/scripts/deploy.sh" --force --cursor-only > "$TMP/cu2.out" 2>&1 || rc=$?
check_rc "CU: cursor deploy with an overlay exits 0" 0 "$rc"
check_eq "CU: live overlay hooks.json survives" '{"from":"overlay"}' "$(live cu2 hooks.json)"
check_eq "CU: live overlay hooks/format.sh survives" 'overlay format' "$(live cu2 hooks/format.sh)"
check_eq "CU: toolkit-only Cursor file deploys" 'toolkit only' "$(live cu2 rules/toolkit-only.mdc)"

make_cursor_fixture cu3; commit_repo cu3; make_cursor_overlay "$TMP/cu3/overlay"; point_at cu3 "$TMP/cu3/overlay"
rc=0; HOME="$TMP/cu3/home" bash "$TMP/cu3/repo/scripts/deploy.sh" --force --cursor-only --delete > "$TMP/cu3.out" 2>&1 || rc=$?
check_rc "CU: --delete cursor deploy with an overlay exits 0" 0 "$rc"
check_eq "CU: --delete keeps an overlay-owned file the toolkit lacks" 'overlay only' "$(live cu3 hooks/overlay-only.sh)"
check_eq "CU: --delete keeps the overlay hooks.json" '{"from":"overlay"}' "$(live cu3 hooks.json)"

# The pointer is read for a cursor-only deploy too, so a broken one still aborts.
make_cursor_fixture cu4; point_at cu4 "$TMP/cu4/does-not-exist"
rc=0; HOME="$TMP/cu4/home" bash "$TMP/cu4/repo/scripts/deploy.sh" --dry-run --force --cursor-only > "$TMP/cu4.out" 2>&1 || rc=$?
check_rc     "CU: cursor-only deploy with a missing overlay aborts rc=4" 4 "$rc"
check_absent "CU: aborted cursor deploy transfers nothing" "rules/generic.mdc" "$TMP/cu4.out"

# A claude-only deploy names only the .claude count.
make_cursor_fixture cu5; make_cursor_overlay "$TMP/cu5/overlay"; point_at cu5 "$TMP/cu5/overlay"
rc=$(run_deploy "$TMP/cu5" "$TMP/cu5.out")
check_rc     "CU: claude-only deploy with a cursor overlay exits 0" 0 "$rc"
check_has    "CU: claude-only deploy reports the .claude count" "overlay: excluding 2 overlay-owned paths in .claude/" "$TMP/cu5.out"
check_absent "CU: claude-only deploy does not report .cursor exclusions" "paths in .cursor/" "$TMP/cu5.out"

# ── Case MO: an overlay that tracks mcp.json owns it: no copy, no merge ──
# The merge lets a repo server replace a live one of the same name, so a toolkit
# server would override the overlay's until the overlay deployed again.
make_mcp_overlay() { # <case>: seed_mcp, plus an overlay that tracks .cursor/mcp.json
  make_fixture "$1"; seed_mcp "$TMP/$1"; make_overlay "$TMP/$1/overlay"
  mkdir -p "$TMP/$1/overlay/.cursor"; echo '{"mcpServers":{}}' > "$TMP/$1/overlay/.cursor/mcp.json"
  git -C "$TMP/$1/overlay" add .cursor; point_at "$1" "$TMP/$1/overlay"
}
make_mcp_overlay mo1
rc=0; HOME="$TMP/mo1/home" bash "$TMP/mo1/repo/scripts/deploy.sh" --force --cursor-only > "$TMP/mo1.out" 2>&1 || rc=$?
check_rc  "MO: cursor deploy with an overlay-owned mcp.json exits 0" 0 "$rc"
check_eq  "MO: overlay-owned mcp.json is not merged" "b=live-b c=https://live-c" "$(servers "$TMP/mo1/home/.cursor/mcp.json")"
check_has "MO: the skipped merge is reported" "mcp.json is overlay-owned; not merged" "$TMP/mo1.out"

make_mcp_overlay mo2; commit_repo mo2
rc=0; HOME="$TMP/mo2/home" bash "$TMP/mo2/repo/scripts/deploy.sh" --force --cursor-only --delete > "$TMP/mo2.out" 2>&1 || rc=$?
check_rc "MO: --delete deploy with an overlay-owned mcp.json exits 0" 0 "$rc"
check_eq "MO: --delete does not replace an overlay-owned mcp.json" "b=live-b c=https://live-c" "$(servers "$TMP/mo2/home/.cursor/mcp.json")"

# ── Case CD: the deletion manifest takes .cursor entries ──
make_cursor_fixture cd1; make_overlay "$TMP/cd1/overlay"; point_at cd1 "$TMP/cd1/overlay"
write_deletions "$TMP/cd1/overlay" ".cursor/rules/toolkit-only.mdc"
rc=0; HOME="$TMP/cd1/home" bash "$TMP/cd1/repo/scripts/deploy.sh" --dry-run --force --cursor-only > "$TMP/cd1.out" 2>&1 || rc=$?
check_rc     "CD: .cursor deletion entry exits 0" 0 "$rc"
check_absent "CD: declared .cursor deletion is excluded" "toolkit-only.mdc" "$TMP/cd1.out"
check_has    "CD: undeclared Cursor file still transfers" "rules/generic.mdc" "$TMP/cd1.out"
check_has    "CD: .cursor deletion is counted" "overlay: honouring 1 declared deletion" "$TMP/cd1.out"

# The same entry must not shadow a .claude path of the same name.
make_cursor_fixture cd2; make_overlay "$TMP/cd2/overlay"; point_at cd2 "$TMP/cd2/overlay"
write_deletions "$TMP/cd2/overlay" ".cursor/generic-only.md"
rc=$(run_deploy "$TMP/cd2" "$TMP/cd2.out")
check_rc  "CD: claude deploy with a .cursor deletion exits 0" 0 "$rc"
check_sent "CD: a .cursor entry does not exclude the .claude file of the same name" "generic-only.md" "$TMP/cd2.out"

make_cursor_fixture cd3; make_cursor_overlay "$TMP/cd3/overlay"; point_at cd3 "$TMP/cd3/overlay"
write_deletions "$TMP/cd3/overlay" ".cursor/hooks.json"
rc=0; HOME="$TMP/cd3/home" bash "$TMP/cd3/repo/scripts/deploy.sh" --dry-run --force --cursor-only > "$TMP/cd3.out" 2>&1 || rc=$?
check_rc  "CD: still-tracked .cursor entry exits 0" 0 "$rc"
check_has "CD: still-tracked .cursor entry warns by name" "WARNING: overlay deletion manifest lists a still-tracked path: .cursor/hooks.json" "$TMP/cd3.out"

# ── Case DL: --delete removes only what this repo itself used to ship ──
# It used to be rsync's --delete, which removes whatever the repo lacks: on a
# copy of a real ~/.claude (2026-12-25) that took 43 of 81 top-level entries,
# among them Claude's sessions and jobs, a key file and any skill of the user's
# own. Now a live file goes only when the repo has dropped it and git still
# holds exactly that content.
there() { if [ -e "$TMP/$1/home/$2" ] || [ -L "$TMP/$1/home/$2" ]; then echo yes; else echo no; fi; } # <case> <path under the home>
drop_fixture() { # <case> [git-root]: a repo that shipped, then dropped, rules/old.md, hooks/old.sh, skills/gone/* and .cursor/hooks/old.sh; the live home has them all
  local d="$TMP/$1"
  make_fixture "$1"
  mkdir -p "$d/repo/.claude/hooks" "$d/repo/.claude/skills/gone/lib" "$d/repo/.cursor/hooks"
  echo first  > "$d/repo/.claude/rules/old.md"; echo hook > "$d/repo/.claude/hooks/old.sh"
  echo skill  > "$d/repo/.claude/skills/gone/SKILL.md"; echo lib > "$d/repo/.claude/skills/gone/lib/a.py"
  echo cursor > "$d/repo/.cursor/hooks/old.sh"
  echo '{"hooks":{"stop":[{"command":"./hooks/old.sh"}]}}' > "$d/repo/.cursor/hooks.json"
  g "${2:-$d/repo}" init -q; g "$d/repo" add -A .; g "$d/repo" commit -qm one
  echo second > "$d/repo/.claude/rules/old.md"; g "$d/repo" commit -qam two
  command cp -R "$d/repo/.claude" "$d/repo/.cursor" "$d/home/"
  g "$d/repo" rm -q -r .claude/rules/old.md .claude/hooks/old.sh .claude/skills/gone .cursor/hooks/old.sh
  echo '{"hooks":{}}' > "$d/repo/.cursor/hooks.json"
  g "$d/repo" commit -qam three
}
also_dropped() { # <case> <path>...: shipped and dropped too, live with its own path as content
  local d="$TMP/$1" p; shift
  for p in "$@"; do
    mkdir -p "$(dirname "$d/repo/$p")" "$(dirname "$d/home/$p")"
    echo "$p" > "$d/repo/$p"; echo "$p" > "$d/home/$p"
  done
  g "$d/repo" add -f -A .; g "$d/repo" commit -qm more; g "$d/repo" rm -q "$@"; g "$d/repo" commit -qm 'dropped too'
}
skip_backup=--force
drop_run() { # <case> [args...]: deploy --delete, with a backup if skip_backup is empty; prints rc
  local c="$1" rc=0; shift
  HOME="$TMP/$c/home" bash "$TMP/$c/repo/scripts/deploy.sh" $skip_backup --delete "$@" > "$TMP/$c.out" 2>&1 || rc=$?
  echo "$rc"
}
dry_and_real() { # <case> [args...]: "same" when dry-run and the real run after it name the same files and reasons
  local c="$1"
  drop_run "$@" --dry-run > /dev/null
  sed -n -e 's/^   \[dry-run\] Would remove /   Removed /p' -e '/^   KEEP /p' "$TMP/$c.out" > "$TMP/$c.dry"
  drop_run "$@" > /dev/null
  sed -n -e '/^   Removed /p' -e '/^   KEEP /p' "$TMP/$c.out" > "$TMP/$c.real"
  diff "$TMP/$c.dry" "$TMP/$c.real" && echo same
}

drop_fixture dl1
h="$TMP/dl1/home/.claude"
mkdir -p "$h/sessions" "$h/jobs/1" "$h/panel" "$h/remote/ccd-cli" "$h/skills/mine" "$h/agents"
for f in sessions/s.json jobs/1/state.json panel/env remote/ccd-cli/2.1.0 skills/mine/SKILL.md agents/mine.md settings.json; do echo own > "$h/$f"; done
mkdir "$TMP/dl1/tmp"
rc=$(TMPDIR="$TMP/dl1/tmp" drop_run dl1 --claude-only)
check_rc  "DL: --delete exits 0" 0 "$rc"
check_eq  "DL: no temporary file or folder is left behind" "" "$(find "$TMP/dl1/tmp" -name 'deploy-*')"
check_eq  "DL: a file the repo dropped is removed" no "$(there dl1 .claude/rules/old.md)"
check_eq  "DL: a hook the repo dropped is removed" no "$(there dl1 .claude/hooks/old.sh)"
check_eq  "DL: a skill the repo dropped goes with its folders" no "$(there dl1 .claude/skills/gone)"
check_has "DL: each removal is listed" "Removed .claude/rules/old.md" "$TMP/dl1.out"
check_absent "DL: files that still ship are not listed" "KEEP" "$TMP/dl1.out"
check_eq  "DL: --claude-only leaves .cursor alone" yes "$(there dl1 .cursor/hooks/old.sh)"
for f in sessions/s.json jobs/1/state.json panel/env remote/ccd-cli/2.1.0 skills/mine/SKILL.md agents/mine.md settings.json CLAUDE.md; do
  check_eq "DL: --delete keeps $f" yes "$(there dl1 ".claude/$f")"
done

# An older version of the file is still something git holds.
drop_fixture dl2; echo first > "$TMP/dl2/home/.claude/rules/old.md"
rc=$(skip_backup=; drop_run dl2)
check_eq  "DL: an older shipped version is removed too" no "$(there dl2 .claude/rules/old.md)"
newest_listing "$TMP/dl2/home" "$TMP/dl2.tar"
check_has "DL: and is in the backup made before" ".claude/rules/old.md" "$TMP/dl2.tar"

# So is one that only a merge made, out of a change on each side.
drop_fixture dl14; r="$TMP/dl14/repo"
f="$r/.claude/rules/both.md"; mkdir -p "$(dirname "$f")"
printf '%s\n' top 1 2 3 4 5 6 end > "$f"; g "$r" add -A; g "$r" commit -qm base
g "$r" checkout -q -b side; printf '%s\n' TOP 1 2 3 4 5 6 end > "$f"; g "$r" commit -qam side
g "$r" checkout -q -; printf '%s\n' top 1 2 3 4 5 6 END > "$f"; g "$r" commit -qam main
g "$r" merge -q --no-edit side; command cp -f "$f" "$TMP/dl14/home/.claude/rules/both.md"
g "$r" rm -q .claude/rules/both.md; g "$r" commit -qm dropped
check_eq  "DL: control, the live file is the merged one" "TOP END" "$(sed -n '1p;$p' "$TMP/dl14/home/.claude/rules/both.md" | tr '\n' ' ' | sed 's/ $//')"
rc=$(drop_run dl14)
check_eq  "DL: a version made by a merge is removed too" no "$(there dl14 .claude/rules/both.md)"

# Content git does not hold stays, whoever wrote it.
drop_fixture dl3; echo "my own notes" >> "$TMP/dl3/home/.claude/rules/old.md"
rc=$(drop_run dl3)
check_rc  "DL: a changed file does not fail the deploy" 0 "$rc"
check_eq  "DL: a file changed since it was shipped stays" yes "$(there dl3 .claude/rules/old.md)"
check_has "DL: and the reason is given" "KEEP .claude/rules/old.md: changed since this repo shipped it" "$TMP/dl3.out"

# Git must hold exactly these bytes, under this path, in this clone.
drop_fixture dl15; r="$TMP/dl15/repo"; h="$TMP/dl15/home/.claude"
echo hook > "$h/rules/old.md"
g "$r" config core.autocrlf input; printf 'skill\r\n' > "$h/skills/gone/SKILL.md"
b="$(git hash-object --no-filters "$h/skills/gone/lib/a.py")"; rm -f "$r/.git/objects/${b:0:2}/${b:2}"
rc=$(drop_run dl15)
check_rc  "DL: a version missing from the clone does not fail the deploy" 0 "$rc"
check_eq  "DL: a file with the content of another dropped file stays" yes "$(there dl15 .claude/rules/old.md)"
check_eq  "DL: a file that differs only in its line ends stays" yes "$(there dl15 .claude/skills/gone/SKILL.md)"
check_eq  "DL: a file whose content this clone lacks stays" yes "$(there dl15 .claude/skills/gone/lib/a.py)"
check_has "DL: and the reason is given" "KEEP .claude/skills/gone/lib/a.py: this clone lacks its content" "$TMP/dl15.out"
check_eq  "DL: control, the other dropped file goes" no "$(there dl15 .claude/hooks/old.sh)"

# The repo's new hooks.json no longer names the Cursor hook, the live one still
# does: the deploy replaces it first, so dry-run must predict the removal.
drop_fixture dl4
rc=$(drop_run dl4 --dry-run)
check_rc  "DL: dry-run exits 0" 0 "$rc"
check_eq  "DL: dry-run removes nothing" "yes yes" "$(there dl4 .claude/rules/old.md) $(there dl4 .cursor/hooks/old.sh)"
check_has "DL: dry-run names what it would remove" "Would remove .claude/rules/old.md" "$TMP/dl4.out"
check_has "DL: dry-run judges by the hooks.json it would deploy" "Would remove .cursor/hooks/old.sh" "$TMP/dl4.out"
rc=$(drop_run dl4)
check_eq  "DL: and the real run agrees" no "$(there dl4 .cursor/hooks/old.sh)"
# A --claude-only run leaves the live hooks.json as it is.
drop_fixture dl16
echo '{"hooks":{"stop":[{"command":"~/.claude/hooks/old.sh"}]}}' > "$TMP/dl16/home/.cursor/hooks.json"
rc=$(drop_run dl16 --claude-only --dry-run)
check_has "DL: dry-run judges by the hooks.json that stays live" "KEEP .claude/hooks/old.sh: $TMP/dl16/home/.cursor/hooks.json still registers it" "$TMP/dl16.out"
rc=$(drop_run dl16 --claude-only)
check_eq  "DL: and the real run agrees" yes "$(there dl16 .claude/hooks/old.sh)"

# The repo dropped hooks.json together with the hook it names. Dry-run sees it
# still there, so the real run must judge every file before it removes any.
drop_fixture dl21; r="$TMP/dl21/repo"
echo '{"hooks":{"stop":[{"command":"./hooks/old.sh"}]}}' | tee "$r/.cursor/hooks.json" > "$TMP/dl21/home/.cursor/hooks.json"
g "$r" commit -qam named; g "$r" rm -q .cursor/hooks.json; g "$r" commit -qm 'dropped too'
check_eq  "DL: dry-run and the real run agree when hooks.json is dropped too" same "$(dry_and_real dl21)"
check_eq  "DL: hooks.json goes, the hook it named stays for now" "no yes" "$(there dl21 .cursor/hooks.json) $(there dl21 .cursor/hooks/old.sh)"
rc=$(drop_run dl21)
check_eq  "DL: and goes with the next run" no "$(there dl21 .cursor/hooks/old.sh)"

drop_fixture dl5
rc=0; HOME="$TMP/dl5/home" bash "$TMP/dl5/repo/scripts/deploy.sh" --force > "$TMP/dl5.out" 2>&1 || rc=$?
check_eq  "DL: without --delete a dropped file stays" "0 yes" "$rc $(there dl5 .claude/rules/old.md)"
check_absent "DL: and the step is not mentioned" "no longer ships" "$TMP/dl5.out"

# Still in use: named by a settings file the deploy does not replace.
drop_fixture dl6
echo '{"hooks":{"Stop":[{"hooks":[{"command":"~\/.claude\/hooks\/old.sh"}]}]}}' > "$TMP/dl6/home/.claude/settings.json"
rc=$(drop_run dl6)
check_eq  "DL: a hook a settings file registers stays" yes "$(there dl6 .claude/hooks/old.sh)"
check_has "DL: and the reason is given" "KEEP .claude/hooks/old.sh: $TMP/dl6/home/.claude/settings.json still registers it" "$TMP/dl6.out"
check_eq  "DL: Claude's settings say nothing about Cursor's hook of that name" no "$(there dl6 .cursor/hooks/old.sh)"

# The repo once tracked files that belong to Claude. The deploy never ships
# them, so --delete does not take them either, however old their content is.
drop_fixture dl7
also_dropped dl7 .claude/plans/p.md .claude/history.jsonl
rc=$(drop_run dl7)
check_eq  "DL: a path the deploy leaves out is never removed" "yes yes" "$(there dl7 .claude/plans/p.md) $(there dl7 .claude/history.jsonl)"
check_eq  "DL: control, the rest of that repo's dropped files go" no "$(there dl7 .claude/rules/old.md)"

# A copy that is in the repo folder but not in git still ships.
drop_fixture dl8; echo second > "$TMP/dl8/repo/.claude/rules/old.md"
rc=$(drop_run dl8)
check_eq  "DL: a dropped file that lies in the repo folder again stays" yes "$(there dl8 .claude/rules/old.md)"
# And one that is in git but missing from the repo folder is not dropped.
drop_fixture dl17; command cp -f "$TMP/dl17/repo/.claude/CLAUDE.md" "$TMP/dl17/home/.claude/"; rm "$TMP/dl17/repo/.claude/CLAUDE.md"
rc=$(drop_run dl17)
check_eq  "DL: a file that git tracks but the repo folder lacks stays" yes "$(there dl17 .claude/CLAUDE.md)"

# Odd names: not ASCII, a folder that looks like an option, and one that is not
# even UTF-8 (in the history only, macOS cannot have such a file).
drop_fixture dl18; r="$TMP/dl18/repo"; bad="$(printf '.claude/!\351.md')"
also_dropped dl18 .claude/rules/café.md .claude/-dash/a.md .claude/plugins/p.json
g "$r" update-index --add --cacheinfo "100644,$(g "$r" rev-parse HEAD:.claude/CLAUDE.md),$bad"; g "$r" commit -qm bad
g "$r" rm -q --cached "$bad"; g "$r" commit -qm 'dropped too'
rc=$(LC_ALL=C.UTF-8 drop_run dl18 --no-plugins)
check_rc  "DL: odd names do not fail the deploy" 0 "$rc"
check_eq  "DL: dropped files with odd names are removed" "no no" "$(there dl18 .claude/rules/café.md) $(there dl18 .claude/-dash/a.md)"
check_eq  "DL: --no-plugins leaves plugins/ alone" yes "$(there dl18 .claude/plugins/p.json)"
rc=$(drop_run dl18)
check_eq  "DL: control, without it the dropped plugin file goes" no "$(there dl18 .claude/plugins/p.json)"

drop_fixture dl19 "$TMP/dl19"
rc=$(drop_run dl19)
check_eq  "DL: a repo that is a folder of a bigger one has its history too" no "$(there dl19 .claude/rules/old.md)"

# A git hook that runs the deploy exports GIT_DIR for its own repo.
drop_fixture dl22; o="$TMP/dl22/other"; mkdir -p "$o/.claude"
echo mine | tee "$o/.claude/mine.md" > "$TMP/dl22/home/.claude/mine.md"
echo x > "$o/.claude/x.md"; g "$o" init -q; g "$o" add -A; g "$o" commit -qm one; g "$o" rm -q .claude/mine.md; g "$o" commit -qm two
rc=$(GIT_DIR="$o/.git" drop_run dl22)
check_eq  "DL: with GIT_DIR set, a file that another repo dropped stays" yes "$(there dl22 .claude/mine.md)"
check_eq  "DL: and this repo's dropped files go" no "$(there dl22 .claude/rules/old.md)"

# A partial clone does not fetch old versions to judge by them.
missing() { g "$1" rev-list --objects --all --missing=print | grep -c '^?'; } # <repo>: how many objects the clone lacks
drop_fixture dl23; mv "$TMP/dl23/repo" "$TMP/dl23/origin"; g "$TMP/dl23/origin" config uploadpack.allowFilter true
git clone -q --filter=blob:none "file://$TMP/dl23/origin" "$TMP/dl23/repo"
before="$(missing "$TMP/dl23/repo")"
check_eq  "DL: control, the partial clone lacks old versions" yes "$([ "$before" -gt 0 ] && echo yes)"
check_eq  "DL: dry-run and the real run agree in a partial clone" same "$(dry_and_real dl23)"
check_has "DL: a file whose versions it lacks stays" "KEEP .claude/rules/old.md: this clone lacks its content" "$TMP/dl23.out"
check_eq  "DL: and nothing was fetched" "$before" "$(missing "$TMP/dl23/repo")"

# Links are not followed. The repo renamed a skill, and the old name lives on
# as a link to the new one.
drop_fixture dl9
mkdir -p "$TMP/dl9/repo/.claude/skills/new"; echo skill > "$TMP/dl9/repo/.claude/skills/new/SKILL.md"
g "$TMP/dl9/repo" add -A; g "$TMP/dl9/repo" commit -qm renamed
rm -r "$TMP/dl9/home/.claude/skills/gone"; ln -s new "$TMP/dl9/home/.claude/skills/gone"
mv "$TMP/dl9/home/.claude/rules/old.md" "$TMP/dl9/old.md"; ln -s "$TMP/dl9/old.md" "$TMP/dl9/home/.claude/rules/old.md"
rc=$(drop_run dl9)
check_eq  "DL: a symlink stays" yes "$(there dl9 .claude/rules/old.md)"
check_eq  "DL: a file that ships under its new name stays" yes "$(there dl9 .claude/skills/new/SKILL.md)"
check_has "DL: and the reason is given" "KEEP .claude/skills/gone/SKILL.md: reached through a symlink" "$TMP/dl9.out"

# What the overlay owns or declares deleted is the overlay's to remove. Its
# hooks.json stays live, so dry-run judges by that one.
drop_fixture dl10
make_overlay "$TMP/dl10/overlay"; echo second > "$TMP/dl10/overlay/.claude/rules/old.md"
mkdir -p "$TMP/dl10/overlay/.cursor"; command cp -f "$TMP/dl10/home/.cursor/hooks.json" "$TMP/dl10/overlay/.cursor/hooks.json"
g "$TMP/dl10/overlay" add -A; write_deletions "$TMP/dl10/overlay" .claude/hooks/old.sh; point_at dl10 "$TMP/dl10/overlay"
rc=$(drop_run dl10 --dry-run)
check_has "DL: dry-run keeps a hook the overlay's hooks.json registers" "KEEP .cursor/hooks/old.sh: $TMP/dl10/home/.cursor/hooks.json still registers it" "$TMP/dl10.out"
rc=$(drop_run dl10)
check_rc  "DL: --delete with an overlay exits 0" 0 "$rc"
check_eq  "DL: a file the overlay owns by now stays" yes "$(there dl10 .claude/rules/old.md)"
check_eq  "DL: a file the overlay declares deleted is left to its deploy" yes "$(there dl10 .claude/hooks/old.sh)"
check_eq  "DL: a hook the overlay's hooks.json registers stays" yes "$(there dl10 .cursor/hooks/old.sh)"
check_eq  "DL: control, the other dropped files go" no "$(there dl10 .claude/skills/gone)"
# Whatever the overlay's file is called, it stays and is not overwritten.
drop_fixture dl20; o="$TMP/dl20/overlay"; make_overlay "$o"; point_at dl20 "$o"
also_dropped dl20 .claude/rules/café.md '.claude/rules/a[1].md'
command cp -f "$TMP/dl20/home/.claude/rules/café.md" "$TMP/dl20/home/.claude/rules/a[1].md" "$o/.claude/rules/"
echo new > "$TMP/dl20/repo/.claude/rules/é.md"; echo overlay | tee "$o/.claude/rules/é.md" > "$TMP/dl20/home/.claude/rules/é.md"; g "$o" add -A
rc=$(drop_run dl20)
check_eq  "DL: overlay files with odd names stay" "yes yes" "$(there dl20 .claude/rules/café.md) $(there dl20 '.claude/rules/a[1].md')"
check_eq  "DL: and an overlay file with a non-ASCII name is not overwritten" overlay "$(cat "$TMP/dl20/home/.claude/rules/é.md")"

# One that is not even UTF-8 (in the index only, macOS cannot have such a file)
# must not stop the deploy, with or without --delete.
drop_fixture dl24; o="$TMP/dl24/overlay"; make_overlay "$o"; point_at dl24 "$o"
echo new > "$TMP/dl24/repo/.claude/rules/new.md"
g "$o" update-index --add --cacheinfo "100644,$(g "$o" hash-object -w "$TMP/dl24/repo/.claude/rules/new.md"),$(printf '.claude/!\351.md')"
rc=0; LC_ALL=en_US.UTF-8 HOME="$TMP/dl24/home" bash "$TMP/dl24/repo/scripts/deploy.sh" --force > "$TMP/dl24.out" 2>&1 || rc=$?
check_eq  "DL: an overlay name that is not UTF-8 does not stop a deploy" "0 yes" "$rc $(there dl24 .claude/rules/new.md)"

drop_fixture dl11; echo own > "$TMP/dl11/home/.cursor/hooks/mine.sh"
rc=$(drop_run dl11 --cursor-only)
check_rc  "DL: --cursor-only --delete exits 0" 0 "$rc"
check_eq  "DL: it removes the dropped Cursor hook only" "no yes yes" "$(there dl11 .cursor/hooks/old.sh) $(there dl11 .cursor/hooks/mine.sh) $(there dl11 .claude/rules/old.md)"

# A removal that fails is an error, not a silent leftover.
drop_fixture dl13; chmod 555 "$TMP/dl13/home/.claude/hooks"
rc=$(drop_run dl13); chmod 755 "$TMP/dl13/home/.claude/hooks"
check_rc  "DL: a file that cannot be removed fails the deploy" 1 "$rc"
check_has "DL: and is named" "ERROR: could not remove .claude/hooks/old.sh" "$TMP/dl13.out"
check_eq  "DL: the other dropped files still go" no "$(there dl13 .claude/rules/old.md)"

# Without the history there is nothing to judge by, so nothing is written.
drop_fixture dl12; rm -rf "$TMP/dl12/repo/.git"; echo new > "$TMP/dl12/repo/.claude/new.md"
rc=$(GIT_CEILING_DIRECTORIES="$TMP" drop_run dl12)
check_rc  "DL: --delete without a git repo exits 4" 4 "$rc"
check_has "DL: and says why" "ERROR: --delete needs the git history of $TMP/dl12/repo" "$TMP/dl12.out"
check_eq  "DL: and deploys nothing" "no yes" "$(there dl12 .claude/new.md) $(there dl12 .claude/rules/old.md)"
# An archive unpacked inside another repo: git answers, but knows none of these files.
g "$TMP/dl12" init -q; g "$TMP/dl12" commit -q --allow-empty -m other
rc=0; HOME="$TMP/dl12/home" bash "$TMP/dl12/repo/scripts/deploy.sh" --delete > "$TMP/dl12.out" 2>&1 || rc=$?
check_rc  "DL: --delete with only another repo's history exits 4" 4 "$rc"
check_eq  "DL: and that comes before the backup" no "$(there dl12 .config)"

# ── Case BT: tar's exit status decides whether the deploy goes on ──
# GNU tar exits 1 when a file changes while it reads it, and still writes the
# archive. On a Linux host with many live sessions under ~/.claude that aborted
# every deploy. bsdtar exits 1 on a real error such as an unreadable file, so
# exit 1 is benign for GNU tar only. A stub stands in for each flavour: it logs
# its arguments, writes the archive and exits <rc>.
GNU_BANNER='tar (GNU tar) 1.35'
BSD_BANNER='bsdtar 3.5.3 - libarchive 3.7.4 zlib/1.2.12 liblzma/5.4.3 bz2lib/1.0.8'
make_tar_stub() { # <path> <version-banner> <rc>
  cat > "$1" <<EOF
#!/usr/bin/env bash
if [ "\$1" = --version ]; then echo '$2'; exit 0; fi
printf '%s\n' "\$@" > '$1.args'
: > "\$2"
echo 'tar: stub exit $3' >&2
exit $3
EOF
  chmod +x "$1"
}
run_backup_with() { # <case> <version-banner> <rc>: claude deploy with backup through a stub tar; prints rc
  local d="$TMP/$1" rc=0
  make_fixture "$1"
  make_tar_stub "$d/tar" "$2" "$3"
  HOME="$d/home" DOTFILES_BACKUP_TAR="$d/tar" bash "$d/repo/scripts/deploy.sh" --claude-only > "$TMP/$1.out" 2>&1 || rc=$?
  echo "$rc"
}
deployed() { [ -e "$TMP/$1/home/.claude/CLAUDE.md" ] && echo yes || echo no; }
tar_got() { grep -qxF -e "$2" "$TMP/$1/tar.args" && echo yes || echo no; } # <case> <arg>

rc=$(run_backup_with bt1 "$GNU_BANNER" 1)
check_rc  "BT: GNU tar exit 1 lets the deploy go on" 0 "$rc"
check_has "BT: GNU tar exit 1 warns" "WARNING: files changed while tar read them" "$TMP/bt1.out"
check_eq  "BT: GNU tar exit 1 still deploys" yes "$(deployed bt1)"
check_eq  "BT: GNU tar gets --warning=no-file-changed" yes "$(tar_got bt1 --warning=no-file-changed)"

rc=$(run_backup_with bt2 "$GNU_BANNER" 2)
check_rc  "BT: GNU tar exit 2 aborts the deploy" 2 "$rc"
check_has "BT: GNU tar exit 2 names the failure" "ERROR: backup failed: tar exited 2" "$TMP/bt2.out"
check_eq  "BT: GNU tar exit 2 deploys nothing" no "$(deployed bt2)"

rc=$(run_backup_with bt3 "$BSD_BANNER" 1)
check_rc    "BT: bsdtar exit 1 aborts the deploy" 1 "$rc"
check_has   "BT: bsdtar exit 1 names the failure" "ERROR: backup failed: tar exited 1" "$TMP/bt3.out"
check_lacks "BT: bsdtar exit 1 does not warn as benign" "WARNING: files changed while tar read them" "$TMP/bt3.out"
check_eq    "BT: bsdtar exit 1 deploys nothing" no "$(deployed bt3)"
check_eq    "BT: bsdtar never gets the GNU-only flag" no "$(tar_got bt3 --warning=no-file-changed)"

# The host's own tar on a real error, an unreadable file: bsdtar exits 1 and
# GNU tar exits 2, so on a Mac this catches exit 1 tolerated for any flavour.
make_fixture bt4
echo secret > "$TMP/bt4/home/.claude/unreadable"
chmod 000 "$TMP/bt4/home/.claude/unreadable"
if [ -r "$TMP/bt4/home/.claude/unreadable" ]; then
  echo "SKIP: BT: an unreadable file is readable here (root?)"
else
  rc=0; HOME="$TMP/bt4/home" bash "$TMP/bt4/repo/scripts/deploy.sh" --claude-only > "$TMP/bt4.out" 2>&1 || rc=$?
  check_eq  "BT: the host tar's real error aborts the deploy" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
  check_has "BT: the host tar's real error names the failure" "ERROR: backup failed: tar exited" "$TMP/bt4.out"
  check_eq  "BT: the host tar's real error deploys nothing" no "$(deployed bt4)"
fi
chmod 600 "$TMP/bt4/home/.claude/unreadable"

# ── Case VH: the hook check flags scripts, not their documentation ──
# The check counted every non-executable file in a hooks dir, so the toolkit's
# .claude/hooks/README.md ended every deploy with "1 issue(s) found". Hooks are
# scripts that settings.json and hooks.json run by path; a Markdown file is
# never run. The files go through the repo so rsync carries their modes, as
# in a real deploy.
add_hook_file() { # <case> <name> <mode>: a file in the fixture repo's .claude/hooks
  local h="$TMP/$1/repo/.claude/hooks"
  mkdir -p "$h"
  case "$2" in
    *.md) echo '# Hooks' ;;
    *)    printf '#!/bin/bash\n' ;;
  esac > "$h/$2"
  chmod "$3" "$h/$2"
}
run_verify() { # <case>: claude deploy with no backup, so verify runs; prints rc
  local rc=0
  echo '{}' > "$TMP/$1/home/.claude/settings.json"
  HOME="$TMP/$1/home" bash "$TMP/$1/repo/scripts/deploy.sh" --force --claude-only > "$TMP/$1.out" 2>&1 || rc=$?
  echo "$rc"
}

make_fixture vh1
add_hook_file vh1 guard.sh 755
add_hook_file vh1 README.md 644
rc=$(run_verify vh1)
check_rc     "VH: deploy with a hooks README exits 0" 0 "$rc"
check_has    "VH: an executable hook passes" "hooks/guard.sh (executable)" "$TMP/vh1.out"
check_absent "VH: a README in a hooks dir is not flagged" "README.md (not executable)" "$TMP/vh1.out"
check_has    "VH: a README alone leaves the checks clean" "All checks passed." "$TMP/vh1.out"

# A home can have no hooks folder and no JSON file, for example when an overlay
# owns them and is not deployed yet. bash 3.2 (macOS) calls an empty array
# unbound under set -u, which ended the check halfway. Only the missing summary
# shows it: bash 3.2 hands the EXIT trap status 0, so the deploy still exits 0.
make_fixture vh3
make_overlay "$TMP/vh3/overlay"
echo '{}' > "$TMP/vh3/overlay/.claude/policy-limits.json"
git -C "$TMP/vh3/overlay" add .claude
printf '%s\n' "$TMP/vh3/overlay" > "$TMP/vh3/repo/scripts/deploy-overlay.local"
HOME="$TMP/vh3/home" bash "$TMP/vh3/repo/scripts/deploy.sh" --force --claude-only > "$TMP/vh3.out" 2>&1 || true
check_eq  "VH: the home has no JSON file and no hooks folder" "" \
  "$(cd "$TMP/vh3/home/.claude" && ls -d settings.json policy-limits.json remote-settings.json hooks 2>/dev/null || true)"
check_has "VH: with nothing of either kind to check, the check still reaches its summary" "2 issue(s) found." "$TMP/vh3.out"

make_fixture vh2
add_hook_file vh2 guard.sh 644
add_hook_file vh2 README.md 644
rc=$(run_verify vh2)
check_rc  "VH: deploy with a broken hook exits 0" 0 "$rc"
check_has "VH: a .sh hook without its exec bit is still flagged" "hooks/guard.sh (not executable)" "$TMP/vh2.out"
check_has "VH: only the broken hook is counted" "1 issue(s) found." "$TMP/vh2.out"

echo "==== Results: $pass passed, $fail failed ===="
[ "$fail" -eq 0 ]
