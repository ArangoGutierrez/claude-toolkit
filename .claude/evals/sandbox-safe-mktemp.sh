#!/usr/bin/env bash
# sandbox-safe-mktemp.sh: guards against bare `mktemp` in config shell scripts.
#
# Why: BSD mktemp on macOS resolves its directory through
# confstr(_CS_DARWIN_USER_TEMP_DIR), NOT through $TMPDIR. The agent sandbox
# rewrites the env var but cannot rewrite the confstr value, so a bare `mktemp`
# always targets /var/folders/... and always fails with "Operation not
# permitted" under the sandbox:
#
#   env TMPDIR : /tmp/claude-502
#   getconf    : /var/folders/qn/.../T/
#   mktemp             -> mkstemp failed on /var/folders/... : Operation not permitted
#   mktemp "$TMPDIR/x.XXXXXX" -> /tmp/claude-502/x.AbC123
#
# Observed twice. 2026-08-06: hooks/done-hook.sh wrote its bash-tail nowhere, so
# every acceptance bullet came back "no matching evidence" and /done returned a
# NO_EVIDENCE verdict caused by the hook. That fix was applied to the one file in
# hand with no sweep for siblings. 2026-09-02: scan-config.sh aborted rc=3 on
# three of three sandboxed trials, disabling the monthly config audit itself, and
# its own test harness failed too (an empty $TMP made paths resolve to /dirty at
# filesystem root). Two sightings of one bug earn an executable check, so a
# third does not land unnoticed.
#
# Contract (.claude/evals/README.md):
#   exit 0 PASS / 1 FAIL / 2 SKIP
#   last stdout line: `EVAL sandbox-safe-mktemp: PASS|FAIL|SKIP — <detail>`
#
# Scope: shell scripts under .claude/{hooks,skills,evals,scripts}. The match is
# the ARGUMENTLESS invocation only: `$(mktemp)`, `$(mktemp -d)`, backtick forms,
# and a bare trailing `mktemp`. A call carrying a template or -p is correct and
# is not flagged, which is why the safe form is the documented remedy rather
# than a blanket ban. Comment lines are skipped: the prose above names the bad
# form on purpose, and so do several fixed files.
set -uo pipefail

NAME="sandbox-safe-mktemp"

# Resolve the subject from THIS script's directory, never from $HOME: a
# $HOME/.claude/... default grades the DEPLOYED copy, so a repo regression stays
# green and the harness green-lights the wrong artifact.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_CLAUDE="$(cd "$SCRIPT_DIR/.." && pwd)"
SUBJECT="${EVAL_SUBJECT:-$REPO_CLAUDE}"
SUBJECT="${SUBJECT%/}"

if [ ! -d "$SUBJECT" ]; then
  echo "EVAL $NAME: SKIP — subject not found or not a directory ($SUBJECT)"
  exit 2
fi

scan_dirs=()
for d in hooks skills evals scripts; do
  [ -d "$SUBJECT/$d" ] && scan_dirs+=("$SUBJECT/$d")
done
if [ "${#scan_dirs[@]}" -eq 0 ]; then
  echo "EVAL $NAME: SKIP — no scannable directory under $SUBJECT"
  exit 2
fi

# Argumentless mktemp: optional short flags, then the end of the command.
# Covers $(mktemp), $(mktemp -d), `mktemp`, and a bare trailing `mktemp`.
BARE_RE='(\$\(|`)[[:space:]]*mktemp([[:space:]]+-[a-zA-Z]+)*[[:space:]]*(\)|`)|(^|[;&|][[:space:]]*)mktemp([[:space:]]+-[a-zA-Z]+)*[[:space:]]*$'

hits="$(
  find "${scan_dirs[@]}" -type f \( -name '*.sh' -o -name '*.bash' \) -print0 2>/dev/null \
  | while IFS= read -r -d '' f; do
      grep -nE "$BARE_RE" "$f" 2>/dev/null \
        | grep -vE '^[0-9]+:[[:space:]]*#' \
        | while IFS= read -r line; do
            printf '%s:%s\n' "${f#"$SUBJECT"/}" "$line"
          done
    done
)"

if [ -n "$hits" ]; then
  count="$(printf '%s\n' "$hits" | grep -c .)"
  printf '%s\n' "$hits" | sed 's/^/  /'
  echo "EVAL $NAME: FAIL — $count bare mktemp call site(s); use mktemp \"\${TMPDIR:-/tmp}/<name>.XXXXXX\" so the sandbox TMPDIR is honoured"
  exit 1
fi

echo "EVAL $NAME: PASS — no bare mktemp call site under $SUBJECT/{hooks,skills,evals,scripts}"
exit 0
