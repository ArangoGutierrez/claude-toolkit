#!/bin/bash
# Test validate-recommendation.sh hook behavior.
set -o pipefail

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/validate-recommendation.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hooktest.XXXXXX") || exit 1
trap "rm -rf $TMP" EXIT

# Isolate the trace log so tests don't pollute ~/.claude/debug/.
export CLAUDE_PANEL_TRACE_LOG="$TMP/panel-trace.log"

if [ ! -x "$HOOK" ]; then
    echo "FAIL: hook missing or not executable: $HOOK"
    exit 1
fi

# Stand-in for macOS ioreg, so presence (the Mac's input idle time) is under
# test control instead of following whoever runs the suite. It answers only
# the IOHIDSystem query and prints the property lines in the shape the real
# tool does (`| | |   "HIDIdleTime" = <nanoseconds>`); any other query gets
# nothing, so a broken query reads as "idle unknown" and fails the presence
# tests. FAKE_HID_IDLE_NS sets the idle time; FAKE_HID_MODE=garbled prints a
# value that is not a number, and FAKE_HID_MODE=missing leaves the
# HIDIdleTime line out entirely.
HIDBIN="$TMP/hidbin"
mkdir -p "$HIDBIN"
cat > "$HIDBIN/ioreg" <<'FAKEIOREG'
#!/bin/bash
case " $* " in
    *" -c IOHIDSystem "*) ;;
    *) exit 1 ;;
esac
echo '    | | |   "IOProbeScore" = 0'
if [ "${FAKE_HID_MODE:-}" = "garbled" ]; then
    echo '    | | |   "HIDIdleTime" = <unreadable>'
elif [ "${FAKE_HID_MODE:-}" = "missing" ]; then
    :
else
    echo "    | | |   \"HIDIdleTime\" = ${FAKE_HID_IDLE_NS}"
fi
echo '    | | |   "HIDScrollCountIgnoreMomentumScrolls" = Yes'
FAKEIOREG
chmod +x "$HIDBIN/ioreg"

# One hour without input: the "away" path, where a marked question goes to
# the panel. run_hook defaults to it so tests 1-11 exercise the panel path as
# they did before presence existed; $envs can override it per test.
AWAY_NS=3600000000000

# The caller's shell may export panel knobs: CLAUDE_PANEL=advise turned test12
# red, CLAUDE_PANEL=off turned test9 red. Every hook invocation starts with
# this list so a test sees only what it sets itself. It names each
# CLAUDE_PANEL_* variable the hook reads, except CLAUDE_PANEL_TRACE_LOG, which
# every call sets explicitly. A test that needs one of them passes it after
# the list (through $envs in run_hook), which env applies after the unsets.
# TMUX, TMUX_PANE, SSH_TTY and CLAUDE_CODE_ENTRYPOINT are the Linux presence
# sources (tests 25-37): a runner inside tmux, ssh or the desktop app must not
# lend its own session to any test.
PANEL_ENV_UNSET=(-u CLAUDE_PANEL -u CLAUDE_PANEL_AWAY_AFTER -u CLAUDE_PANEL_TIMEOUT -u CLAUDE_PANEL_DEBUG -u CLAUDE_PANEL_PROFILE -u CLAUDE_PANEL_ADVICE_DIR -u TMUX -u TMUX_PANE -u SSH_TTY -u CLAUDE_CODE_ENTRYPOINT)

# Stand-in for `panel advise`: records its argv and a
# copy of the hook input it was handed, after a delay, so a test can prove
# the hook returned before the advisor finished. Every run_hook call points
# CLAUDE_PANEL_ADVISE_CMD at it, so no test ever starts the real panel.
ADVISEBIN="$TMP/advisebin"
mkdir -p "$ADVISEBIN"
cat > "$ADVISEBIN/advise" <<'FAKEADVISE'
#!/bin/bash
sleep "${FAKE_ADVISE_SLEEP:-2}"
out="$CLAUDE_PANEL_ADVICE_DIR/fake-advise-$CLAUDE_SESSION_ID"
printf '%s\n' "$@" > "$out.argv"
while [ $# -gt 0 ]; do
  [ "$1" = "--hook-input" ] && cp "$2" "$out.input"
  shift
done
FAKEADVISE
chmod +x "$ADVISEBIN/advise"
ADVICE_DIR="$TMP/advice"
mkdir -p "$ADVICE_DIR"

run_hook() {
    # $1: stdin JSON, $2: env vars (space-separated key=val), $3: optional session id
    local input="$1"; local envs="$2"; local sid="${3:-test-session}"
    env "${PANEL_ENV_UNSET[@]}" PATH="$HIDBIN:$PATH" FAKE_HID_IDLE_NS="$AWAY_NS" CLAUDE_PANEL_ADVISE_CMD="$ADVISEBIN/advise" CLAUDE_PANEL_ADVICE_DIR="$ADVICE_DIR" $envs TMPDIR="$TMP" CLAUDE_SESSION_ID="$sid" CLAUDE_PANEL_TRACE_LOG="$CLAUDE_PANEL_TRACE_LOG" bash -c "echo '$input' | '$HOOK'" 2>&1
    return $?
}

# Test 1: marker present → exit 2 (block) + stderr mentions skill
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"the recommended choice"},{"label":"Option B","description":"alt"}]}]},"session_id":"t1"}'
OUT=$(run_hook "$INPUT" "" "t1") && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test1: expected exit 2 (block), got $RC"
    echo "OUT: $OUT"
    exit 1
fi
if ! echo "$OUT" | grep -qi 'validate-recommendation'; then
    echo "FAIL test1: stderr should mention skill name"
    echo "OUT: $OUT"
    exit 1
fi
if [ ! -f "$TMP/claude-panel-t1.json" ]; then
    echo "FAIL test1: state file not written"
    exit 1
fi

# Test 2: no marker → exit 0 (approve), no state file
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t2"}'
run_hook "$INPUT" "" "t2" >/dev/null && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test2: expected exit 0, got $RC"
    exit 1
fi
if [ -f "$TMP/claude-panel-t2.json" ]; then
    echo "FAIL test2: state file should NOT exist"
    exit 1
fi

# Test 3: loop guard (Panel-flagged) → exit 0
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended; Panel-flagged)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t3"}'
run_hook "$INPUT" "" "t3" >/dev/null && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test3 loop guard: expected exit 0, got $RC"
    exit 1
fi
if [ -f "$TMP/claude-panel-t3.json" ]; then
    echo "FAIL test3: state file should NOT exist on loop guard"
    exit 1
fi

# Test 4: CLAUDE_PANEL=off bypasses panel even with marker
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"}]}]},"session_id":"t4"}'
run_hook "$INPUT" "CLAUDE_PANEL=off" "t4" >/dev/null && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test4 CLAUDE_PANEL=off: expected exit 0, got $RC"
    exit 1
fi
if [ -f "$TMP/claude-panel-t4.json" ]; then
    echo "FAIL test4: state file should NOT exist when panel off"
    exit 1
fi

# Test 5: malformed JSON → exit 0 (fail-open) + stderr log
INPUT='not valid json'
OUT=$(run_hook "$INPUT" "" "t5") && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test5 malformed: expected exit 0 (fail-open), got $RC"
    exit 1
fi

# Test 6: state file has expected keys
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t6"}'
run_hook "$INPUT" "" "t6" >/dev/null 2>&1 || true
STATE="$TMP/claude-panel-t6.json"
if [ ! -f "$STATE" ]; then
    echo "FAIL test6: state file missing"
    exit 1
fi
for key in session_id tool_input recommended_label timeout_seconds created_at; do
    if ! jq -e --arg k "$key" 'has($k)' "$STATE" >/dev/null 2>&1; then
        echo "FAIL test6: state file missing key: $key"
        cat "$STATE"
        exit 1
    fi
done
# State file must be mode 0600 (user-only). Defense-in-depth on shared /tmp.
# stat differs between BSD (macOS) and GNU (Linux); try both.
MODE=$(stat -f '%Lp' "$STATE" 2>/dev/null) || MODE=$(stat -c '%a' "$STATE" 2>/dev/null)
if [ "$MODE" != "600" ]; then
    echo "FAIL test6: state file mode is $MODE, expected 600"
    exit 1
fi

# Test 7: non-AskUserQuestion tool → exit 0 (no-op)
INPUT='{"tool_name":"Bash","tool_input":{"command":"ls"},"session_id":"t7"}'
run_hook "$INPUT" "" "t7" >/dev/null && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test7 wrong tool: expected exit 0, got $RC"
    exit 1
fi

# After test 1+ the trace log should exist and contain a trigger line for
# session t1 (default-on telemetry; lets the operator detect silent decay).
if [ ! -f "$CLAUDE_PANEL_TRACE_LOG" ]; then
    echo "FAIL telemetry: trace log not created at $CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
if ! grep -q 'event=trigger session=t1' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL telemetry: missing 'event=trigger session=t1' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 8: re-entry guard — if state file already exists for the session,
# hook bypasses (exit 0) and removes the stale state. Models the scenario
# where the skill failed mid-flight and the assistant re-issued the same
# AskUserQuestion; we must not loop.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t8"}'
# First call: hook blocks and writes state.
run_hook "$INPUT" "" "t8" >/dev/null 2>&1 || true
STATE8="$TMP/claude-panel-t8.json"
if [ ! -f "$STATE8" ]; then
    echo "FAIL test8 setup: state file not written by first call"
    exit 1
fi
# Second call (same session, same payload): re-entry path must approve.
run_hook "$INPUT" "" "t8" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test8 re-entry: expected exit 0 (bypass), got $RC"
    exit 1
fi
# Hook must remove the stale state file on bypass so the next legitimate
# session can start fresh.
if [ -f "$STATE8" ]; then
    echo "FAIL test8: hook must remove stale state file on re-entry bypass"
    exit 1
fi
# Third call after bypass: state is fresh, hook blocks again.
run_hook "$INPUT" "" "t8" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test8 post-bypass: expected exit 2 on fresh call, got $RC"
    exit 1
fi

# Test 9: collision-proof state-file path when CLAUDE_SESSION_ID is unset.
# Two concurrent Claude Code sessions both resolving SID to "unknown" would
# share the same state-file path and corrupt each other's skill execution
# (session A's panel-skill cleanup deletes the file session B is mid-read
# on). The hook must fall back to a per-process identifier instead of the
# shared "unknown" sentinel.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"}]}]}}'
# Away, so the hook reaches the state-file write this test is about; the
# exit 2 below proves it got there, or the absence check proves nothing.
env -u CLAUDE_SESSION_ID "${PANEL_ENV_UNSET[@]}" PATH="$HIDBIN:$PATH" FAKE_HID_IDLE_NS="$AWAY_NS" TMPDIR="$TMP" CLAUDE_PANEL_TRACE_LOG="$CLAUDE_PANEL_TRACE_LOG" \
    bash -c "echo '$INPUT' | '$HOOK'" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test9 setup: expected exit 2 (panel path, state file written), got $RC"
    exit 1
fi
if [ -f "$TMP/claude-panel-unknown.json" ]; then
    echo "FAIL test9 collision: hook wrote to the shared 'unknown' state-file path when CLAUDE_SESSION_ID was unset. Two concurrent CC sessions would collide here. Hook must fall back to a per-process id (e.g. \$PPID)."
    exit 1
fi

# Test 10: stale re-entry guard — a state file older than the 600s
# threshold is NOT a same-flight re-issue; it's a leftover from an
# earlier, unrelated run (e.g. the skill's cleanup silently no-op'd on a
# bad glob). The hook must discard it, log event=stale_state_replaced,
# and fall through to writing a FRESH state file + blocking (exit 2) —
# exactly as if this were the first trigger. This is the defect from the
# trace log: any leftover state file, however old, was bypassing the next
# unrelated paneled question.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t10"}'
STATE10="$TMP/claude-panel-t10.json"
# Seed a stale state file directly (not via a real hook call) so its
# mtime is fully under test control.
echo '{"session_id":"t10","tool_input":{},"recommended_label":"stale-placeholder","timeout_seconds":90,"created_at":"2020-01-01T00:00:00Z"}' > "$STATE10"
STALE_EPOCH=$(( $(date +%s) - 660 ))
STALE_TS=$(date -r "$STALE_EPOCH" +"%Y%m%d%H%M.%S" 2>/dev/null || date -d "@$STALE_EPOCH" +"%Y%m%d%H%M.%S")
touch -t "$STALE_TS" "$STATE10"

OUT=$(run_hook "$INPUT" "" "t10") && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test10 stale: expected exit 2 (fresh block after stale replace), got $RC"
    echo "OUT: $OUT"
    exit 1
fi
if [ ! -f "$STATE10" ]; then
    echo "FAIL test10 stale: a fresh state file should have been written after the stale one was replaced"
    exit 1
fi
if jq -e '.recommended_label == "stale-placeholder"' "$STATE10" >/dev/null 2>&1; then
    echo "FAIL test10 stale: state file still holds the stale placeholder content — it was not replaced"
    exit 1
fi
if ! grep -q 'event=stale_state_replaced session=t10' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test10 stale: missing 'event=stale_state_replaced session=t10' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 11: unreadable mtime must fail OPEN (bypass), never fail into the
# stale-replace path. A parse/stat failure turning into a block would be
# worse than the bug being fixed. Simulate a garbled/unreadable stat
# result (e.g. a TOCTOU race where the file vanished between the -f check
# and the stat call) by shadowing `stat` on PATH with a version that
# always fails to produce a parseable mtime.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"t11"}'
STATE11="$TMP/claude-panel-t11.json"
echo '{"session_id":"t11","tool_input":{},"recommended_label":"placeholder","timeout_seconds":90,"created_at":"2020-01-01T00:00:00Z"}' > "$STATE11"

FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/stat" <<'FAKESTAT'
#!/bin/bash
# Always produce unusable output, simulating an unreadable/garbled mtime
# (both the macOS -f and GNU -c forms hit this same fake binary).
exit 1
FAKESTAT
chmod +x "$FAKEBIN/stat"

# A minimal, space-free PATH. run_hook passes $envs to `env` UNQUOTED so that
# multiple KEY=VAL pairs split correctly, which means a value containing a
# space splits too. This machine's PATH holds six "Application Support/..."
# entries, so $FAKEBIN:$PATH made env try to run "Support/Claude/..." and
# return 127, a false failure that looked like the hook crashing. $HIDBIN
# stays first so the fake ioreg, not the real one in /usr/sbin, answers.
run_hook "$INPUT" "PATH=$HIDBIN:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" "t11" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test11 unreadable mtime: expected exit 0 (fail-open bypass), got $RC"
    exit 1
fi
if [ -f "$STATE11" ]; then
    echo "FAIL test11 unreadable mtime: hook should remove the state file on fail-open bypass"
    exit 1
fi
if ! grep -q 'event=reentry_bypass reason=unreadable session=t11' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test11 unreadable mtime: missing 'event=reentry_bypass reason=unreadable session=t11' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Presence. The panel stands in for the user while they are
# away. While they are using the Mac, a marked question goes straight to
# them instead. Presence is the Mac's input idle time (IOHIDSystem
# HIDIdleTime): under CLAUDE_PANEL_AWAY_AFTER seconds (default 600) is
# present. Every AskUserQuestion logs one presence line, marked or not, so
# the threshold can be tuned later against answer times in the transcripts.

# Test 12: a marked question while the Mac is in use (idle 30 s) goes
# straight to the user (background advisory): exit 0 at once, no
# state file, no trigger, a presence line, and the advisor started DETACHED
# with the hook input. The fake advisor sleeps 2 s, so a hook that waited
# for it would take at least that long. Catches a missing presence branch
# (blocks), a foreground advisor (delays the question) and a dropped advisor.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t12"}'
T0=$(python3 -c 'import time;print(time.time())')
OUT=$(run_hook "$INPUT" "FAKE_HID_IDLE_NS=30000000000" "t12") && RC=0 || RC=$?
T1=$(python3 -c 'import time;print(time.time())')
if [ "$RC" != "0" ]; then
    echo "FAIL test12 present: expected exit 0 (question goes to the user), got $RC"
    echo "OUT: $OUT"
    exit 1
fi
if ! python3 -c "import sys; sys.exit(0 if $T1 - $T0 < 1.5 else 1)"; then
    echo "FAIL test12 present: the hook waited for the advisor ($T0 -> $T1)"
    exit 1
fi
if [ -f "$TMP/claude-panel-t12.json" ]; then
    echo "FAIL test12 present: no panel state file should be written while the user is present"
    exit 1
fi
if grep -q 'event=trigger session=t12' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test12 present: the gating panel was triggered while the user is present"
    exit 1
fi
if ! grep -q 'event=presence session=t12 uuid=uuid-t12 hid_idle=30 marked=1 decision=present$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test12 present: missing 'event=presence session=t12 uuid=uuid-t12 hid_idle=30 marked=1 decision=present' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
for _ in $(seq 1 50); do
    [ -f "$ADVICE_DIR/fake-advise-t12.input" ] && break
    sleep 0.1
done
if ! grep -qxF -- "--hook-input" "$ADVICE_DIR/fake-advise-t12.argv" 2>/dev/null; then
    echo "FAIL test12 present: the background advisor did not start with --hook-input"
    exit 1
fi
if ! grep -qxF -- "$ADVICE_DIR/t12.json" "$ADVICE_DIR/fake-advise-t12.argv"; then
    echo "FAIL test12 present: the advisor was not told to write $ADVICE_DIR/t12.json"
    cat "$ADVICE_DIR/fake-advise-t12.argv"
    exit 1
fi
if [ "$(jq -r '.tool_input.questions[0].question' "$ADVICE_DIR/fake-advise-t12.input")" != "Pick one" ]; then
    echo "FAIL test12 present: the advisor did not get the hook input"
    exit 1
fi
if [ ! -f "$ADVICE_DIR/t12.pending" ]; then
    echo "FAIL test12 present: no pending marker for the surface hook"
    exit 1
fi

# Test 13: the same question after an hour without input runs the panel as
# before: exit 2, a state file, a trigger, and decision=away. Catches an
# inverted comparison that would treat a long idle as present.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t13"}'
OUT=$(run_hook "$INPUT" "FAKE_HID_IDLE_NS=3600000000000" "t13") && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test13 away: expected exit 2 (panel), got $RC"
    echo "OUT: $OUT"
    exit 1
fi
if [ ! -f "$TMP/claude-panel-t13.json" ]; then
    echo "FAIL test13 away: state file not written"
    exit 1
fi
if ! grep -q 'event=trigger session=t13' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test13 away: missing 'event=trigger session=t13' in trace log"
    exit 1
fi
if ! grep -q 'event=presence session=t13 uuid=uuid-t13 hid_idle=3600 marked=1 decision=away$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test13 away: missing 'event=presence session=t13 uuid=uuid-t13 hid_idle=3600 marked=1 decision=away' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 14: idle of exactly the threshold (600 s) counts as away. Catches an
# off-by-one (<= where < belongs) that keeps the panel off at the boundary.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t14"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=600000000000" "t14" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test14 boundary: an idle of exactly 600 s should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t14 uuid=uuid-t14 hid_idle=600 marked=1 decision=away$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test14 boundary: missing 'event=presence session=t14 uuid=uuid-t14 hid_idle=600 marked=1 decision=away' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 15: an idle time that is not a number reads as unknown, and the panel
# runs as it did before presence existed. Catches an unreadable value being
# treated as present (a 0 s default, or unknown routed to the user), which
# would silently skip the panel. The empty-value case is test 21.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t15"}'
run_hook "$INPUT" "FAKE_HID_MODE=garbled" "t15" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test15 garbled: an unreadable idle time should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t15 uuid=uuid-t15 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test15 garbled: missing 'event=presence session=t15 uuid=uuid-t15 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 16: no ioreg on PATH (not macOS) also reads as unknown and runs the
# panel. Catches a hook that crashes, or skips the panel, when the idle time
# cannot be read at all. /usr/bin keeps jq; ioreg lives in /usr/sbin.
NOIOREG_PATH="/usr/bin:/bin"
if (PATH="$NOIOREG_PATH"; command -v ioreg >/dev/null 2>&1); then
    echo "FAIL test16 setup: ioreg is reachable on $NOIOREG_PATH, so this test cannot simulate its absence"
    exit 1
fi
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t16"}'
run_hook "$INPUT" "PATH=$NOIOREG_PATH" "t16" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test16 no ioreg: a missing ioreg should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t16 uuid=uuid-t16 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test16 no ioreg: missing 'event=presence session=t16 uuid=uuid-t16 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 17: an unmarked question is approved and still logs a presence line
# (marked=0, no decision). Catches logging only marked questions: the
# unmarked ones are most of the data for tuning the threshold.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t17"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=30000000000" "t17" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test17 unmarked: expected exit 0, got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t17 uuid=uuid-t17 hid_idle=30 marked=0 decision=-$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test17 unmarked: missing 'event=presence session=t17 uuid=uuid-t17 hid_idle=30 marked=0 decision=-' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 18: CLAUDE_PANEL_AWAY_AFTER moves the threshold. With 60 s, a 120 s
# idle is away and runs the panel. Catches the override being ignored: the
# 600 s default would call 120 s present.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t18"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=120000000000 CLAUDE_PANEL_AWAY_AFTER=60" "t18" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test18 override: with CLAUDE_PANEL_AWAY_AFTER=60 a 120 s idle should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t18 uuid=uuid-t18 hid_idle=120 marked=1 decision=away$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test18 override: missing 'event=presence session=t18 uuid=uuid-t18 hid_idle=120 marked=1 decision=away' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 19: a non-numeric CLAUDE_PANEL_AWAY_AFTER falls back to 600 s, so a
# 120 s idle is present. Catches the value coercing to 0, which would call
# every question away and run the panel on all of them.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t19"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=120000000000 CLAUDE_PANEL_AWAY_AFTER=ten" "t19" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test19 bad override: CLAUDE_PANEL_AWAY_AFTER=ten should fall back to 600 s, so a 120 s idle is present (exit 0), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t19 uuid=uuid-t19 hid_idle=120 marked=1 decision=present$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test19 bad override: missing 'event=presence session=t19 uuid=uuid-t19 hid_idle=120 marked=1 decision=present' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 20: the present path removes this session's leftover state file, and
# only that one. Catches a leftover surviving it (the re-entry guard would
# read the next away question, inside 600 s, as a same-flight re-issue and
# skip the panel) and a cleanup wide enough to delete another session's
# in-flight state file (the collision class test 9 guards).
STATE20="$TMP/claude-panel-t20.json"
OTHER20="$TMP/claude-panel-other-session.json"
echo '{"session_id":"t20","tool_input":{},"recommended_label":"leftover","timeout_seconds":90,"created_at":"2020-01-01T00:00:00Z"}' > "$STATE20"
echo '{"session_id":"other-session","tool_input":{},"recommended_label":"in-flight","timeout_seconds":90,"created_at":"2020-01-01T00:00:00Z"}' > "$OTHER20"
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t20"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=30000000000" "t20" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test20 leftover: expected exit 0 (present), got $RC"
    exit 1
fi
if [ -f "$STATE20" ]; then
    echo "FAIL test20 leftover: the present path left this session's state file behind"
    exit 1
fi
if [ ! -f "$OTHER20" ]; then
    echo "FAIL test20 leftover: the present path deleted another session's state file"
    exit 1
fi
if ! grep -q 'event=presence session=t20 uuid=uuid-t20 hid_idle=30 marked=1 decision=present$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test20 leftover: missing 'event=presence session=t20 uuid=uuid-t20 hid_idle=30 marked=1 decision=present' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 21: ioreg output with no HIDIdleTime line reads as unknown, and the
# panel runs. Catches the empty-string-as-zero coercion: without the numeric
# check, bash arithmetic turns the empty value into 0 s, which reads as
# present and skips the panel silently.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t21"}'
run_hook "$INPUT" "FAKE_HID_MODE=missing" "t21" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test21 no idle line: ioreg output without a HIDIdleTime line should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t21 uuid=uuid-t21 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test21 no idle line: missing 'event=presence session=t21 uuid=uuid-t21 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 22: an idle time too large for bash arithmetic reads as unknown.
# Catches 64-bit wraparound: bash wraps values above 2^63, and UINT64_MAX
# nanoseconds divides to 0 s, present, which would skip the panel.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t22"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=18446744073709551615" "t22" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test22 overflow: an idle time of UINT64_MAX ns should run the panel (exit 2), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t22 uuid=uuid-t22 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test22 overflow: missing 'event=presence session=t22 uuid=uuid-t22 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 23: CLAUDE_PANEL=advise no longer blocks while the user is present
# (background advice replaced that): exit 0, no state file, the advisor starts in the
# background, and the presence line still says decision=advise so the census
# can tell the modes apart. Catches advise mode still gating the question.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t23"}'
run_hook "$INPUT" "FAKE_HID_IDLE_NS=30000000000 CLAUDE_PANEL=advise FAKE_ADVISE_SLEEP=0" "t23" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test23 advise: advise mode must not block while the user is present (exit 0), got $RC"
    exit 1
fi
if [ -f "$TMP/claude-panel-t23.json" ]; then
    echo "FAIL test23 advise: no gating state file should be written in advise mode"
    exit 1
fi
if ! grep -q 'event=presence session=t23 uuid=uuid-t23 hid_idle=30 marked=1 decision=advise$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test23 advise: missing 'event=presence session=t23 uuid=uuid-t23 hid_idle=30 marked=1 decision=advise' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
for _ in $(seq 1 50); do
    [ -f "$ADVICE_DIR/fake-advise-t23.argv" ] && break
    sleep 0.1
done
if [ ! -f "$ADVICE_DIR/fake-advise-t23.argv" ]; then
    echo "FAIL test23 advise: the background advisor did not start"
    exit 1
fi

# Test 24: the block message sends the session to the directive's action,
# not to the bare verdict. A HOLD on a high-stakes fork still asks the user,
# so feedback reading "HOLD (auto-proceed)" would route around the stakes
# policy.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t24"}'
OUT=$(run_hook "$INPUT" "" "t24") && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test24 feedback: expected exit 2 (block), got $RC"
    exit 1
fi
if ! echo "$OUT" | grep -qxF "  3. Act on the directive's action: proceed, proceed_noted, ask_with_review or ask"; then
    echo "FAIL test24 feedback: step 3 should send the session to the directive's action"
    echo "OUT: $OUT"
    exit 1
fi
if echo "$OUT" | grep -qF 'HOLD (auto-proceed)'; then
    echo "FAIL test24 feedback: the block message still says HOLD (auto-proceed)"
    exit 1
fi

# Linux presence: with no ioreg, idle comes from tmux (now minus
# the most recent client_activity among the session's attached clients) or,
# outside tmux, from the access time of $SSH_TTY. Anything unreadable stays
# unknown. LINUXBIN holds a fake tmux and a date shim; the shim pins
# `date +%s` to FAKE_NOW so the idle seconds are exact, and passes any other
# date call through. The fake tmux answers only the two queries the hook
# makes for session $4 (anything else exits 1, so a hook that lists every
# client on the server reads as unknown). FAKE_TMUX_AGO is a comma-separated
# list of client ages in seconds, one output line each; FAKE_TMUX_MODE=garbage
# prints a line that is not a time, and FAKE_TMUX_MODE=mixed prints a client
# 30 s ago followed by such a line.
LINUXBIN="$TMP/linuxbin"
mkdir -p "$LINUXBIN"
cat > "$LINUXBIN/tmux" <<'FAKETMUX'
#!/bin/bash
if [ "$*" = 'display-message -p #{session_id}' ]; then
    echo '$4'
    exit 0
fi
if [ "$*" = 'list-clients -t $4 -F #{client_activity}' ]; then
    if [ "${FAKE_TMUX_MODE:-}" = "garbage" ]; then
        echo 'not-a-time'
        exit 0
    fi
    if [ "${FAKE_TMUX_MODE:-}" = "mixed" ]; then
        echo $((FAKE_NOW - 30))
        echo 'not-a-time'
        exit 0
    fi
    IFS=, read -r -a ages <<< "${FAKE_TMUX_AGO:-}"
    for age in "${ages[@]}"; do
        echo $((FAKE_NOW - age))
    done
    exit 0
fi
exit 1
FAKETMUX
cat > "$LINUXBIN/date" <<'FAKEDATE'
#!/bin/bash
if [ "$*" = "+%s" ] && [ -n "${FAKE_NOW:-}" ]; then
    echo "$FAKE_NOW"
    exit 0
fi
exec /bin/date "$@"
FAKEDATE
chmod +x "$LINUXBIN/tmux" "$LINUXBIN/date"
LINUX_PATH="$LINUXBIN:/usr/bin:/bin"
if (PATH="$LINUX_PATH"; command -v ioreg >/dev/null 2>&1); then
    echo "FAIL linux setup: ioreg is reachable on $LINUX_PATH, so these tests cannot simulate its absence"
    exit 1
fi
FAKE_NOW=$(/bin/date +%s)
FAKE_TMUX_SOCK="TMUX=$TMP/tmux-sock,1,0"
set_times() {
    # $1: path, $2: atime, $3: mtime (epoch seconds). The two differ in every
    # case on purpose: on a real pty mtime is the last OUTPUT, which Claude
    # itself keeps fresh, so a hook reading mtime must flip a test.
    python3 -c 'import os,sys; os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[3])))' "$1" "$2" "$3"
}

# Test 25: inside tmux, three attached clients, idle an hour, 30 s and two
# hours: the most recent counts, so the user is present and the question goes
# straight to them. The most recent is the middle line, which catches a
# missing tmux branch (unknown), reading the first client (3600, away) or the
# last one (7200, away), and a wrong sign.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t25"}'
run_hook "$INPUT" "PATH=$LINUX_PATH $FAKE_TMUX_SOCK FAKE_NOW=$FAKE_NOW FAKE_TMUX_AGO=3600,30,7200 FAKE_ADVISE_SLEEP=0" "t25" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test25 tmux present: expected exit 0 (question goes to the user), got $RC"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
if ! grep -q 'event=presence session=t25 uuid=uuid-t25 hid_idle=30 marked=1 decision=present$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test25 tmux present: missing 'event=presence session=t25 uuid=uuid-t25 hid_idle=30 marked=1 decision=present' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 26: inside tmux, the only client idle an hour is away: the panel runs.
# Catches an inverted comparison on the tmux path.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t26"}'
run_hook "$INPUT" "PATH=$LINUX_PATH $FAKE_TMUX_SOCK FAKE_NOW=$FAKE_NOW FAKE_TMUX_AGO=3600" "t26" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test26 tmux away: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t26 uuid=uuid-t26 hid_idle=3600 marked=1 decision=away$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test26 tmux away: missing 'event=presence session=t26 uuid=uuid-t26 hid_idle=3600 marked=1 decision=away' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 27: outside tmux, $SSH_TTY last read 30 s ago is present, though its
# mtime is an hour old. Catches a missing SSH_TTY branch (unknown) and
# reading mtime instead of atime (3600, away).
TTY27="$TMP/tty27"
: > "$TTY27"
set_times "$TTY27" "$((FAKE_NOW - 30))" "$((FAKE_NOW - 3600))"
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t27"}'
run_hook "$INPUT" "PATH=$LINUX_PATH SSH_TTY=$TTY27 FAKE_NOW=$FAKE_NOW FAKE_ADVISE_SLEEP=0" "t27" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test27 ssh tty present: expected exit 0 (question goes to the user), got $RC"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
if ! grep -q 'event=presence session=t27 uuid=uuid-t27 hid_idle=30 marked=1 decision=present$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test27 ssh tty present: missing 'event=presence session=t27 uuid=uuid-t27 hid_idle=30 marked=1 decision=present' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 28: tmux answering with a value that is not a time reads as unknown
# and runs the panel. Catches garbage coerced to 0 s (present).
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t28"}'
run_hook "$INPUT" "PATH=$LINUX_PATH $FAKE_TMUX_SOCK FAKE_NOW=$FAKE_NOW FAKE_TMUX_MODE=garbage" "t28" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test28 tmux garbage: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t28 uuid=uuid-t28 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test28 tmux garbage: missing 'event=presence session=t28 uuid=uuid-t28 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 29: a tmux binary that would answer 30 s, but TMUX unset (not inside
# tmux) and no SSH_TTY, is unknown. Catches a hook that asks tmux without
# checking $TMUX and reads some other session's clients.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t29"}'
run_hook "$INPUT" "PATH=$LINUX_PATH FAKE_NOW=$FAKE_NOW FAKE_TMUX_AGO=30" "t29" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test29 no tmux no tty: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t29 uuid=uuid-t29 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test29 no tmux no tty: missing 'event=presence session=t29 uuid=uuid-t29 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 30: $SSH_TTY naming a file that does not exist is unknown. Catches an
# unreadable atime coerced to 0 (an idle of FAKE_NOW, away by accident) or
# to now (present).
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t30"}'
run_hook "$INPUT" "PATH=$LINUX_PATH SSH_TTY=$TMP/no-such-tty FAKE_NOW=$FAKE_NOW" "t30" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test30 missing tty: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t30 uuid=uuid-t30 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test30 missing tty: missing 'event=presence session=t30 uuid=uuid-t30 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 31: an $SSH_TTY access time 100 s in the future is out of range and
# reads as unknown, though its mtime is 30 s ago. Catches a negative idle
# (-100 < 600) read as present, and reading mtime instead (30, present).
TTY31="$TMP/tty31"
: > "$TTY31"
set_times "$TTY31" "$((FAKE_NOW + 100))" "$((FAKE_NOW - 30))"
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t31"}'
run_hook "$INPUT" "PATH=$LINUX_PATH SSH_TTY=$TTY31 FAKE_NOW=$FAKE_NOW" "t31" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test31 future atime: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t31 uuid=uuid-t31 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test31 future atime: missing 'event=presence session=t31 uuid=uuid-t31 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 32: tmux lists a client active 30 s ago and then a line that is not a
# time: every line must parse, so this is unknown. Catches skipping the bad
# line and keeping the good one (30, present).
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t32"}'
run_hook "$INPUT" "PATH=$LINUX_PATH $FAKE_TMUX_SOCK FAKE_NOW=$FAKE_NOW FAKE_TMUX_MODE=mixed" "t32" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test32 tmux mixed: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t32 uuid=uuid-t32 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test32 tmux mixed: missing 'event=presence session=t32 uuid=uuid-t32 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 33: inside tmux, tmux answers with no usable client, and $SSH_TTY
# was read 30 s ago: once tmux answers its result stands, so this is
# unknown. Inside tmux SSH_TTY is inherited from whoever started the session
# and may name a stale or reused tty. Catches falling through to SSH_TTY
# (30, present).
TTY33="$TMP/tty33"
: > "$TTY33"
set_times "$TTY33" "$((FAKE_NOW - 30))" "$((FAKE_NOW - 30))"
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t33"}'
run_hook "$INPUT" "PATH=$LINUX_PATH $FAKE_TMUX_SOCK SSH_TTY=$TTY33 FAKE_NOW=$FAKE_NOW FAKE_TMUX_MODE=garbage" "t33" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test33 tmux no fall-through: expected exit 2 (panel), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t33 uuid=uuid-t33 hid_idle=na marked=1 decision=unknown$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test33 tmux no fall-through: missing 'event=presence session=t33 uuid=uuid-t33 hid_idle=na marked=1 decision=unknown' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi

# Test 34: a session the Claude desktop app runs on Linux has neither tmux nor
# $SSH_TTY, only CLAUDE_CODE_ENTRYPOINT=claude-desktop. The panel cannot settle
# an untagged fork, so the question goes straight to the user and the advisor
# starts. The idle time stays "na": nothing measured it. Catches the entrypoint
# being ignored (unknown, the panel holds every question).
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t34"}'
run_hook "$INPUT" "PATH=$LINUX_PATH CLAUDE_CODE_ENTRYPOINT=claude-desktop FAKE_NOW=$FAKE_NOW FAKE_ADVISE_SLEEP=0" "t34" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test34 linux desktop: expected exit 0 (question goes to the user), got $RC"
    exit 1
fi
if ! grep -q 'event=presence session=t34 uuid=uuid-t34 hid_idle=na marked=1 decision=present reason=desktop$' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test34 linux desktop: missing 'event=presence session=t34 uuid=uuid-t34 hid_idle=na marked=1 decision=present reason=desktop' in trace log"
    cat "$CLAUDE_PANEL_TRACE_LOG"
    exit 1
fi
for _ in $(seq 1 50); do
    [ -f "$ADVICE_DIR/fake-advise-t34.argv" ] && break
    sleep 0.1
done
if [ ! -f "$ADVICE_DIR/fake-advise-t34.argv" ]; then
    echo "FAIL test34 linux desktop: the background advisor did not start"
    exit 1
fi

# Test 35: any other entrypoint on Linux (a plain `claude` in a shell with no
# tty to read) stays unknown. Catches testing that the variable is set
# instead of what it says.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t35"}'
run_hook "$INPUT" "PATH=$LINUX_PATH CLAUDE_CODE_ENTRYPOINT=cli FAKE_NOW=$FAKE_NOW" "t35" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test35 linux cli: expected exit 2 (panel), got $RC"
    exit 1
fi

# Test 36: on the Mac the desktop app does not count as presence: an hour
# without input is still away. Catches the entrypoint check leaking out of
# the Linux branch, which would switch the away path off on the Mac.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t36"}'
run_hook "$INPUT" "CLAUDE_CODE_ENTRYPOINT=claude-desktop" "t36" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test36 mac desktop away: expected exit 2 (panel), got $RC"
    exit 1
fi

# Test 37: a tmux or ssh terminal that can be read still decides, whatever the
# entrypoint says: an ssh tty idle an hour is away. Catches the desktop check
# running before the terminal checks.
TTY37="$TMP/tty37"
: > "$TTY37"
set_times "$TTY37" "$((FAKE_NOW - 3600))" "$((FAKE_NOW - 3600))"
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t37"}'
run_hook "$INPUT" "PATH=$LINUX_PATH SSH_TTY=$TTY37 CLAUDE_CODE_ENTRYPOINT=claude-desktop FAKE_NOW=$FAKE_NOW" "t37" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test37 ssh beats desktop: expected exit 2 (panel), got $RC"
    exit 1
fi

# Test 40: CLAUDE_PANEL_AWAY_AFTER=0 still runs the panel on every marked
# question, in a Linux desktop session too: it is the documented switch for
# unattended sessions. Catches the desktop check ignoring it.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t40"}'
run_hook "$INPUT" "PATH=$LINUX_PATH CLAUDE_CODE_ENTRYPOINT=claude-desktop CLAUDE_PANEL_AWAY_AFTER=0 FAKE_NOW=$FAKE_NOW" "t40" >/dev/null 2>&1 && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test40 always-panel switch: expected exit 2 (panel), got $RC"
    exit 1
fi

# Test 38: without CLAUDE_SESSION_ID (Claude Code does not set it for hooks)
# the files are named after the hook input's session_id, not $PPID. Every hook
# call can run under a new parent process, so a pid key hides the advice from
# panel-advice-surface.sh and the state file from the re-entry guard. The
# second call is the same question from another parent: the guard must see the
# first call's file and approve.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]}]},"session_id":"uuid-t38"}'
run_hook_no_sid() {
    env -u CLAUDE_SESSION_ID "${PANEL_ENV_UNSET[@]}" PATH="$HIDBIN:$PATH" FAKE_HID_IDLE_NS="$AWAY_NS" TMPDIR="$TMP" CLAUDE_PANEL_TRACE_LOG="$CLAUDE_PANEL_TRACE_LOG" \
        bash -c "echo '$1' | '$HOOK'; exit \$?" >/dev/null 2>&1
}
run_hook_no_sid "$INPUT" && RC=0 || RC=$?
if [ "$RC" != "2" ] || [ ! -f "$TMP/claude-panel-uuid-t38.json" ]; then
    echo "FAIL test38 session key: expected exit 2 and claude-panel-uuid-t38.json, got $RC"
    ls "$TMP"
    exit 1
fi
if [ "$(jq -r '.session_id' "$TMP/claude-panel-uuid-t38.json")" != "uuid-t38" ]; then
    echo "FAIL test38 session key: the state file does not carry the real session id"
    exit 1
fi
run_hook_no_sid "$INPUT" && RC=0 || RC=$?
if [ "$RC" != "0" ]; then
    echo "FAIL test38 session key: the re-issue from another parent should be approved (exit 0), got $RC"
    exit 1
fi

# Test 39: a session_id that is not a plain name never becomes part of a path;
# the hook falls back to $PPID. Catches a path separator reaching the state
# file name.
INPUT='{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Pick one","options":[{"label":"Option A (Recommended)","description":"a"}]}]},"session_id":"x/../../escape"}'
run_hook_no_sid "$INPUT" && RC=0 || RC=$?
if [ "$RC" != "2" ]; then
    echo "FAIL test39 unsafe session id: expected exit 2 with a \$PPID state file, got $RC"
    exit 1
fi
if grep -q 'session=x/' "$CLAUDE_PANEL_TRACE_LOG"; then
    echo "FAIL test39 unsafe session id: used as the session key"
    exit 1
fi

# Tests 41-46: a Linux desktop session is held only when the panel could
# settle the whole call without the user, that is when every question carries
# the marker and starts with [reversible]. check_call runs one call and pins
# the exit code and the end of its presence line.
OPTS='[{"label":"Option A (Recommended)","description":"a"},{"label":"Option B","description":"b"}]'
PLAIN='[{"label":"Option A","description":"a"},{"label":"Option B","description":"b"}]'
DESKTOP="PATH=$LINUX_PATH CLAUDE_CODE_ENTRYPOINT=claude-desktop FAKE_NOW=$FAKE_NOW FAKE_ADVISE_SLEEP=0"
check_call() {
    # $1: session, $2: env, $3: questions JSON, $4: expected exit, $5: expected log tail
    local rc
    run_hook "{\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":$3},\"session_id\":\"uuid-$1\"}" "$2" "$1" >/dev/null 2>&1 && rc=0 || rc=$?
    if [ "$rc" != "$4" ]; then
        echo "FAIL $1: expected exit $4, got $rc"
        exit 1
    fi
    if ! grep -q "event=presence session=$1 .* marked=1 $5\$" "$CLAUDE_PANEL_TRACE_LOG"; then
        echo "FAIL $1: expected a presence line ending in '$5'"
        grep "session=$1 " "$CLAUDE_PANEL_TRACE_LOG"
        exit 1
    fi
}

# Test 41: one tagged question is gated, so the panel may settle it. The tag is
# read as stakes.py reads it: leading spaces and case do not matter.
check_call t41a "$DESKTOP" "[{\"question\":\"[reversible] Pick one\",\"options\":$OPTS}]" 2 "decision=unknown reason=desktop_reversible"
if [ ! -f "$TMP/claude-panel-t41a.json" ]; then
    echo "FAIL t41a: a gated question needs its state file"
    exit 1
fi
check_call t41b "$DESKTOP" "[{\"question\":\"  [Reversible] Pick one\",\"options\":$OPTS}]" 2 "decision=unknown reason=desktop_reversible"
# The tag counts only at the start, as in stakes.py.
check_call t41c "$DESKTOP" "[{\"question\":\"Is this [reversible]?\",\"options\":$OPTS}]" 0 "decision=present reason=desktop"

# Test 42: a mixed call goes straight through: the untagged question reaches
# the user anyway. Both orders, so checking only the first or last one fails.
check_call t42a "$DESKTOP" "[{\"question\":\"[reversible] One\",\"options\":$OPTS},{\"question\":\"Two\",\"options\":$OPTS}]" 0 "decision=present reason=desktop"
check_call t42b "$DESKTOP" "[{\"question\":\"Two\",\"options\":$OPTS},{\"question\":\"[reversible] One\",\"options\":$OPTS}]" 0 "decision=present reason=desktop"
check_call t42c "$DESKTOP" "[{\"question\":\"[reversible] One\",\"options\":$OPTS},{\"question\":\"[reversible] Two\",\"options\":$OPTS}]" 2 "decision=unknown reason=desktop_reversible"

# Test 43: a question without the marker is never paneled, so it reaches the
# user even when it is tagged. Catches checking the tag but not the marker.
check_call t43 "$DESKTOP" "[{\"question\":\"[reversible] One\",\"options\":$OPTS},{\"question\":\"[reversible] Two\",\"options\":$PLAIN}]" 0 "decision=present reason=desktop"

# Test 44: CLAUDE_PANEL=advise asks the user after every verdict, so the panel
# can settle nothing and holding a tagged question would only delay it.
check_call t44 "$DESKTOP CLAUDE_PANEL=advise" "[{\"question\":\"[reversible] One\",\"options\":$OPTS}]" 0 "decision=advise reason=desktop"

# Test 45: the tag changes nothing on the Mac: at the keyboard the question
# goes through, away the panel gates, and neither line carries a reason.
check_call t45a "FAKE_HID_IDLE_NS=30000000000 FAKE_ADVISE_SLEEP=0 CLAUDE_CODE_ENTRYPOINT=claude-desktop" "[{\"question\":\"[reversible] One\",\"options\":$OPTS}]" 0 "decision=present"
check_call t45b "CLAUDE_CODE_ENTRYPOINT=claude-desktop" "[{\"question\":\"[reversible] One\",\"options\":$OPTS}]" 2 "decision=away"
check_call t45c "CLAUDE_CODE_ENTRYPOINT=claude-desktop" "[{\"question\":\"One\",\"options\":$OPTS}]" 2 "decision=away"

# Test 46: outside the desktop app, and with the always-panel switch, an
# untagged question is still gated and the line carries no reason.
check_call t46a "PATH=$LINUX_PATH FAKE_NOW=$FAKE_NOW" "[{\"question\":\"One\",\"options\":$OPTS}]" 2 "decision=unknown"
check_call t46b "$DESKTOP CLAUDE_PANEL_AWAY_AFTER=0" "[{\"question\":\"One\",\"options\":$OPTS}]" 2 "decision=unknown"

echo "PASS"
