#!/bin/bash
# validate-recommendation.sh - PreToolUse hook for AskUserQuestion.
# Detects "(Recommended)" marker in option labels; if present and not already
# panel-flagged, writes tool_input to a session state file and blocks with
# stderr feedback instructing Claude to invoke the validate-recommendation skill.
# While the user is at the Mac (input idle under CLAUDE_PANEL_AWAY_AFTER
# seconds, default 600) a marked question goes straight to them instead, and
# the panel runs detached in the background as advice. A desktop-app session on
# Linux, where presence cannot be measured, blocks only a call whose questions
# are all marked and tagged [reversible].
#
# Exit 0 = approve (let tool proceed). Exit 2 = block (stderr is feedback).
# Fails open: any error in this script results in exit 0 + stderr log.

set -o pipefail

# Tighten umask so any file we create in $TMPDIR is mode 0600 (user-only).
# Defense in depth: macOS $TMPDIR is 0700 per-user, but Linux /tmp is 1777
# and shared across users. The state file may contain the user's question
# text and recommendation reasoning, which should not be world-readable.
umask 077

INPUT=$(cat)

# Bypass switch
if [ "${CLAUDE_PANEL:-on}" = "off" ]; then
    exit 0
fi

# Parse tool name; bail unless AskUserQuestion
TOOL=$(echo "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null)
if [ "$TOOL" != "AskUserQuestion" ]; then
    exit 0
fi

# Find first option label containing "(Recommended)".
#
# The Panel-flagged loop guard relies on the substring break: the skill's
# fallback swap converts "(Recommended)" -> "(Recommended; Panel-flagged)",
# which inserts "; Panel-flagged" between the word and the closing paren.
# That breaks the "(Recommended)" substring that jq's contains() looks for,
# so panel-flagged labels are automatically excluded — no separate grep
# needed. Hook test 3 ('loop guard') exercises this directly: any change
# to the marker swap format that preserves the "(Recommended)" substring
# would fail that test and need a new exclusion mechanism.
RECOMMENDED_LABEL=$(echo "$INPUT" \
    | jq -r '.tool_input.questions[]?.options[]?.label
             | select(contains("(Recommended)"))' 2>/dev/null \
    | head -n 1)

# Session key for the state, advice and trace entries. Claude Code gives a hook
# the session id only in its input JSON; $CLAUDE_SESSION_ID is an override
# (tests, or a wrapper that runs this hook outside Claude Code). $PPID is the
# last resort: hook calls of one session can run under different parent
# processes (18 of them seen in one session on a Linux host), and then
# panel-advice-surface.sh and the re-entry guard look for files under a name
# nobody wrote. Never a shared literal such as "unknown", which would let one
# session delete another's state file. The id becomes part of a path, so
# anything but a plain name is refused. In a Bash call the skill reads the
# same id from $CLAUDE_CODE_SESSION_ID.
SID="${CLAUDE_SESSION_ID:-}"
if [ -z "$SID" ]; then
    SID=$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null)
    [[ "$SID" =~ ^[A-Za-z0-9_-]+$ ]] || SID=$PPID
fi
TMP="${TMPDIR:-/tmp}"
STATE_FILE="$TMP/claude-panel-${SID}.json"
TIMEOUT="${CLAUDE_PANEL_TIMEOUT:-90}"
CREATED=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Trace log (default-on telemetry). Override path via $CLAUDE_PANEL_TRACE_LOG.
TRACE_LOG="${CLAUDE_PANEL_TRACE_LOG:-$HOME/.claude/debug/panel-trace.log}"
mkdir -p "$(dirname "$TRACE_LOG")" 2>/dev/null

# Presence: the panel stands in for the user while they are away, so while
# they are using the Mac a marked question goes straight to them. The signal
# is the Mac's input idle time, IOHIDSystem's HIDIdleTime in nanoseconds: any
# keyboard or mouse input, in any app or session, resets it. Idle under
# CLAUDE_PANEL_AWAY_AFTER seconds (default 600) is present. Without ioreg
# (Linux) the idle time comes from tmux or the ssh tty, below. A session with
# neither that the Claude desktop app started is held only when the panel
# could settle the whole call without the user (see DESKTOP below). When the
# idle time cannot be read (missing, garbled or out-of-range output) the
# decision is "unknown" and the panel runs, as it did before this check
# existed; an unreadable value must never become 0 s, which would read as
# present and skip the panel silently.
# Every AskUserQuestion logs one presence line, marked or not, so the
# threshold can be tuned against answer times in the transcripts.
AWAY_AFTER="${CLAUDE_PANEL_AWAY_AFTER:-600}"
if ! [[ "$AWAY_AFTER" =~ ^[0-9]+$ ]]; then
    AWAY_AFTER=600
fi
HID_IDLE=""
DESKTOP=0
if command -v ioreg >/dev/null 2>&1; then
    HID_NS=$(ioreg -c IOHIDSystem 2>/dev/null | awk '/"HIDIdleTime"/ {print $NF; exit}')
    # At most 18 digits (about 31 years): bash arithmetic wraps above 2^63,
    # and UINT64_MAX would divide to 0 s.
    if [[ "$HID_NS" =~ ^[0-9]{1,18}$ ]]; then
        HID_IDLE=$((HID_NS / 1000000000))
    fi
else
    # Linux (no ioreg): the last input time, in epoch seconds, of
    # the terminal this session runs in. Inside tmux it is the most recent
    # client_activity among the attached clients of this session; once
    # tmux answers, its result stands, since an inherited $SSH_TTY may name
    # a tty that is no longer the user's. Outside tmux it is the access
    # time of $SSH_TTY, which input updates (what `w` reports as idle).
    # Every line must parse, and a time in the future is out of range:
    # either leaves HID_IDLE empty, which is unknown.
    ACTIVE_AT=""
    SESSION_RE='^[$][0-9]+$'
    if [ -n "${TMUX:-}" ] \
        && TMUX_SESSION=$(tmux display-message -p '#{session_id}' 2>/dev/null) \
        && [[ "$TMUX_SESSION" =~ $SESSION_RE ]]; then
        CLIENTS=$(tmux list-clients -t "$TMUX_SESSION" -F '#{client_activity}' 2>/dev/null)
        while IFS= read -r CLIENT_AT; do
            if ! [[ "$CLIENT_AT" =~ ^[0-9]{1,18}$ ]]; then
                ACTIVE_AT=""
                break
            fi
            if [ -z "$ACTIVE_AT" ] || [ "$CLIENT_AT" -gt "$ACTIVE_AT" ]; then
                ACTIVE_AT=$CLIENT_AT
            fi
        done <<< "$CLIENTS"
    elif [ -n "${SSH_TTY:-}" ]; then
        # GNU stat reads atime with -c %X; BSD stat with -f %a. The BSD
        # form does not work on GNU: there -f is --file-system and %a is
        # taken as a file name, so it exits 1 and prints a filesystem report
        # that never parses, leaving every tty read as unknown.
        if stat --version >/dev/null 2>&1; then
            ACTIVE_AT=$(stat -c %X -- "$SSH_TTY" 2>/dev/null)
        else
            ACTIVE_AT=$(stat -f %a -- "$SSH_TTY" 2>/dev/null)
        fi
    elif [ "${CLAUDE_CODE_ENTRYPOINT:-}" = "claude-desktop" ] && [ "$AWAY_AFTER" -gt 0 ]; then
        # The desktop app runs this session over its own connection, so
        # nothing here can tell whether the user is there. The decision below
        # goes by the question instead. A threshold of 0 still means "always
        # run the panel".
        DESKTOP=1
    fi
    NOW_S=$(date +%s)
    if [[ "$ACTIVE_AT" =~ ^[0-9]{1,18}$ ]] && [[ "$NOW_S" =~ ^[0-9]{1,18}$ ]] \
        && [ "$NOW_S" -ge "$ACTIVE_AT" ]; then
        HID_IDLE=$((NOW_S - ACTIVE_AT))
    fi
fi

REASON=""
if [ -z "$RECOMMENDED_LABEL" ]; then
    MARKED=0
    DECISION="-"
elif [ "$DESKTOP" = 1 ]; then
    # Hold the call only when the panel could settle all of it: every question
    # is marked and starts with [reversible], the tag stakes.py looks for. Any
    # other question reaches the user whatever the panel says, so holding it
    # is pure delay. That goes for every question in advise mode. stakes.py
    # still decides inside the panel: a tagged question that names a push or a
    # delete is asked.
    MARKED=1
    DECISION=present
    REASON=desktop
    if [ "${CLAUDE_PANEL:-on}" = "advise" ]; then
        DECISION=advise
    elif echo "$INPUT" | jq -e '.tool_input.questions | all(
            ((.question // "") | test("^\\s*\\[reversible\\]"; "i"))
            and any(.options[]?; (.label // "") | contains("(Recommended)")))' \
            >/dev/null 2>&1; then
        DECISION=unknown
        REASON=desktop_reversible
    fi
elif [ -z "$HID_IDLE" ]; then
    MARKED=1
    DECISION=unknown
elif [ "$HID_IDLE" -lt "$AWAY_AFTER" ]; then
    MARKED=1
    DECISION=present
    # Advise mode is logged apart so the census can tell the modes apart;
    # it behaves like present (background advice, no block).
    if [ "${CLAUDE_PANEL:-on}" = "advise" ]; then
        DECISION=advise
    fi
else
    MARKED=1
    DECISION=away
fi

UUID=$(echo "$INPUT" | jq -r '.session_id // "-"' 2>/dev/null)
echo "[$CREATED] event=presence session=$SID uuid=${UUID:--} hid_idle=${HID_IDLE:-na} marked=$MARKED decision=$DECISION${REASON:+ reason=$REASON}" \
    >> "$TRACE_LOG" 2>/dev/null || true

if [ -z "$RECOMMENDED_LABEL" ]; then
    exit 0
fi

# Present (and advise mode): the question goes straight to the user and the
# panel runs in the background as advice. `panel advise` is started fully
# detached, stdio closed, so the hook returns at once; it writes
# $ADVICE_DIR/$SID.json, which panel-advice-surface.sh (PostToolUse) hands to
# the session after the answer. This session's leftover state file goes too, or the re-entry guard
# below would read the next away question, inside its 600 s window, as a
# same-flight re-issue. CLAUDE_PANEL_ADVISE_CMD replaces the advisor (tests).
if [ "$DECISION" = "present" ] || [ "$DECISION" = "advise" ]; then
    rm -f "$STATE_FILE"
    ADVICE_DIR="${CLAUDE_PANEL_ADVICE_DIR:-$HOME/.claude/panel/advice}"
    SKILL_DIR="$HOME/.claude/skills/validate-recommendation"
    ADVISE_LOG="$(dirname "$TRACE_LOG")/panel-advise.log"
    (
        umask 077
        mkdir -p "$ADVICE_DIR" || exit 0
        INPUT_FILE="$ADVICE_DIR/$SID.input.json"
        echo "$INPUT" > "$INPUT_FILE" || exit 0
        rm -f "$ADVICE_DIR/$SID.json"
        : > "$ADVICE_DIR/$SID.pending"
        if [ -n "${CLAUDE_PANEL_ADVISE_CMD:-}" ]; then
            set -- "$CLAUDE_PANEL_ADVISE_CMD"
        else
            set -- env PYTHONPATH="$HOME/.claude" "${CLAUDE_PANEL_PYTHON:-python3.12}" -m panel advise
        fi
        cd "$SKILL_DIR" 2>/dev/null || cd /
        # Ignore SIGHUP the way nohup does, without nohup: macOS nohup exits
        # 127 ("can't detach from console") where there is no console
        # session, as inside the Bash sandbox, and the advisor never starts.
        # Output is already redirected, so this is all nohup adds.
        ( trap '' HUP
          exec "$@" --config "$HOME/.claude/panel/config.yml" \
            --hook-input "$INPUT_FILE" \
            --workdir "$HOME/.claude/panel/work/advice-$SID" \
            --output "$ADVICE_DIR/$SID.json"
        ) </dev/null >>"$ADVISE_LOG" 2>&1 &
    ) </dev/null >/dev/null 2>&1
    echo "[$CREATED] event=advise_started session=$SID" >> "$TRACE_LOG" 2>/dev/null || true
    exit 0
fi

# Re-entry guard: if a state file already exists for this session, decide
# based on its AGE whether this is a same-flight re-issue or a genuinely
# stale leftover.
#
# Same-flight (age < STALE_THRESHOLD): a previous panel dispatch did not
# complete cleanly (the skill cleans up the state file on every terminal
# path). The most likely cause is that the skill failed mid-flight and
# fell back to re-issuing the original AskUserQuestion. To prevent an
# infinite loop where every re-issue triggers another panel attempt that
# fails the same way, we treat this second call as a bypass: remove the
# state file and approve.
#
# Stale (age >= STALE_THRESHOLD): this is NOT a same-flight re-issue — an
# indefinite bypass here would silently wave through the NEXT, unrelated
# paneled question that happens to land while a leftover file is on disk
# (observed: 53/196 paneled questions bypassed this way, root-caused to
# the skill's cleanup using bare globs that zsh aborts on when unmatched,
# leaving $STATE_FILE behind). Discard the stale file, log it distinctly,
# and fall through to treat this call as fresh (write new state, block).
#
# Age comes from the file's mtime, not the created_at field inside it —
# parsing untrusted JSON for this decision reintroduces the failure modes
# this guard exists to avoid. macOS/BSD stat uses -f %m; GNU/Linux stat
# uses -c %Y. The result is validated as a bare non-negative integer
# before use: an unreadable/garbled mtime (e.g. a TOCTOU race where the
# file vanished between the -f check and the stat call, or bash's empty-
# string-as-zero arithmetic coercion turning "unreadable" into "ancient")
# must fail OPEN (bypass) — never fail into stale-replace, which would
# turn a parse failure into an unwanted block.
if [ -f "$STATE_FILE" ]; then
    STALE_THRESHOLD=600
    MTIME=$(stat -f %m "$STATE_FILE" 2>/dev/null)
    if ! [[ "$MTIME" =~ ^[0-9]+$ ]]; then
        MTIME=$(stat -c %Y "$STATE_FILE" 2>/dev/null)
    fi

    if ! [[ "$MTIME" =~ ^[0-9]+$ ]]; then
        rm -f "$STATE_FILE"
        echo "[$CREATED] event=reentry_bypass reason=unreadable session=$SID" >> "$TRACE_LOG" 2>/dev/null || true
        exit 0
    fi

    NOW=$(date +%s)
    AGE=$((NOW - MTIME))

    if [ "$AGE" -lt "$STALE_THRESHOLD" ]; then
        rm -f "$STATE_FILE"
        echo "[$CREATED] event=reentry_bypass session=$SID age=${AGE}s" >> "$TRACE_LOG" 2>/dev/null || true
        exit 0
    fi

    rm -f "$STATE_FILE"
    echo "[$CREATED] event=stale_state_replaced session=$SID age=${AGE}s" >> "$TRACE_LOG" 2>/dev/null || true
    # Fall through: write a fresh state file and block, below.
fi

# Write state file

echo "$INPUT" | jq \
    --arg sid "$SID" \
    --arg label "$RECOMMENDED_LABEL" \
    --arg timeout "$TIMEOUT" \
    --arg created "$CREATED" \
    '{
        session_id: $sid,
        tool_input: .tool_input,
        recommended_label: $label,
        timeout_seconds: ($timeout | tonumber),
        created_at: $created
    }' > "$STATE_FILE" 2>/dev/null || {
        echo "panel: failed to write state file at $STATE_FILE" >&2
        exit 0  # fail-open
    }

# Default-on telemetry: log every trigger so a silently-broken panel is
# detectable via `tail ~/.claude/debug/panel-trace.log` or `grep -c event=`.
# CLAUDE_PANEL_DEBUG adds extra verbose lines on top of this.
echo "[$CREATED] event=trigger session=$SID label=\"$RECOMMENDED_LABEL\"" \
    >> "$TRACE_LOG" 2>/dev/null || true

if [ -n "${CLAUDE_PANEL_DEBUG:-}" ]; then
    echo "[$CREATED] event=debug session=$SID state_file=$STATE_FILE" \
        >> "$TRACE_LOG" 2>/dev/null || true
fi

# Block with feedback
cat >&2 <<EOF
Recommendation panel required: this AskUserQuestion has a (Recommended) option.
Invoke the validate-recommendation skill before asking the user. State file:
  $STATE_FILE

The skill will:
  1. Dispatch enabled panelists in parallel (panel dispatch for nat-* backends; Agent tool for claude-subagent backends)
  2. Aggregate verdicts via panel aggregate (JSON directive to stdout)
  3. Act on the directive's action: proceed, proceed_noted, ask_with_review or ask

Skill location: .claude/skills/validate-recommendation/SKILL.md
EOF
exit 2
