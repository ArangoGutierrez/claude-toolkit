# Hooks

Deterministic shell hooks that Claude Code runs at lifecycle events. Each hook
reads the event JSON on stdin, does one small thing, and exits — they never call
a model. Wire a hook by adding its command block to `.claude/settings.json` under
the matching event, then deploy the file into `~/.claude/` (e.g. via
`scripts/deploy.sh`). Every command below uses `$HOME/.claude/hooks/…` so the
same `settings.json` works on any machine.

## What ships, and what is wired

| Hook | Event | Wired in `settings.json` |
|------|-------|--------------------------|
| `session-goal-init.sh` | `SessionStart` | yes |
| `graphify-graph-hint.sh` | `SessionStart` | yes |
| `test-quality-lint.sh` | `PostToolUse` (`Write\|Edit`) | yes |
| `bash-audit-log.sh` | `PostToolUse` (`Bash`) | yes |
| `ai-tell-guard.py` | `PreToolUse` (`Write\|Edit\|NotebookEdit`, plus `Bash` for commit trailers) | no, opt-in |
| `zsh-trap-guard.py` | `PreToolUse` (`Bash`) | no, opt-in |
| `budget-governor.sh` | `Stop` | no, opt-in |
| `done-hook.sh` | `Stop` | no, opt-in |
| `validate-recommendation.sh` | `PreToolUse` (`AskUserQuestion`) | no, opt-in |
| `panel-advice-surface.sh` | `PostToolUse` (`AskUserQuestion`) | no, opt-in |

The hook set is deliberately small: native Claude Code settings come first, and
a hook exists only for a check no setting can express. Jobs that earlier hooks
did now live here instead:

- **Current date:** Claude Code's own system context carries it.
- **Signed commits:** `commit.gpgsign` in git config, plus the `-s -S` commit
  convention in `CLAUDE.md`.
- **`agents-workbench` stays local:** the `Bash(git push * agents-workbench*)`
  deny rule in `settings.json`.
- **Publishing needs approval:** `permissions.ask` rules for `git push` and
  `gh`/`glab` write commands, plus `autoMode.soft_deny`.
- **TDD order and worktree isolation:** `rules/testing.md`,
  `CLAUDE.md`, and the TDD and worktree skills.
- **Context usage:** shown natively by Claude Code.

Registration snippets for three of the hooks follow. Each block
is additive: merge it into any existing array for that event rather than
replacing what's there.

## `bash-audit-log.sh` — PostToolUse audit log

Appends one line per Bash command the agent runs to
`~/.claude/audit/bash-commands-YYYY-MM-DD.log`
(`ISO8601 | session:<id> | cwd:<dir> | cmd: <command>`). URL-embedded
credentials and `--token`/`--password`/`--api-key`/`--secret` flag values are
redacted before the line is written, and a compound/multi-line command is folded
onto a single physical line so every sub-command shares the session marker. Always
exits 0 — logging never blocks the agent. Logs older than 30 days are pruned once
per day.

```json
"PostToolUse": [
  {
    "matcher": "Bash",
    "hooks": [
      { "type": "command", "command": "$HOME/.claude/hooks/bash-audit-log.sh" }
    ]
  }
]
```

## `budget-governor.sh` — Stop token-budget advisory

On Stop, sums output tokens across the session transcript (and any subagent
transcripts) and emits a one-time advisory to stderr as spend crosses 80% / 100%
of a declared budget. Purely advisory — always exits 0, never blocks.

Its one dependency is a per-session goal file; it degrades **silently** when the
file is absent, so it is safe to wire even if nothing writes goal files yet:

- Goal file: `$HOME/.claude/audit/session-goals/<session_id>.md`
- Budget line: the **last** line matching `Budget: <N|N.Nk|N.Nm>` in that file
  (e.g. `Budget: 200k`) sets the session's output-token budget.
- No goal file, or no `Budget:` line → the hook stays silent and exits 0.

Overrides: `BUDGET_GOVERNOR_GOAL_DIR`, `BUDGET_GOVERNOR_STATE_DIR`,
`BUDGET_GOVERNOR_VERBOSE=1` (always print a spend line). The full contract lives
in the hook's header comment.

```json
"Stop": [
  {
    "hooks": [
      { "type": "command", "command": "$HOME/.claude/hooks/budget-governor.sh" }
    ]
  }
]
```

## `zsh-trap-guard.py`: two bash habits that fail under zsh

On macOS, Claude Code's Bash tool usually runs zsh. There `$PIPESTATUS` expands
to nothing, and an unquoted word that starts with `=` (`echo =====`,
`[ a == b ]`) aborts the whole command line. The hook blocks both before they
run and names the zsh spelling.

It finds the shell the way Claude Code does: `CLAUDE_CODE_SHELL`, then `$SHELL`,
then the first zsh or bash on the machine. Under bash both habits are valid, so
there it does nothing.

```json
"PreToolUse": [
  {
    "matcher": "Bash",
    "hooks": [
      { "type": "command", "command": "$HOME/.claude/hooks/zsh-trap-guard.py" }
    ]
  }
]
```

## Tests

Each hook has a sibling `*_test.sh` harness that resolves its subject relative to
its own directory, so it runs from a checkout or a worktree:

```sh
bash .claude/hooks/bash-audit-log_test.sh < /dev/null
bash .claude/hooks/budget-governor_test.sh < /dev/null
```
