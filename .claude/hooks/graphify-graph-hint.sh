#!/usr/bin/env bash
# graphify-graph-hint.sh — global SessionStart hook (no matcher; fires on startup, resume,
# clear and compact).
#
# When the current project has a Graphify code graph (graphify-out/graph.json), print a
# reminder to orient via the graph before grepping or reading raw source, cheap lookups
# first. A folder without a graph whose direct subfolders have one (a checkout of several
# repos) gets their `--graph` paths instead. A silent no-op when neither exists.
#
# Why SessionStart and not PreToolUse: this was registered on the "Bash" and "Read|Glob|Grep"
# matchers, so it forked on nearly every tool call — about 23 ms each even after its
# once-per-session marker was set, since it still had to re-read that marker. A 300-call
# session paid roughly 7 seconds to deliver one message. SessionStart pays that cost once,
# and the hint lands BEFORE the first search rather than racing it.
#
# The once-per-session marker file is deliberately GONE, not kept as a guard. It existed only
# to suppress the per-call spam. SessionStart fires a handful of times per session, and each
# fire is a context boundary: a compact or a clear drops the earlier hint, so a marker keyed
# on the session id would swallow the repeat exactly when the hint is needed again.
#
# Reads the SessionStart JSON payload on stdin. Writes the hint to stdout, which Claude Code
# adds to the session context — the same contract inject-date.sh and session-goal-init.sh use.
# Exits 0 always; never blocks session start.
set -uo pipefail

payload="$(cat 2>/dev/null || true)"

# Resolve project dir: env first, then payload .cwd, then PWD.
proj="${CLAUDE_PROJECT_DIR:-}"
if [ -z "$proj" ] && [ -n "$payload" ]; then
  proj="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)"
fi
proj="${proj:-$PWD}"

# The lookups graphify's own help calls far cheaper than query come first.
# shellcheck disable=SC2016 # the backticks are literal text for the model
commands='Cheapest first: `graphify def NAME` (where it is defined), `graphify callers NAME` and `graphify callees NAME`, `graphify importers FILE`, `graphify tests NAME`, `graphify outline FILE`, and `graphify affected "X"` for what a change would hit. For open questions: `graphify query "<question>"` (scoped subgraph), `graphify explain "<concept>"`, or `graphify path "<A>" "<B>"`. Read GRAPH_REPORT.md only for broad architecture review. Then search/read raw files for specifics. Applies to subagents too.'

if [ -f "$proj/graphify-out/graph.json" ]; then
  printf 'graphify: a code knowledge graph exists (graphify-out/graph.json). Before grepping/reading raw source to understand this codebase, orient with it. %s\n' "$commands"
  exit 0
fi

# A folder that only holds repos (a meta checkout) has no graph of its own, while
# the repos one level down do. Name those, so a session opened here queries them
# instead of finding nothing. One level only: deeper scans cost startup time.
subs=""
for g in "$proj"/*/graphify-out/graph.json; do
  [ -f "$g" ] || continue
  rel="${g#"$proj"/}"
  subs="${subs:+$subs, }\`--graph $rel\`"
done
[ -n "$subs" ] || exit 0

# shellcheck disable=SC2016 # literal backticks again
printf 'graphify: this folder has no code graph of its own, but subfolders do. From here, pass one with %s (for example `graphify query "<question>" --graph %s`), or work inside that subfolder. Before grepping/reading raw source, orient with the graph. %s\n' "$subs" "${rel}" "$commands"

exit 0
