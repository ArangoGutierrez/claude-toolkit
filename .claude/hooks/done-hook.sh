#!/bin/bash
# done-hook.sh — Surface evidence against the captured session goal.
# Hook: Stop  (peer of budget-governor.sh)
# Exit 0 always; never blocks.
# Spec: docs/superpowers/specs/2026-05-18-done-hook-design.md §Component 3
set -o pipefail

# --- Helpers ---

# Extract the LAST stanza (## ...) body from the goal file.
extract_last_stanza() {
  local file="$1"
  awk '/^## /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$file"
}

# Extract the Goal: line (one-line summary).
extract_goal_name() {
  local stanza="$1"
  local raw
  raw=$(echo "$stanza" | grep -m1 '^Goal: ' | sed 's/^Goal: //; s/[[:space:]]*$//')
  [ -z "$raw" ] && raw="<unnamed>"
  if [ "${#raw}" -gt 60 ]; then
    raw="${raw:0:60}…"
  fi
  echo "$raw"
}

# Extract acceptance bullets (lines starting with "- " under "Acceptance:").
extract_bullets() {
  local stanza="$1"
  echo "$stanza" | awk '
    /^Acceptance:/ { in_acc=1; next }
    /^## / { in_acc=0 }
    in_acc && /^- / { sub(/^- /, ""); print }
  '
}

# Given a bullet, the cached bash-log tail, and the newline-joined set of raws
# already recorded by earlier bullets, return the best matching line (or empty).
#
# Selection = SCORE + PREFER-UNUSED over ONE multi-anchor grep pass (subprocess
# budget, spec §15). A single generic line matching a shared anchor used to
# satisfy every bullet under `tail -1`; now each bullet is scored by how many of
# ITS anchors a line carries and prefers a line no earlier bullet has claimed.
match_bullet_evidence() {
  local bullet="$1" tail_file="$2" used="$3"
  [ ! -f "$tail_file" ] && return 1
  # Anchors: paths, test-script names, command-like tokens.
  local anchors=()
  local anchor
  while read -r anchor; do
    [ -z "$anchor" ] && continue
    # Skip noise words shorter than 3 chars (defensive backstop; the bare-generic regex alternative floors at 5)
    [ "${#anchor}" -lt 3 ] && continue
    anchors+=("$anchor")
  done < <(echo "$bullet" | grep -oE '(\.?\.?/[a-zA-Z0-9_/.-]+|[a-z][a-z0-9_-]{2,}_test\.sh|[a-z][a-z0-9_-]{2,}\.sh|docs/[a-zA-Z0-9_/.-]+|[a-z][a-z0-9_-]{4,})' | sort -u)
  [ "${#anchors[@]}" -eq 0 ] && return 1
  local grep_args=() a
  for a in "${anchors[@]}"; do grep_args+=(-e "$a"); done
  local anchors_joined
  anchors_joined=$(printf '%s\n' "${anchors[@]}")

  # Candidates: the single multi-anchor grep once (perf budget, spec §15). The
  # tail file is ALREADY body-stripped upstream (EP-F: each line truncated at its
  # first `<<`, keeping the marker but dropping the heredoc body), so both
  # anchor-matching here AND the recorded `raw` see only that stripped view and an
  # anchor present ONLY in a heredoc body can never satisfy a match. Accepted
  # edges (documented, not over-engineered): a `<<` inside a quoted argument
  # truncates there too (rare; conservative — only ever UNDER-counts, never
  # fabricates); echo/printf append PAYLOADS (no `<<` marker) stay demoted by the
  # denylist but can still surface via tier-2 as a sole match — a pre-existing,
  # non-fold-induced residual, see EP-F report (e).
  local matches
  matches=$(grep -F "${grep_args[@]}" "$tail_file" 2>/dev/null)
  [ -z "$matches" ] && return 1

  # Two tiers. Prefer a genuine command EXECUTION over a data-carrier line
  # (heredoc/ledger appends whose command text can quote a bullet's anchor and
  # shadow the real execution — the observed false-DISAGREE bug). Split the
  # multi-anchor output with one `grep -Ev` denylist pass:
  #   Tier 1: candidates passing the denylist (genuine executions).
  #   Tier 2: if no tier-1 candidate, fall back to all candidates, so evidence
  #           never regresses below the prior single-grep behavior.
  # Tier-1 is preferred WHOLE-CLOTH: scoring below only ever sees `pool`, so a
  # tier-2 line can never outrank a tier-1 line no matter its score.
  # Denylist targets the write-append command forms seen in the audit log: heredoc
  # (`<<`, a heredoc in every logged command shape observed), `cat >>`, `tee -a`,
  # goal-tooling (`goal.sh`, already dropped upstream but kept defensively), and
  # echo/printf appends (EM-F, task 99507d70): `(cmd: |; ?)(echo|printf) [^|]*>>`
  # matches echo/printf as a command start either at `cmd: ` or right after a
  # `;` boundary (real compound-command shape, e.g. `W=...; printf '...' >>
  # $W/.../progress.md; ...`), not just at the very start of the logged
  # command -- a denylist anchored ONLY on `cmd: ` misses that live shape.
  # Validated against the live log (~/.claude/audit/bash-commands-2026-07-09.log,
  # sessions 265be882/75b1e5a9): matches all cited append lines, does not match
  # a non-append `printf ... > file` (single `>`) line from the same log.
  local tier1 pool
  tier1=$(printf '%s\n' "$matches" | grep -Ev '<<|cat >>|tee -a|goal\.sh|(cmd: |; ?)(echo|printf) [^|]*>>')
  pool="$tier1"
  [ -z "$pool" ] && pool="$matches"

  # Score + prefer-unused, in ONE awk pass. ANCHORS/USED are newline-joined lists
  # passed in the environment; `pool` arrives on stdin in file order (higher NR ==
  # later line == "more recent"). Score = count of DISTINCT anchors present via
  # fixed-string index() (never regex — anchors carry dots/slashes). Selection:
  # highest score -> prefer a line NOT already used -> most recent. Sharing stays
  # legal: a used best line is taken anyway when it strictly out-scores every
  # unused candidate, or when nothing unused remains.
  local line
  line=$(ANCHORS="$anchors_joined" USED="$used" awk '
    BEGIN {
      na = split(ENVIRON["ANCHORS"], A, "\n")
      nu = split(ENVIRON["USED"], U, "\n")
      for (i = 1; i <= nu; i++) if (U[i] != "") used[U[i]] = 1
    }
    {
      pos++
      s = 0
      for (i = 1; i <= na; i++) if (A[i] != "" && index($0, A[i]) > 0) s++
      if (s > 0) {
        if (s > bScore || (s == bScore && pos >= bPos)) { bScore = s; bPos = pos; bLine = $0 }
        if (!($0 in used) && (s > uScore || (s == uScore && pos >= uPos))) { uScore = s; uPos = pos; uLine = $0 }
      }
    }
    END {
      if (bScore == 0) exit 0
      if (!(bLine in used))       print bLine   # best is unused -> take it
      else if (uScore == 0)       print bLine   # nothing unused -> share
      else if (bScore > uScore)   print bLine   # used best strictly out-scores every unused -> take it
      else                        print uLine   # prefer the best unused candidate
    }
  ' <<< "$pool")
  [ -z "$line" ] && return 1
  printf '%s' "$line"
  return 0
}

# JSON-escape a string. Delegates to "$PY" for full RFC 7159 compliance
# (all control chars 0x00-0x1F, UTF-8 surrogates). A pure-bash version was
# tried for perf but only covered a subset of escapes — see Task 10 review.
# Single python resolution — bare python3 is CLT 3.9, never use it.
PY="${CLAUDE_TOOL_PYTHON:-${CLAUDE_PANEL_PYTHON:-python3.12}}"
# shellcheck disable=SC2016
json_escape() {
  "$PY" -c 'import json,sys; print(json.dumps(sys.stdin.read().rstrip("\n"))[1:-1])' <<< "$1"
}

INPUT=$(cat)
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
[ -z "$TRANSCRIPT" ] && exit 0

UUID=$(basename "$TRANSCRIPT" .jsonl)
GOAL_FILE="${HOME}/.claude/audit/session-goals/${UUID}.md"
OUTCOMES_LOG="${HOME}/.claude/audit/session-outcomes-$(date -u +%Y-%m-%d).log"
mkdir -p "$(dirname "$OUTCOMES_LOG")"

# NO_GOAL path: emit ONCE per session, then silent.
if [ ! -f "$GOAL_FILE" ]; then
  if [ -f "$OUTCOMES_LOG" ] && grep -q "\"session\":\"${UUID}\".*\"verdict\":\"NO_GOAL\"" "$OUTCOMES_LOG"; then
    exit 0  # already emitted; debounce
  fi
  TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '{"schema":1,"session":"%s","seq":1,"ts":"%s","goal_file":null,"heuristic":{"verdict":"NO_GOAL","matched":0,"total":0},"evidence":[],"state_hash":"","user":null}\n' \
    "$UUID" "$TS" >> "$OUTCOMES_LOG"
  exit 0
fi

# --- Main GOAL_PRESENT path ---
# (replaces the previous `exit 0` stub)

STANZA=$(extract_last_stanza "$GOAL_FILE")
GOAL_NAME=$(extract_goal_name "$STANZA")
BULLETS=$(extract_bullets "$STANZA")
TOTAL=$(echo "$BULLETS" | sed '/^$/d' | wc -l | tr -d ' ')

BASH_LOG="${HOME}/.claude/audit/bash-commands-$(date -u +%Y-%m-%d).log"
MATCHED=0
EVIDENCE_RECORDS="["
FIRST_REC=1

# Pre-compute the tail chunk once to a tempfile. Both the matching loop and the
# stderr loop reuse it via match_bullet_evidence (which runs one multi-pattern
# grep per bullet, not one per anchor).
#
# Evidence is scoped to THIS session only (no fallback to unscoped/other-session
# lines — bash-audit-log.sh tags every line `session:<uuid>`), and goal-tooling
# noise (goal.sh invocations, session-goals/ paths) is dropped so a bullet can
# never "match" the echo of its own goal text in a kickoff/goal command.
#
# Session-scope FIRST, then cap by LINES (not a byte-tail): on a busy multi-
# session day another session's traffic must never evict THIS session's early
# verification lines before the matcher sees them (the byte-tail-before-scope
# bug). A single session rarely emits more than a couple thousand bash commands,
# so a 2000-line cap holds essentially all of a session's own evidence.
#
# Read the log END-first (reverse_stream below: GNU `tac` when available, BSD
# `tail -r` otherwise), so the session filter + `head -n CAP` stop after the
# newest CAP session lines rather than scanning the whole file:
# the brief's forward `grep … | tail -n CAP` scans every byte and, on the ~3.5MB
# single-session perf fixture, worsened the perf-gate median by ~100ms (repro in
# the report); this variant keeps it flat while preserving session-first
# semantics. Reading backward from EOF means `head` closing the pipe after
# CAP matches bounds the read to the tail of the file (the eviction case — a lone
# early own-session line with no later ones — still forces a full backward scan
# and survives). The trailing reverse_stream restores chronological order (newest
# last), so the matcher's "most recent" tiebreak is unchanged.
#
# The EP-F body-strip (`sed 's/<<.*/<</'`) is hoisted here and applied ONCE:
# truncate each line at the FIRST `<<`, keeping the `<<` marker but dropping the
# heredoc BODY (bash-audit-log.sh folds a heredoc's real newlines to literal `\n`
# so its body lands inline on the marker-bearing line). Without it an anchor
# present ONLY in a heredoc body would satisfy a match and be recorded as
# evidence — a false-POSITIVE. Stripping (not skipping the whole `<<` line) keeps
# a MIXED line's command part evidence-visible; the retained `<<` marker keeps
# such lines demoted by the tier-1 denylist so a heredoc-carried write never
# shadows a genuine execution. Behavior is identical to the former per-bullet
# strip; N sed passes collapse to one. The goal-tooling exclusion is preserved.
# reverse_stream — portable line reversal. BSD/macOS ships `tail -r` and no
# `tac`; GNU coreutils ships `tac` and its `tail` REJECTS `-r`, which would
# silently empty this scoping pipeline → every bullet NO_EVIDENCE on Linux
# (done-hook.sh ships in the public cross-platform toolkit — W6-T2 critic
# portability finding). Prefer tac when present, else tail -r.
if command -v tac >/dev/null 2>&1; then
  reverse_stream() { tac "$@"; }
else
  reverse_stream() { tail -r "$@"; }
fi
BASH_TAIL_LINES=2000
# Anchored at $TMPDIR: macOS mktemp with no template resolves via
# _CS_DARWIN_USER_TEMP_DIR, which an agent sandbox denies. When that failed
# the variable was empty, the tail wrote nowhere, and every acceptance bullet
# came back "no matching evidence" — a NO_EVIDENCE verdict caused by the hook,
# not by the session. (config audit 2026-08-06)
BASH_TAIL_FILE=$(mktemp "${TMPDIR:-/tmp}/done-bashtail.XXXXXX")
trap 'rm -f "$BASH_TAIL_FILE"' EXIT
reverse_stream "$BASH_LOG" 2>/dev/null \
  | grep -F "session:${UUID} " \
  | grep -Ev 'goal\.sh|session-goals/' \
  | head -n "$BASH_TAIL_LINES" \
  | reverse_stream \
  | sed 's/<<.*/<</' > "$BASH_TAIL_FILE"

# Cache bullet→evidence in parallel arrays so the stderr loop below can reuse
# results without a second pass through match_bullet_evidence (halves grep spawns).
# USED_LINES accumulates the raws already recorded by earlier bullets so the
# matcher can prefer an unused line — one generic line no longer satisfies every
# bullet (the cross-match bug); sharing is still allowed when nothing unused
# remains.
BULLET_LIST=()
EVIDENCE_LIST=()
USED_LINES=()
while IFS= read -r bullet; do
  [ -z "$bullet" ] && continue
  used_joined=""
  [ "${#USED_LINES[@]}" -gt 0 ] && used_joined=$(printf '%s\n' "${USED_LINES[@]}")
  evidence=$(match_bullet_evidence "$bullet" "$BASH_TAIL_FILE" "$used_joined")
  BULLET_LIST+=("$bullet")
  EVIDENCE_LIST+=("$evidence")
  if [ -n "$evidence" ]; then
    MATCHED=$((MATCHED + 1))
    USED_LINES+=("$evidence")
    bullet_esc=$(json_escape "$bullet")
    evidence_esc=$(json_escape "$evidence")
    if [ "$FIRST_REC" -eq 1 ]; then
      FIRST_REC=0
    else
      EVIDENCE_RECORDS+=","
    fi
    EVIDENCE_RECORDS+="{\"bullet\":\"${bullet_esc}\",\"raw\":\"${evidence_esc}\"}"
  fi
done <<< "$BULLETS"
EVIDENCE_RECORDS+="]"

if [ "$TOTAL" -gt 0 ] && [ "$MATCHED" -gt 0 ] && [ "$MATCHED" -ge "$((TOTAL - 1))" ]; then
  HEURISTIC="LIKELY_MET"
elif [ "$MATCHED" -gt 0 ]; then
  HEURISTIC="PARTIAL"
else
  HEURISTIC="NO_EVIDENCE"
fi

# Compute next seq for this session
SEQ=1
if [ -f "$OUTCOMES_LOG" ]; then
  PREV_SEQ=$(grep "\"session\":\"$UUID\"" "$OUTCOMES_LOG" 2>/dev/null | \
             grep -oE '"seq":[0-9]+' | grep -oE '[0-9]+' | sort -n | tail -1)
  [ -n "$PREV_SEQ" ] && SEQ=$((PREV_SEQ + 1))
fi

# State-change-hash debounce: hash of (goal-mtime, sorted evidence raws).
# Linux form first: there `stat -f` prints a file system report with the free
# space in it, so the hash changed at every stop and the report repeated.
GOAL_MTIME=$(stat -c %Y "$GOAL_FILE" 2>/dev/null || stat -f %m "$GOAL_FILE" 2>/dev/null || echo 0)
STATE_HASH=$(printf '%s|%s' "$GOAL_MTIME" "$EVIDENCE_RECORDS" | shasum | cut -c1-12)

# Compare to last entry's state_hash for this session
LAST_HASH=""
if [ -f "$OUTCOMES_LOG" ]; then
  LAST_HASH=$(grep "\"session\":\"$UUID\"" "$OUTCOMES_LOG" | tail -1 | \
              grep -oE '"state_hash":"[^"]*"' | sed 's/"state_hash":"\(.*\)"/\1/')
fi
if [ -n "$LAST_HASH" ] && [ "$STATE_HASH" = "$LAST_HASH" ]; then
  exit 0  # no state change since last entry
fi

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
GOAL_REL_PATH="session-goals/${UUID}.md"
printf '{"schema":1,"session":"%s","seq":%d,"ts":"%s","goal_file":"%s","heuristic":{"verdict":"%s","matched":%d,"total":%d},"evidence":%s,"state_hash":"%s","user":null}\n' \
  "$UUID" "$SEQ" "$TS" "$GOAL_REL_PATH" "$HEURISTIC" "$MATCHED" "$TOTAL" "$EVIDENCE_RECORDS" "$STATE_HASH" \
  >> "$OUTCOMES_LOG"

# Stderr evidence block (informational; never claims completion).
# Reuses the BULLET_LIST/EVIDENCE_LIST cache populated above — no re-grep.
echo "" >&2
echo "[done-hook] Session ${UUID:0:8} vs goal '${GOAL_NAME}':" >&2
echo "  Acceptance bullets: ${MATCHED}/${TOTAL} matched" >&2
for i in "${!BULLET_LIST[@]}"; do
  bullet="${BULLET_LIST[$i]}"
  ev="${EVIDENCE_LIST[$i]}"
  if [ -n "$ev" ]; then
    short_ev="${ev:0:80}"
    echo "    [✓] ${bullet:0:50}: ${short_ev}" >&2
  else
    echo "    [ ] ${bullet:0:50}: no matching evidence" >&2
  fi
done
echo "  Heuristic: ${HEURISTIC} (${MATCHED}/${TOTAL}). Run /done to confirm or amend." >&2

exit 0
