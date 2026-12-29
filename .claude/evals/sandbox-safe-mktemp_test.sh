#!/usr/bin/env bash
# sandbox-safe-mktemp_test.sh: discrimination test for sandbox-safe-mktemp.sh.
# The runner excludes *_test.sh, so this harness never runs as a real eval.
#
# Each case writes one fixture script to <subject>/scripts/f.sh, points the eval
# at it through EVAL_SUBJECT, and asserts the eval's EXACT output: every listed
# site and the verdict line. A return code alone does not discriminate, and a
# verdict line alone does not show WHICH line was flagged.
#
# Why the heredoc cases: a test that feeds probe lines to its own scanner keeps
# them in a quoted heredoc. That body is data, not code, yet a line-by-line grep
# flags it, so the eval failed on such a fixture in a deployed overlay forever.
# The eval now skips heredoc bodies. The remaining cases pin the edges of that
# skip, because a skip that swallows real code is worse than the false positive
# it fixes: code after a terminator is scanned again, a here-string, a quoted or
# commented `<<` and an arithmetic shift open no heredoc, and the body of a
# heredoc that never terminates is reported rather than hidden.
#
# Fixture lines spell the command as $MK, so this file holds no bare call site
# of its own when the eval scans the repo that ships it.
#
# shellcheck disable=SC2016  # single quotes keep fixture text literal on purpose
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVAL_SRC="$SCRIPT_DIR/sandbox-safe-mktemp.sh"
NAME="sandbox-safe-mktemp_test"
MK=mktemp
TAB="$(printf '\t')"
# The verdict contract requires an em dash; spelled in octal so this file holds none.
EM="$(printf '\342\200\224')"

[ -f "$EVAL_SRC" ] || { echo "$NAME: FAIL $EM missing input: $EVAL_SRC"; exit 1; }

# An unchecked mktemp leaves TMP empty and writes fixtures at the filesystem root.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/eval.XXXXXX")" || { echo "$NAME: FAIL $EM mktemp -d failed"; exit 1; }
case "$TMP" in
  /*) [ -d "$TMP" ] || { echo "$NAME: FAIL $EM mktemp -d gave no directory"; exit 1; } ;;
   *) echo "$NAME: FAIL $EM mktemp -d gave a non-absolute path: '$TMP'"; exit 1 ;;
esac
trap 'command rm -rf "$TMP"' EXIT

fails=0
cases=0
n=0

# Bare call sites, one per form the eval claims to catch.
BARE_D='T=$('"$MK"' -d)'
BARE_P='U=$('"$MK"')'
BARE_BT='V=`'"$MK"'`'
BARE_TAIL="$MK"
# Anchored forms: a template or -p carries the directory, so none is flagged.
SAFE_TPL='T=$('"$MK"' "${TMPDIR:-/tmp}/x.XXXXXX")'
SAFE_D='D=$('"$MK"' -d "$TMPDIR/d.XXXXXX")'
SAFE_P='P=$('"$MK"' -p "$TMPDIR")'
SAFE_TAIL="$MK"' "${TMPDIR:-/tmp}/y.XXXXXX"'

pass_line() {
  printf 'EVAL sandbox-safe-mktemp: PASS %s no bare mktemp call site under %s/{hooks,skills,evals,scripts}' "$EM" "$1"
}
fail_line() {
  printf 'EVAL sandbox-safe-mktemp: FAIL %s %s bare mktemp call site(s); use mktemp "${TMPDIR:-/tmp}/<name>.XXXXXX" so the sandbox TMPDIR is honoured' "$EM" "$1"
}
# One listed site: $1 line number, $2 the line as the fixture holds it.
site() { printf '  scripts/f.sh:%s:%s' "$1" "$2"; }

# Writes the next case's fixture: one line per argument. Sets D to its subject.
# Proves the write landed before the case is trusted.
fixture() {
  n=$((n + 1))
  D="$TMP/c$n"
  mkdir -p "$D/scripts" || { echo "$NAME: FAIL $EM mkdir failed: $D/scripts"; exit 1; }
  printf '%s\n' "$@" > "$D/scripts/f.sh"
  local got
  got="$(wc -l < "$D/scripts/f.sh" | tr -d '[:space:]')"
  [ "$got" = "$#" ] || { echo "$NAME: FAIL $EM fixture $n holds $got lines, want $#"; exit 1; }
}

# $1 case name, $2 expected rc, $3 the EXACT expected output. The output is
# stdout and stderr together, or stdout alone when $4 is "stdout".
run_case() {
  local name="$1" want_rc="$2" want="$3" streams="${4:-both}" out rc
  cases=$((cases + 1))
  if [ "$streams" = stdout ]; then
    out="$(EVAL_SUBJECT="$D" bash "$EVAL_SRC" 2>/dev/null)"
  else
    out="$(EVAL_SUBJECT="$D" bash "$EVAL_SRC" 2>&1)"
  fi
  rc=$?
  if [ "$rc" -eq "$want_rc" ] && [ "$out" = "$want" ]; then
    echo "  ok   $name (rc=$rc)"
    return
  fi
  echo "  FAIL $name: want rc=$want_rc, got rc=$rc"
  printf '%s\n' "$want" | sed 's/^/         want| /'
  printf '%s\n' "$out" | sed 's/^/         got | /'
  fails=$((fails + 1))
}

# -------------------------------------------- heredoc bodies are not flagged ---
# The shape of the deployed false positive: probe lines fed to a scanner.
fixture \
  'PROBE="$FIX/probe.sh"' \
  'cat > "$PROBE" <<'"'P'" \
  "$BARE_D" \
  'ok=$('"$MK"' -d) || exit 9' \
  'P' \
  'got=$(scan "$PROBE")'
run_case "single-quoted <<'P' body is not flagged" 0 "$(pass_line "$D")"

fixture \
  'cat <<EOF' \
  "$BARE_D" "$BARE_P" "$BARE_BT" "$BARE_TAIL" \
  'EOF'
run_case "unquoted <<EOF body is not flagged" 0 "$(pass_line "$D")"

fixture \
  'cat <<"EOF"' \
  "$BARE_D" "$BARE_P" \
  'EOF'
run_case 'double-quoted <<"EOF" body is not flagged' 0 "$(pass_line "$D")"

fixture \
  'if true; then' \
  "${TAB}cat <<-EOF" \
  "${TAB}${TAB}$BARE_D" \
  "${TAB}${TAB}$BARE_TAIL" \
  "${TAB}EOF" \
  'fi'
run_case "<<-EOF body with a tab-indented terminator is not flagged" 0 "$(pass_line "$D")"

fixture \
  'cat << EOF' \
  "$BARE_D" \
  'EOF' \
  'cat <<\END' \
  "$BARE_P" \
  'END'
run_case 'spaced << EOF and backslash <<\END bodies are not flagged' 0 "$(pass_line "$D")"

# ---------------------------------------------- code around a heredoc is scanned ---
fixture \
  'cat <<'"'P'" \
  "$BARE_D" \
  'P' \
  "$BARE_D"
run_case "bare mktemp after a quoted terminator is flagged" 1 \
  "$(site 4 "$BARE_D")
$(fail_line 1)"

fixture \
  'if true; then' \
  "${TAB}cat <<-EOF" \
  "${TAB}${TAB}$BARE_D" \
  "${TAB}EOF" \
  "${TAB}$BARE_P" \
  'fi'
run_case "bare mktemp after a <<- tab-indented terminator is flagged" 1 \
  "$(site 5 "${TAB}$BARE_P")
$(fail_line 1)"

fixture \
  'cat <<EOF > "$('"$MK"')"' \
  "$BARE_D" \
  'EOF'
run_case "bare mktemp on the opener line itself is flagged" 1 \
  "$(site 1 'cat <<EOF > "$('"$MK"')"')
$(fail_line 1)"

# Body A holds a line `B`: it is data there, so a scanner that kept only the last
# opener would end the skip at line 3 and flag lines 5 and 7.
fixture \
  'paste <<A <<'"'B'" \
  "$BARE_D" \
  'B' \
  'A' \
  "$BARE_P" \
  'B' \
  "$BARE_BT"
run_case "two openers on one line: bodies end in opener order, the line after B flagged" 1 \
  "$(site 7 "$BARE_BT")
$(fail_line 1)"

# ------------------------------------------- comments and anchored forms pass ---
fixture \
  "# $BARE_D" \
  "    # $BARE_BT" \
  "#$BARE_TAIL"
run_case "comment lines are not flagged" 0 "$(pass_line "$D")"

fixture "$SAFE_TPL" "$SAFE_D" "$SAFE_P" "$SAFE_TAIL"
run_case "anchored forms are not flagged" 0 "$(pass_line "$D")"

# ------------------------------- a << that opens no heredoc hides no code ---
# Each fixture closes with a line equal to the would-be terminator, so a scanner
# that took the << for an opener would skip the bare line and stay green.
fixture \
  'cat <<<EOF' \
  "$BARE_D" \
  'EOF'
run_case "here-string <<<EOF opens no heredoc" 1 \
  "$(site 2 "$BARE_D")
$(fail_line 1)"

fixture \
  'echo "cat <<EOF"' \
  "echo 'cat <<EOF'" \
  "$BARE_D" \
  'EOF'
run_case "<<EOF inside a quoted string opens no heredoc" 1 \
  "$(site 3 "$BARE_D")
$(fail_line 1)"

fixture \
  'true # cat <<EOF' \
  "$BARE_D" \
  'EOF'
run_case "<<EOF in a trailing comment opens no heredoc" 1 \
  "$(site 2 "$BARE_D")
$(fail_line 1)"

fixture \
  'n=$(( 1 << k ))' \
  "$BARE_D" \
  'k'
run_case "arithmetic shift << k opens no heredoc" 1 \
  "$(site 2 "$BARE_D")
$(fail_line 1)"

# Fail closed: an opener the scan misread must not hide the rest of the file.
fixture \
  'cat <<EOF' \
  "$BARE_D"
run_case "unterminated heredoc body is reported" 1 \
  "$(site 2 "$BARE_D")
$(fail_line 1)"

# The repo's own scripts/ folder, next to .claude. Its tests run in the sandbox as
# well, and one without a temp folder worked on the caller's checkout instead:
# 2026-07-19, 2026-12-13 and 2026-12-29, when it renamed main there.
repo_fixture() { # $1 = "git" makes it a checkout
  fixture '#!/usr/bin/env bash' "tmproot=\"\$($MK -d)\""
  mkdir -p "$D/.claude/scripts" && printf 'true\n' >"$D/.claude/scripts/clean.sh" \
    || { echo "$NAME: FAIL $EM cannot build the repo fixture"; exit 1; }
  [ "$1" != git ] || : >"$D/.git"
  D="$D/.claude"
}
repo_fixture git
run_case "a bare call in the repo's own scripts folder is flagged" 1 \
  "  ../scripts/f.sh:2:tmproot=\"\$($MK -d)\"
$(fail_line 1)"
repo_fixture no-git
run_case "a scripts folder beside a deployed .claude is not ours to scan" 0 "$(pass_line "$D")"
repo_fixture git
printf 'x="$(%s -d "${TMPDIR:-/tmp}/x.XXXXXX")" || exit 1\n' "$MK" >"$D/../scripts/f.sh"
run_case "a clean repo names the second folder it scanned" 0 "$(pass_line "$D") and ../scripts"

# Fail closed: a file awk cannot read is a named FAIL, never a silent PASS. Only
# stdout is compared, because each awk words its own open error.
fixture "$BARE_D"
chmod 000 "$D/scripts/f.sh"
if [ -r "$D/scripts/f.sh" ]; then
  cases=$((cases + 1))
  echo "  skip unreadable file is reported: mode 000 is still readable (root?)"
else
  run_case "unreadable file is reported, not passed" 1 \
    "$(site 0 'awk failed on this file, so it was not scanned')
$(fail_line 1)" stdout
fi

# ----------------------------------------------------------------- verdict ---
want_cases=20
if [ "$cases" -ne "$want_cases" ]; then
  echo "$NAME: FAIL $EM expected $want_cases cases, ran $cases"
  exit 1
fi
if [ "$fails" -eq 0 ]; then
  echo "$NAME: PASS $EM $cases/$cases cases; heredoc bodies are skipped for every opener form, and code after a terminator, a here-string, a quoted or commented << or an arithmetic shift is still scanned"
  exit 0
fi
echo "$NAME: FAIL $EM $fails of $cases cases wrong"
exit 1
