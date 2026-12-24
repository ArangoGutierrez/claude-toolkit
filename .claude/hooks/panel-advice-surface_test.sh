#!/bin/bash
# Tests for panel-advice-surface.sh, the PostToolUse(AskUserQuestion) hook that
# hands the background panel's advice to the session after the user
# answered. Run: bash panel-advice-surface_test.sh
set -u
HOOK="$(cd "$(dirname "$0")" && pwd)/panel-advice-surface.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/advice-surface-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
DIR="$TMP/advice"
mkdir -p "$DIR"
INPUT='{"tool_name":"AskUserQuestion","session_id":"uuid-1","tool_input":{"questions":[{"question":"Pick one"}]}}'

run_hook() {  # $1 session id, $2 extra env (space-separated k=v)
    env -u CLAUDE_PANEL_ADVICE_WAIT CLAUDE_PANEL_ADVICE_DIR="$DIR" CLAUDE_SESSION_ID="$1" $2 \
        bash -c "echo '$INPUT' | '$HOOK'"
}

# Test 1: advice ready -> one additionalContext JSON naming the verdict and
# summary, and both the advice file and the pending marker are consumed.
# Catches a hook that drops the advice or leaves it for the next question.
touch "$DIR/s1.pending"
cat > "$DIR/s1.json" <<'EOF'
{"created_at":"2026-12-01T00:00:00Z","session_id":"s1","advice":[{"question":"Pick one","recommended_label":"Option A (Recommended)","verdict":"SOFT-DISSENT","summary":"**Panel review:** 2 of 3 hold. codex → Option B: B is safer."}]}
EOF
OUT=$(run_hook s1 "") && RC=0 || RC=$?
if [ "$RC" != "0" ]; then echo "FAIL test1: exit $RC"; exit 1; fi
CTX=$(echo "$OUT" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)
EVENT=$(echo "$OUT" | jq -r '.hookSpecificOutput.hookEventName' 2>/dev/null)
if [ "$EVENT" != "PostToolUse" ]; then echo "FAIL test1: hookEventName '$EVENT'"; echo "$OUT"; exit 1; fi
EXPECTED='Panel advice (ran in the background; the question was not held for it). "Pick one": recommended Option A (Recommended); SOFT-DISSENT. **Panel review:** 2 of 3 hold. codex → Option B: B is safer. Mention this to the user in one line only if the panel dissents from the option they chose, or if it reports a dead seat.'
if [ "$CTX" != "$EXPECTED" ]; then
    echo "FAIL test1: additionalContext mismatch"
    echo "got:      $CTX"
    echo "expected: $EXPECTED"
    exit 1
fi
if [ -e "$DIR/s1.json" ] || [ -e "$DIR/s1.pending" ]; then
    echo "FAIL test1: advice or pending marker not consumed"; exit 1
fi

# Test 2: pending but no advice within the wait -> silent exit 0 after about
# the wait, pending marker removed. Catches an unbounded wait and a hook that
# prints an empty or broken JSON object.
touch "$DIR/s2.pending"
T0=$(date +%s)
OUT=$(run_hook s2 "CLAUDE_PANEL_ADVICE_WAIT=1") && RC=0 || RC=$?
T1=$(date +%s)
if [ "$RC" != "0" ] || [ -n "$OUT" ]; then echo "FAIL test2: rc=$RC out='$OUT'"; exit 1; fi
if [ $((T1 - T0)) -gt 3 ]; then echo "FAIL test2: waited $((T1 - T0))s for a 1s budget"; exit 1; fi
if [ -e "$DIR/s2.pending" ]; then echo "FAIL test2: pending marker left behind"; exit 1; fi

# Test 3: no pending marker -> immediate silent exit, even with a long wait.
# Catches a hook that delays every AskUserQuestion answer.
T0=$(date +%s)
OUT=$(run_hook s3 "CLAUDE_PANEL_ADVICE_WAIT=30") && RC=0 || RC=$?
T1=$(date +%s)
if [ "$RC" != "0" ] || [ -n "$OUT" ] || [ $((T1 - T0)) -gt 1 ]; then
    echo "FAIL test3: rc=$RC out='$OUT' took $((T1 - T0))s"; exit 1
fi

# Test 4: an advice file with no entries (no marked question) -> silent.
touch "$DIR/s4.pending"
echo '{"advice":[]}' > "$DIR/s4.json"
OUT=$(run_hook s4 "") && RC=0 || RC=$?
if [ "$RC" != "0" ] || [ -n "$OUT" ]; then echo "FAIL test4: rc=$RC out='$OUT'"; exit 1; fi
if [ -e "$DIR/s4.json" ]; then echo "FAIL test4: empty advice not consumed"; exit 1; fi

# Test 5: without CLAUDE_SESSION_ID the advice is found under the hook input's
# session_id. The two hooks run under different parent processes, so a $PPID
# key would never match the file validate-recommendation.sh had written.
touch "$DIR/uuid-1.pending"
echo '{"advice":[{"question":"Pick one","recommended_label":"A (Recommended)","verdict":"HOLD","summary":"3 of 3 hold."}]}' > "$DIR/uuid-1.json"
OUT=$(env -u CLAUDE_SESSION_ID -u CLAUDE_PANEL_ADVICE_WAIT CLAUDE_PANEL_ADVICE_DIR="$DIR" bash -c "echo '$INPUT' | '$HOOK'; exit \$?") && RC=0 || RC=$?
if [ "$RC" != "0" ] || ! echo "$OUT" | grep -qF '3 of 3 hold.'; then
    echo "FAIL test5: advice keyed by session_id not surfaced (rc=$RC out='$OUT')"; exit 1
fi

echo "PASS"
