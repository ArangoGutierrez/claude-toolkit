#!/usr/bin/env bash
# graphify-prune-snapshots.sh <graphify-out-dir>: keep the newest
# GRAPHIFY_KEEP_SNAPSHOTS (default 3) dated snapshot folders, delete the rest.
#
# Before it overwrites a curated or LLM-labeled graph, graphify copies the old
# one into graphify-out/YYYY-MM-DD/, one folder per day, and never deletes any.
# Across 47 graphs that grew to 685 folders and 7.1 GB, 89% of all graph data.
# Only real folders named exactly YYYY-MM-DD count; symlinks are neither counted
# nor followed, and a graphify-out that is itself a symlink (a worktree sharing
# the main checkout's graph) is left to the main checkout's own run.
# bash 3.2 compatible. Exit 0, or 2 when the keep value is not a whole number.
set -uo pipefail

OUT="${1:?usage: graphify-prune-snapshots.sh <graphify-out-dir>}"
KEEP="${GRAPHIFY_KEEP_SNAPSHOTS:-3}"
case "$KEEP" in
  '' | *[!0-9]*)
    echo "graphify-prune-snapshots: GRAPHIFY_KEEP_SNAPSHOTS='$KEEP' is not a whole number; nothing pruned" >&2
    exit 2 ;;
esac
[ -d "$OUT" ] && [ ! -L "$OUT" ] || exit 0

# The glob expands in name order, and dated names sort oldest first.
dated=()
for p in "$OUT"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]; do
  [ -d "$p" ] && [ ! -L "$p" ] || continue
  dated+=("$p")
done
excess=$(( ${#dated[@]} - KEEP ))
removed=0; i=0
while [ "$i" -lt "$excess" ]; do
  rm -rf -- "${dated[$i]}" && removed=$((removed + 1))
  i=$((i + 1))
done
[ "$removed" -eq 0 ] || echo "pruned $removed snapshot(s) in $OUT"
exit 0
