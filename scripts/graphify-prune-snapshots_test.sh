#!/usr/bin/env bash
# Tests for graphify-prune-snapshots.sh on throwaway graphify-out folders.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/graphify-prune-snapshots.sh"
fails=0
tmproot="$(mktemp -d "${TMPDIR:-/tmp}/gps-test.XXXXXX")" || { echo "FAIL: mktemp -d failed"; exit 1; }
trap 'rm -rf "$tmproot"' EXIT
pass() { echo "ok: $1"; }
fail() { echo "FAIL: $1"; fails=$((fails+1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$3', got '$2')"; fi; }

# make_out <name>: a graphify-out with five dated snapshots, the live graph,
# a cache folder, a folder whose name only looks like a date, and a symlink
# named like the oldest date that points outside the graph.
make_out() {
  local o="$tmproot/$1/graphify-out" d
  mkdir -p "$o/cache" "$o/2026-12-1x" "$tmproot/$1-outside"
  echo keep > "$tmproot/$1-outside/sentinel"
  for d in 2026-08-03 2026-09-27 2026-10-18 2026-11-30 2026-12-02; do
    mkdir -p "$o/$d"; echo '{}' > "$o/$d/graph.json"
  done
  ln -s "$tmproot/$1-outside" "$o/2026-01-01"
  echo '{}' > "$o/graph.json"
  printf '%s' "$o"
}
# left <out>: the entries still there, sorted, on one line.
# shellcheck disable=SC2012 # fixture names are plain ASCII
left() { ( cd "$1" && ls -1 | sort | tr '\n' ' ' ); }

# 1) Default keep is 3: the two oldest real snapshots go, nothing else does.
o="$(make_out a)"
out="$(bash "$SCRIPT" "$o" 2>&1)"; rc=$?
eq "default run exits 0" "$rc" "0"
eq "keeps the newest 3 and every non-snapshot entry" "$(left "$o")" \
  "2026-01-01 2026-10-18 2026-11-30 2026-12-02 2026-12-1x cache graph.json "
eq "reports what it removed" "$out" "pruned 2 snapshot(s) in $o"
# 2) A symlink named like a date is neither counted nor followed.
eq "symlink target untouched" "$(cat "$tmproot/a-outside/sentinel")" "keep"

# 3) GRAPHIFY_KEEP_SNAPSHOTS overrides the default.
o="$(make_out b)"
GRAPHIFY_KEEP_SNAPSHOTS=1 bash "$SCRIPT" "$o" >/dev/null 2>&1
eq "keep 1 leaves only the newest" "$(left "$o")" "2026-01-01 2026-12-02 2026-12-1x cache graph.json "

# 4) A keep value that is not a whole number deletes nothing and exits 2.
o="$(make_out c)"
out="$(GRAPHIFY_KEEP_SNAPSHOTS=abc bash "$SCRIPT" "$o" 2>&1)"; rc=$?
eq "bad keep exits 2" "$rc" "2"
eq "bad keep names the value" "$out" "graphify-prune-snapshots: GRAPHIFY_KEEP_SNAPSHOTS='abc' is not a whole number; nothing pruned"
eq "bad keep deletes nothing" "$(left "$o")" \
  "2026-01-01 2026-08-03 2026-09-27 2026-10-18 2026-11-30 2026-12-02 2026-12-1x cache graph.json "

# 5) Fewer snapshots than keep: silent, nothing deleted.
o="$(make_out d)"
out="$(GRAPHIFY_KEEP_SNAPSHOTS=9 bash "$SCRIPT" "$o" 2>&1)"; rc=$?
eq "under the limit exits 0" "$rc" "0"
eq "under the limit is silent" "$out" ""

# 6) A missing folder is not an error (a repo whose graph is gone).
out="$(bash "$SCRIPT" "$tmproot/nope/graphify-out" 2>&1)"; rc=$?
eq "missing folder exits 0" "$rc" "0"
eq "missing folder is silent" "$out" ""

# 7) A graphify-out that is itself a symlink (a worktree sharing the main
#    checkout's graph) is left to the main checkout's own run.
o="$(make_out e)"
mkdir -p "$tmproot/wt"; ln -s "$o" "$tmproot/wt/graphify-out"
bash "$SCRIPT" "$tmproot/wt/graphify-out" >/dev/null 2>&1
eq "symlinked graphify-out untouched" "$(left "$o")" \
  "2026-01-01 2026-08-03 2026-09-27 2026-10-18 2026-11-30 2026-12-02 2026-12-1x cache graph.json "

echo "---"; if [ "$fails" -eq 0 ]; then echo "ALL PASS"; else echo "$fails FAILED"; exit 1; fi
