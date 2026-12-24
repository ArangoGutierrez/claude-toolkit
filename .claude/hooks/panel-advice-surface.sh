#!/bin/bash
# panel-advice-surface.sh - PostToolUse hook for AskUserQuestion.
#
# While the user is present, validate-recommendation.sh lets a marked
# question through at once and starts `panel advise` detached.
# After the user answers, this hook hands that advice to the session as
# additionalContext, so it can mention a dissent in one line. It never
# blocks: it waits at most CLAUDE_PANEL_ADVICE_WAIT seconds (default 15),
# and only when a pending marker shows a panel is actually running. Advice
# that arrives later is not shown; the decision is still in decisions.jsonl.
#
# Always exits 0. Files: $CLAUDE_PANEL_ADVICE_DIR (default
# ~/.claude/panel/advice)/<session>.{pending,json,input.json}.

# No -e or -u: the hook must reach its exit 0 on every path.
set -o pipefail

INPUT=$(cat)
[ "$(echo "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null)" = "AskUserQuestion" ] || exit 0

# The same session key as validate-recommendation.sh, or the advice is missed.
SID="${CLAUDE_SESSION_ID:-}"
if [ -z "$SID" ]; then
    SID=$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null)
    [[ "$SID" =~ ^[A-Za-z0-9_-]+$ ]] || SID=$PPID
fi
DIR="${CLAUDE_PANEL_ADVICE_DIR:-$HOME/.claude/panel/advice}"
PENDING="$DIR/$SID.pending"
ADVICE="$DIR/$SID.json"
[ -e "$PENDING" ] || exit 0

WAIT="${CLAUDE_PANEL_ADVICE_WAIT:-15}"
[[ "$WAIT" =~ ^[0-9]+$ ]] || WAIT=15
TRIES=$((WAIT * 4))
while [ ! -s "$ADVICE" ] && [ "$TRIES" -gt 0 ]; do
    sleep 0.25
    TRIES=$((TRIES - 1))
done
rm -f "$PENDING" "$DIR/$SID.input.json"
[ -s "$ADVICE" ] || exit 0

TEXT=$(jq -r '
    [.advice[]? | "\"\(.question)\": recommended \(.recommended_label); \(.verdict). \(.summary)"]
    | join(" ")' "$ADVICE" 2>/dev/null)
rm -f "$ADVICE"
[ -n "$TEXT" ] || exit 0

jq -n --arg ctx "Panel advice (ran in the background; the question was not held for it). $TEXT Mention this to the user in one line only if the panel dissents from the option they chose, or if it reports a dead seat." \
    '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
exit 0
