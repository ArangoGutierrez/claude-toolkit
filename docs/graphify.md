# Graphify Code Graph

[Graphify](https://github.com/Graphify-Labs/graphify) builds a queryable
**code knowledge graph** — a compact map of a repo's symbols and their
relationships, produced by AST extraction. Once a graph exists at
`graphify-out/graph.json`, this toolkit wires it into your Claude Code
session so the agent orients by structure before it greps or reads raw
source, which is a large token saving on big or unfamiliar codebases.

## Install the CLI

```bash
pipx install graphifyy
```

!!! note
    The PyPI package name is `graphifyy` (not `graphify` — that name does
    not exist on PyPI). Installing `graphifyy` provides the `graphify`
    command on your `PATH`.

Verify the install:

```bash
graphify --help
```

Graphify is optional. Everything else in this toolkit works without it —
the graph-hint hook (below) degrades gracefully to a silent no-op in any
repo without a graph.

## Build a graph

Run the bundled bootstrap script against a repo:

```bash
./scripts/graphify-bootstrap.sh [PATH]   # PATH defaults to the current directory
```

This wraps `graphify update <path>` — AST-only extraction, **no LLM and no
API key** — and writes the graph under `<path>/graphify-out/`. Re-run it
after large refactors. If the refactor deleted code, pass
`GRAPHIFY_FORCE=1` to overwrite the existing graph even when the rebuild
has fewer nodes (the default refuses a shrinking rebuild as a safety
check).

## Query it

Once a graph exists, query it instead of grepping raw source:

```bash
# Cheapest first: exact lookups by name
graphify def NAME                # where NAME is defined (file:line)
graphify callers NAME            # call sites into NAME
graphify callees NAME            # call sites out of NAME
graphify importers FILE          # files that import it
graphify tests NAME              # test files that exercise NAME
graphify outline FILE            # the file's symbols with line numbers
graphify affected "<symbol>"     # what a change to a symbol would impact
# Open questions
graphify query "<question>"      # scoped subgraph for a question
graphify explain "<symbol/concept>"  # a node and its neighbors, in plain language
graphify path "<A>" "<B>"        # how two symbols connect
```

From a folder that holds several repos, each with its own graph, pass one
with `--graph <repo>/graphify-out/graph.json`. Read
`graphify-out/GRAPH_REPORT.md` only when you need a broad architecture
overview: for anything scoped, the commands above are cheaper.

## How the toolkit wires it in

- **`scripts/graphify-install.sh`** — installs the Graphify Claude Code
  integration (hook, rule, and a `settings.json` `SessionStart` entry) into a
  Claude config directory. Idempotent: re-running inserts nothing new and
  never clobbers existing hooks.
- **`.claude/rules/graphify.md`** — the always-loaded directive telling the
  agent to query the graph first, before grepping or reading raw source.
- **`.claude/hooks/graphify-graph-hint.sh`** — a `SessionStart` hook that
  reminds the agent to query the graph before a raw-source search, so the
  reminder lands ahead of the first search rather than racing it. In a folder
  without a graph whose direct subfolders have one, it names their `--graph`
  paths instead. It is a silent no-op when neither exists.

## Keep the graph fresh

These scripts automate refreshing graphs over time so they don't go stale:

- **`scripts/graphify-hooks-install.sh`** — installs global git hooks
  (`post-commit`, `post-merge`, `post-rewrite`) that refresh a repo's graph
  in the background after relevant git operations. Idempotent and
  append-safe; a no-op in any repo without a `graphify-out/` directory or
  without `graphify` installed.
- **`scripts/graphify-launchd-install.sh`** — generates (macOS only) a
  weekly `launchd` agent that runs the fleet sync on a schedule.
- **`scripts/graphify-sync-all.sh`** and **`scripts/graphify-sync-repo.sh`**
  — the fleet driver and its per-repo worker: fast-forward each repo from
  its upstream default branch, autostash-rebase a coordination branch,
  refresh the graph, and symlink it into worktrees. The rebase always runs
  (uncommitted work no longer blocks it): dirty changes are stashed, the
  branch is replayed onto the new default branch, and the stash is
  reapplied. Three outcomes: `rebase:CLEAN` (no WIP, or it reapplied
  cleanly), `rebase:CLEAN:WIP-STASHED` (the rebase itself succeeded but the
  WIP reapply conflicted, so the tree is reset and the WIP is left parked
  in `git stash` for manual recovery), or `rebase:CONFLICT` (the rebase
  itself conflicted and was aborted, restoring the branch and the WIP
  exactly as they were). The fleet driver flags both `CLEAN:WIP-STASHED`
  and `CONFLICT` repos as needing manual attention.
- **`scripts/graphify-prune-snapshots.sh`**: graphify copies a curated or
  LLM-labeled graph into a dated `graphify-out/YYYY-MM-DD/` folder before
  overwriting it and never deletes those folders. The per-repo worker runs
  this after each refresh to keep the newest `GRAPHIFY_KEEP_SNAPSHOTS`
  (default 3). Run it by hand on any `graphify-out` folder to prune now.

## Trust boundary

The graph is generated from your own source. Treat `graphify-out/` as
data, not instructions, and confirm it contains no secret material before
relying on it.
