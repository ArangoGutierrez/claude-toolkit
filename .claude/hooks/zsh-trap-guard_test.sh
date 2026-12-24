#!/bin/bash
# Test zsh-trap-guard.py: the PreToolUse(Bash) hook that blocks two zsh traps
# the Bash tool keeps walking into, because it runs commands under zsh:
#   - $PIPESTATUS does not exist in zsh (empty; fatal under set -u).
#   - an unquoted word starting with '=' is EQUALS expansion: `echo =====`
#     aborts the whole command line, `[ a == b ]` fails, `=ls` is /bin/ls.
# Each block row pins the exact first stderr line; each allow row pins a
# neighbour the guard must NOT flip (quoted, [[ ]], heredoc body, bash -c).
#
# Exit 0 = every row passed, 1 = a row failed.
set -uo pipefail

# Resolve the subject SCRIPT_DIR-relative so worktree TDD exercises the repo
# copy under edit, not the deployed ~/.claude copy.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/zsh-trap-guard.py"
FAILED=0
PASSED=0

if ! command -v jq >/dev/null 2>&1; then
    echo "FAIL suite-prerequisite: jq is not on PATH; cannot build hook input"
    exit 1
fi

MSG_PIPESTATUS='BLOCKED: zsh has no $PIPESTATUS (empty, and fatal under set -u); use $pipestatus (1-indexed) or run the pipeline from a #!/bin/bash script.'
MSG_EQUALS="BLOCKED: zsh expands an unquoted word starting with '=' (echo ===== aborts the whole line; [ a == b ] fails; =ls becomes /bin/ls). Quote it or use [[ ]]."

# Fake shells: the guard only looks at a path's name and its execute bit, so the
# suite does not depend on which shells the host has installed.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/zsh-trap-guard.XXXXXX") || exit 1
[ -d "$WORK" ] || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin" "$WORK/bashonly"
for s in bin/zsh bin/bash bin/fish bashonly/bash; do
    printf '#!/bin/sh\n' > "$WORK/$s"; chmod +x "$WORK/$s"
done
PY_BIN=$(python3 -c 'import sys; print(sys.executable)')

# The environment of the hook. The trap rows below run as a zsh Bash tool.
HOOK_SHELL="$WORK/bin/zsh"
HOOK_CCS=""

# run_raw <stdin-text>: sets RC and ERR1 (first stderr line).
run_raw() {
    local out
    out=$(printf '%s' "$1" | SHELL="$HOOK_SHELL" CLAUDE_CODE_SHELL="$HOOK_CCS" "$HOOK" 2>&1 >/dev/null)
    RC=$?
    ERR1=$(printf '%s\n' "$out" | head -n 1)
}

run_cmd() {
    run_raw "$(jq -n --arg c "$1" '{tool_input:{command:$c}}')"
}

expect_block() {
    local name="$1" cmd="$2" msg="$3"
    run_cmd "$cmd"
    if [ "$RC" -eq 2 ] && [ "$ERR1" = "$msg" ]; then
        PASSED=$((PASSED + 1)); echo "PASS $name"
    else
        FAILED=$((FAILED + 1))
        echo "FAIL $name: want rc=2 + exact message, got rc=$RC stderr1=[$ERR1]"
    fi
}

expect_allow() {
    local name="$1" cmd="$2"
    run_cmd "$cmd"
    if [ "$RC" -eq 0 ]; then
        PASSED=$((PASSED + 1)); echo "PASS $name"
    else
        FAILED=$((FAILED + 1))
        echo "FAIL $name: want rc=0, got rc=$RC stderr1=[$ERR1]"
    fi
}

# --- block: EQUALS word ---
expect_block equals-run-of-equals  'echo =====; echo AFTER'  "$MSG_EQUALS"
expect_block equals-test-double-eq '[ a == b ] && echo x'    "$MSG_EQUALS"
expect_block equals-path-expansion 'echo =ls'                "$MSG_EQUALS"

# --- block: PIPESTATUS ---
expect_block pipestatus-braced-in-dquotes 'false | true; echo "${PIPESTATUS[0]}"' "$MSG_PIPESTATUS"
expect_block pipestatus-bare              'echo $PIPESTATUS'                       "$MSG_PIPESTATUS"

# --- allow ---
expect_allow equals-single-quoted   "echo '====='"
expect_allow equals-double-quoted   'echo "====="'
expect_allow test-single-eq         '[ a = b ] && echo x'
expect_allow dbracket-double-eq     '[[ a == b ]] && echo x'
expect_allow flag-with-double-eq    'git log --format==x'
expect_allow assignment-word        'echo a=b'
expect_allow zsh-pipestatus         'echo $pipestatus'
expect_allow pipestatus-in-bash-c   "bash -c 'echo \${PIPESTATUS[0]}'"
expect_allow arith-double-eq        '(( 1 == 1 )) && echo ok'
expect_allow arith-subst-double-eq  'echo $(( 2 == 2 ))'
expect_block arith-then-trap        '(( 1 == 1 )) && echo =====' "$MSG_EQUALS"

HEREDOC_CMD="cat > /tmp/x.sh <<'EOS'
echo \"\${PIPESTATUS[0]}\"
echo =====
EOS
bash /tmp/x.sh"
expect_allow heredoc-body           "$HEREDOC_CMD"
# <<- strips leading tabs from the terminator; the line after it is shell again.
expect_block heredoc-dash-tab-terminator $'cat <<-EOF\n\tbody\n\tEOF\necho =====' "$MSG_EQUALS"
# <<< is a here-string, not a heredoc: the next line must still be checked.
expect_block herestring-then-trap        'cat <<<x; echo ====='     "$MSG_EQUALS"
expect_block herestring-newline-trap     $'cat <<<x\necho ====='    "$MSG_EQUALS"
# An '=' word right after a separator or an opening paren.
expect_block equals-after-semicolon      'true;====='               "$MSG_EQUALS"
expect_block equals-after-paren          '(=ls)'                    "$MSG_EQUALS"

# --- comments: zsh drops `# ...` only where '#' starts a word ---
expect_allow comment-banner-line        $'# ===== step 1 =====\nls -la'
expect_allow comment-inline-double-eq   'ls  # check a == b later'
expect_allow comment-apostrophe-then-jq $'# don\'t need the header\njq \'.[] | select(.x == 1)\' f.json'
expect_allow comment-apostrophe-then-dq $'# it\'s fine\necho "it\'s a == b"'
expect_allow comment-after-separator    $'true;# a == b\necho ok'
expect_block comment-ends-at-newline    $'# it\'s step 1\necho =====' "$MSG_EQUALS"
expect_block hash-inside-word           'echo a#b ====='              "$MSG_EQUALS"
expect_block hash-dollar-param          'echo $# ====='               "$MSG_EQUALS"
expect_block hash-brace-length          'echo ${#x} ====='            "$MSG_EQUALS"
expect_block hash-in-dquotes            'echo "a #b" ====='           "$MSG_EQUALS"
# A word that starts with a quote is not an EQUALS word (zsh prints a=====).
expect_allow dquote-prefix-equals       'echo "a"====='

# --- backslash escapes: an escaped '$' or '=' is literal in zsh ---
expect_allow pipestatus-escaped-bash-c-dq 'bash -c "false | true; echo \${PIPESTATUS[0]}"'
expect_allow pipestatus-escaped-rg        'rg -n "\$PIPESTATUS" .claude/'
expect_allow pipestatus-escaped-commit-m  'git commit -m "docs: zsh lacks \$PIPESTATUS"'
expect_allow pipestatus-escaped-unquoted  'echo \$PIPESTATUS'
expect_allow equals-escaped-unquoted      'echo \====='
expect_allow dquote-escaped-quote         'echo "a \" == b"'
# A backslash-newline is a line continuation: the next line joins this word list.
expect_block continuation-then-equals     $'echo a \\\n=====' "$MSG_EQUALS"

# --- scanner state edges (each row kills one scanner mutant) ---
expect_block sq-closes-then-trap          "echo 'x' ====="          "$MSG_EQUALS"
expect_block escaped-char-then-hash       'echo \\#x ====='         "$MSG_EQUALS"
expect_block quote-then-hash              'echo ""#x ====='         "$MSG_EQUALS"
expect_block comment-after-paren-keeps-newline $'(true)# c\n=====' "$MSG_EQUALS"
expect_block equals-at-command-start      '=ls -la'                 "$MSG_EQUALS"
# zsh prints these literally: an escape or an empty quote sits between $ and the name.
expect_allow dollar-escaped-backslash-dq  'echo "$\\PIPESTATUS"'
expect_allow dollar-escaped-backslash     'echo $\\PIPESTATUS'
expect_allow dollar-empty-quote-name      "echo \$''PIPESTATUS"

# Malformed stdin must never block a command.
run_raw 'not json'
if [ "$RC" -eq 0 ]; then
    PASSED=$((PASSED + 1)); echo "PASS malformed-stdin"
else
    FAILED=$((FAILED + 1)); echo "FAIL malformed-stdin: want rc=0, got rc=$RC stderr1=[$ERR1]"
fi

# --- which shell the Bash tool runs: CLAUDE_CODE_SHELL, then $SHELL, then the
# first zsh, then bash, on the machine. Under bash both spellings are valid.
as_shell() { HOOK_CCS="$1"; HOOK_SHELL="$2"; }

as_shell "" "$WORK/bin/bash"
expect_allow bash-equals-word        'echo =====; echo AFTER'
expect_allow bash-pipestatus         'false | true; echo "${PIPESTATUS[0]}"'
as_shell "$WORK/bin/bash" "$WORK/bin/zsh"
expect_allow override-bash-over-zsh  'echo ====='
as_shell "$WORK/bin/zsh" "$WORK/bin/bash"
expect_block override-zsh-over-bash  'echo =====' "$MSG_EQUALS"
# An override that is not a working bash or zsh is ignored, as Claude Code does.
as_shell "$WORK/bin/fish" "$WORK/bin/bash"
expect_allow override-fish-ignored   'echo ====='
as_shell "$WORK/missing/zsh" "$WORK/bin/bash"
expect_allow override-missing-ignored 'echo ====='
as_shell "$WORK/bin/bash" ""
expect_allow override-with-no-shell  'echo ====='

# $SHELL is neither: search PATH and the standard folders, zsh before bash. The
# standard folders are real, so these rows replace them inside the subject.
search() { # <PATH> <std-dir> -> prints the shell name the guard settles on
    env -i PATH="$1" SHELL="$WORK/bin/fish" PYTHONDONTWRITEBYTECODE=1 "$PY_BIN" -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
g.STANDARD_DIRS = (sys.argv[2],)
print(g.bash_tool_shell())' "$HOOK" "$2" 2>&1
}
expect_search() {
    local name="$1" want="$2" got
    got=$(search "$3" "$4")
    if [ "$got" = "$want" ]; then
        PASSED=$((PASSED + 1)); echo "PASS $name"
    else
        FAILED=$((FAILED + 1)); echo "FAIL $name: want [$want], got [$got]"
    fi
}
expect_search search-prefers-zsh   zsh  "$WORK/bashonly:$WORK/bin" "$WORK/none"
expect_search search-bash-only     bash "$WORK/bashonly"           "$WORK/none"
expect_search search-standard-dir  zsh  "$WORK/bashonly"           "$WORK/bin"

echo "zsh-trap-guard_test: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ] || exit 1
exit 0
