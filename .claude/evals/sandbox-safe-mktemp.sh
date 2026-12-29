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
# Scope: shell scripts under .claude/{hooks,skills,evals,scripts} and, in a
# checkout, the repo's own scripts/ next to .claude. That folder was left out at
# first, and its tests did worse than fail: with an empty temp folder one built
# its fixture in the caller's checkout, and renamed main there (2026-07-19,
# 2026-12-13, 2026-12-29). The match is
# the ARGUMENTLESS invocation only: `$(mktemp)`, `$(mktemp -d)`, backtick forms,
# and a bare trailing `mktemp`. A call carrying a template or -p is correct and
# is not flagged, which is why the safe form is the documented remedy rather
# than a blanket ban. Comment lines are skipped: the prose above names the bad
# form on purpose, and so do several fixed files. Heredoc bodies are skipped
# too (see SCAN_AWK): a test that feeds probe lines to its own scanner keeps
# the bad form in a quoted heredoc, as data that never runs.
#
# Sibling harness: sandbox-safe-mktemp_test.sh (the runner excludes *_test.sh).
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
# Beside a deployed ~/.claude lies the user's home, which is not ours to scan.
ROOT="${SUBJECT%/.claude}"
also=""
if [ "$ROOT" != "$SUBJECT" ] && [ -e "$ROOT/.git" ] && [ -d "$ROOT/scripts" ]; then
  scan_dirs+=("$ROOT/scripts")
  also=" and ../scripts"
fi
if [ "${#scan_dirs[@]}" -eq 0 ]; then
  echo "EVAL $NAME: SKIP — no scannable directory under $SUBJECT"
  exit 2
fi

# Argumentless mktemp: optional short flags, then the end of the command.
# Covers $(mktemp), $(mktemp -d), `mktemp`, and a bare trailing `mktemp`.
# shellcheck disable=SC2016  # a regex, not shell: nothing in it expands
BARE_RE='(\$\(|`)[[:space:]]*mktemp([[:space:]]+-[a-zA-Z]+)*[[:space:]]*(\)|`)|(^|[;&|][[:space:]]*)mktemp([[:space:]]+-[a-zA-Z]+)*[[:space:]]*$'

# Prints `<rel>:<line number>:<line>` for each code line matching BARE_RE.
# Comment lines and heredoc bodies are not code. openers() lexes a code line
# just far enough to find each `<<WORD` or `<<-WORD` opener: quoted strings,
# comments, here-strings and arithmetic shifts (`(( a << b ))`) open nothing.
# A here-string needs no rule of its own: its third `<` ends the word empty.
# Bodies are then skipped up to their terminator line, with leading
# tabs stripped for `<<-`, in opener order when one line opens several.
# Fail closed: the body of a heredoc that never terminates is reported at the
# end, so an opener the lexer misread cannot hide the rest of the file.
# BARE_RE and the path come in through ENVIRON, not -v, which would rewrite the
# regex's backslash escapes.
# shellcheck disable=SC2016  # awk source, not shell: nothing in it expands
SCAN_AWK='
BEGIN {
  Q = "\047"; nq = 0; head = 0; held = 0
  re = ENVIRON["MKTEMP_BARE_RE"]; rel = ENVIRON["MKTEMP_REL"]
}
function openers(s,    i, n, c, w, j, strip, arith, prev) {
  n = length(s); arith = 0
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\") { i++; continue }
    if (c == Q) {
      j = index(substr(s, i + 1), Q)
      if (j == 0) return
      i += j; continue
    }
    if (c == "\"") {
      for (i++; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\\") i++
        else if (c == "\"") break
      }
      if (i > n) return
      continue
    }
    if (c == "#") {
      prev = (i == 1) ? " " : substr(s, i - 1, 1)
      if (index(" \t;&|(", prev)) return
      continue
    }
    if (substr(s, i, 2) == "((") { arith++; i++; continue }
    if (substr(s, i, 2) == "))" && arith > 0) { arith--; i++; continue }
    if (substr(s, i, 2) != "<<" || arith > 0) continue
    i += 2
    strip = 0
    if (substr(s, i, 1) == "-") { strip = 1; i++ }
    while (i <= n && index(" \t", substr(s, i, 1))) i++
    c = substr(s, i, 1); w = ""
    if (c == Q || c == "\"") {
      j = index(substr(s, i + 1), c)
      if (j == 0) return
      w = substr(s, i + 1, j - 1); i += j
    } else {
      if (c == "\\") i++
      while (i <= n && !index(" \t|&;()<>\"" Q, substr(s, i, 1))) {
        w = w substr(s, i, 1); i++
      }
      i--
    }
    if (w != "") { nq++; word[nq] = w; tabs[nq] = strip }
  }
}
{
  if (head < nq) {
    line = $0
    if (tabs[head + 1]) sub(/^\t+/, "", line)
    if (line == word[head + 1]) { head++; held = 0; next }
    if ($0 ~ re) hold[++held] = rel ":" FNR ":" $0
    next
  }
  if ($0 ~ /^[[:space:]]*#/) next
  if ($0 ~ re) print rel ":" FNR ":" $0
  openers($0)
}
END { for (k = 1; k <= held; k++) print hold[k] }
'

# An awk that cannot read a file prints a site line, so a scan error is a FAIL
# with a name, never a silent PASS.
hits="$(
  find "${scan_dirs[@]}" -type f \( -name '*.sh' -o -name '*.bash' \) -print0 2>/dev/null \
  | while IFS= read -r -d '' f; do
      rel="${f#"$SUBJECT"/}"
      # The "(" is for bash 3.2, which ends the $( ) at an unpaired ")".
      case "$rel" in ("$ROOT"/*) rel="../${rel#"$ROOT"/}" ;; esac
      MKTEMP_BARE_RE="$BARE_RE" MKTEMP_REL="$rel" awk "$SCAN_AWK" "$f" \
        || printf '%s:0:awk failed on this file, so it was not scanned\n' "$rel"
    done
)"

if [ -n "$hits" ]; then
  count="$(printf '%s\n' "$hits" | grep -c .)"
  printf '%s\n' "$hits" | sed 's/^/  /'
  echo "EVAL $NAME: FAIL — $count bare mktemp call site(s); use mktemp \"\${TMPDIR:-/tmp}/<name>.XXXXXX\" so the sandbox TMPDIR is honoured"
  exit 1
fi

echo "EVAL $NAME: PASS — no bare mktemp call site under $SUBJECT/{hooks,skills,evals,scripts}$also"
exit 0
