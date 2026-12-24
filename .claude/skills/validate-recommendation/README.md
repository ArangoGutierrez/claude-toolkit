# validate-recommendation

A Claude Code skill that validates `(Recommended)` options in
`AskUserQuestion` calls by dispatching panelists from configurable backends.
On a reversible fork it takes the recommendation unless the panel
hard-dissents; every high-stakes fork goes to the user with the panel's
review.

## How it works

1. The `validate-recommendation.sh` `PreToolUse` hook watches every
   `AskUserQuestion` call.
2. If any option label contains `(Recommended)` (and not
   `Panel-flagged`), the hook reads how long the user has been idle (see
   [Presence and background advice](#presence-and-background-advice)).
   - **Present** (idle under `CLAUDE_PANEL_AWAY_AFTER` seconds): the hook
     exits 0, so the question goes straight to the user, and starts
     `panel advise` detached in the background.
   - **Away**, or the idle time cannot be read: the hook writes the tool
     input to a session state file and exits 2 (block) with a stderr
     message instructing Claude to invoke this skill. This is the gating
     path, and `CLAUDE_PANEL=advise` takes it too.
3. SKILL.md dispatches enabled panelists from `~/.claude/panel/config.yml`
   in parallel. For each panelist:
   - External backends (`nat-*`, `codex-cli`, `http-classifier`): run by
     `panel run`, one subprocess per seat under one wall-clock budget
   - Backend `claude-subagent`: routed to the `Agent` tool with the
     configured subagent type
4. A Python aggregator reads the per-panelist verdict files, decides the
   verdict (`HOLD`, `SOFT-DISSENT`, `HARD-DISSENT`, `ERROR`), classifies
   the question's stakes, and emits a JSON directive whose `action` field
   tells Claude what to do:
   - `proceed`: take the recommendation (a reversible fork the panel held)
   - `proceed_noted`: take it and report the objection in the session's
     final summary (a reversible fork with a soft dissent)
   - `ask_with_review`: re-ask the user with the panel's review attached
     (every high-stakes fork, every hard dissent, and every voted verdict
     under `CLAUDE_PANEL=advise`)
   - `ask`: re-ask the original question (the panel failed)

## Configuration

### Required environment variables

These variables are required only if you configure panelists with specific
backends. If you're using only Claude subagents, no env vars are required.

| Variable | Effect |
|----------|--------|
| `$NVIDIA_API_KEY` | For `backend: nat-nim` panelists (NVIDIA Nemotron via langchain) |
| `$ANTHROPIC_API_KEY` | For `backend: nat-anthropic` panelists |
| `$OPENAI_API_KEY` | For `backend: nat-openai` panelists |
| `$CLAUDE_PANEL_VETO_ENDPOINT`, `$PANEL_VETO_API_KEY` | For `backend: http-classifier` panelists and the veto (see below) |

A `codex-cli` panelist needs the `codex` CLI on `PATH`, signed in with its
own credentials (`$CLAUDE_PANEL_CODEX_BIN` overrides the binary). It runs
`codex exec` read-only and ephemeral, in an empty working directory, with
the user's Codex config and rules ignored and the prompt on stdin. Codex
writes its own state under `~/.codex`, so a Bash sandbox that denies that
path makes the seat fail.

**Env file.** The background advisor and sandboxed shells do not read your
shell profile. `python -m panel` therefore loads `~/.claude/panel/env`
(override with `$CLAUDE_PANEL_ENV_FILE`) into still-unset variables: one
`NAME=value` per line, `export ` allowed. Only `CLAUDE_PANEL_*`, `PANEL_*`
and `NVIDIA_API_KEY` load, a variable already set wins, and the file is
ignored unless only you can read it (`chmod 600`).

The configuration lives in `~/.claude/panel/config.yml`. Each enabled
panelist specifies its backend and any required auth credentials. Missing
credentials → that panelist emits ERROR verdict; severity.decide() handles
it per your configured failure mode.

### Optional environment variables

| Variable | Default | Effect |
|----------|---------|--------|
| `CLAUDE_PANEL` | `on` | Controls panel behavior. `on` (default) acts on the directive's `action`, so it takes the recommendation only on a reversible fork (see Stakes). `advise` never takes a recommendation for you: while you are present it behaves as `on` (background advice, trace `decision=advise`), and when the gating panel runs every voted verdict is re-asked with the panel's review attached. `off` bypasses the panel entirely (hook exits without dispatching). |
| `CLAUDE_PANEL_TIMEOUT` | `90` | Per-panelist timeout (seconds). |
| `CLAUDE_PANEL_AWAY_AFTER` | `600` | Seconds without input after which the user counts as away, so a marked question goes to the gating panel. Below it the question goes straight to the user and the panel runs as background advice. A non-numeric value falls back to 600; when the idle time cannot be read, the gating panel runs, except in a Linux desktop-app session (see [Presence](#presence-and-background-advice)). Set `0` to gate every marked question, for unattended sessions. |
| `CLAUDE_PANEL_PROFILE` | unset | `solo` disables the `pe` and `qa` seats for one dispatch; `deep` enables them with quorum 3. |
| `CLAUDE_PANEL_ADVICE_DIR` | `~/.claude/panel/advice` | Where the background advisor writes `<session>.json` (mode 0600, atomic) and its `.pending` marker. |
| `CLAUDE_PANEL_ADVICE_WAIT` | `15` | Seconds `panel-advice-surface.sh` waits for pending advice after the user answers. Advice that arrives later is not shown, but its row is in `decisions.jsonl`. |
| `CLAUDE_PANEL_TRACE_LOG` | `~/.claude/debug/panel-trace.log` | Path the hook and aggregator append verdict telemetry to. The trace log is **always written** (one `event=presence` line per `AskUserQuestion` call unless `CLAUDE_PANEL=off`, one line per trigger, one line per verdict) so the operator can detect silent decay. Override path for tests or alternative routing. |
| `CLAUDE_PANEL_DEBUG` | unset | If set, the hook writes extra verbose lines to the trace log on top of the always-on telemetry. |

### Stakes

A marked question is high stakes unless its question text starts with
the tag `[reversible]` and neither the question nor any option names push,
merge, publish, post, send, delete, deploy, release or force (any
inflection, any case, whole words, including inside identifiers such as
`allow_auto_merge` or `deployProd`). High-stakes questions always wait for
the user. The directive and each `decisions.jsonl` row carry `stakes`,
`stakes_reason` (`tagged`, `untagged`, `keyword:<word>` or `no_question`)
and `action`; the trace verdict detail starts with `action=<action>
stakes=<level>`.

Tag a fork `[reversible]` when undoing the choice later is cheap and nothing
leaves the machine. Untagged forks fail safe: the panel still reviews them,
but the user decides.

### Optional veto on HOLD auto-takes

A `veto:` block in `config.yml` (disabled in the shipped template, with no
endpoint) adds a non-voting check scored by an HTTP classifier: any
endpoint that takes the options as JSON at `POST <base_url><path>` (path
default `/v1/classify`) and returns one probability per option. The request
and response shapes are in the `panel/veto.py` docstring. It sees what a
blinded seat sees, the question and the
marker-stripped options with their descriptions, and is never told which
option was recommended; if "recommend" survives stripping anywhere, it
skips that question. In `enforce` mode it can turn a HOLD into a
SOFT-DISSENT when it clearly prefers another option
(`P(recommended) <= p_max` and a lead of at least `margin`); in `shadow`
mode it changes nothing and records `p_recommended`, `would_veto` and
`applied` in `decisions.jsonl`. Every failure is a no-op.

**Egress:** when enabled, each paneled question's text and option
descriptions leave the machine for the configured endpoint.

| Variable | Effect |
|----------|--------|
| `CLAUDE_PANEL_VETO_ENDPOINT` | Overrides `veto.base_url`, so a private endpoint can stay out of the config file. |
| `CLAUDE_PANEL_VETO_PATH` | Overrides `veto.path`, for the same reason. It must be an absolute URL path (no query, fragment, `..` or host). |
| `PANEL_VETO_API_KEY` | Bearer key, and the only key ever sent to the classifier endpoint. |

**What shadow data can and cannot tell you yet.** It gives the veto's
agreement rate with each panel outcome and the distribution of
`p_recommended`. It cannot yet say whether a veto would have been *right*:
on a reversible HOLD the recommendation is auto-taken, so there is no user answer to
compare against, and no user-pick event exists yet. To get ground truth
before switching to `enforce`, run with `CLAUDE_PANEL=advise` so every
gated question is re-asked, and record your picks against the
`question_digest` in the veto record. The background advisor does not
score the veto.

### Panel v2: external voters, quorum and run budget

`panel run` dispatches every enabled external seat at once, each as its
own `panel dispatch` subprocess in its own process group, under one
wall-clock budget. A seat still running at its deadline (its
`timeout_seconds` plus a short start-up grace, never more than the budget)
is killed with its children and scored ERROR "timed out". Per-seat status
and latency go to `<workdir>/run.json` and one stderr line per seat. With
`--aggregate`, and only when no `claude-subagent` seat is enabled, it also
prints the directive.

| Key | Default | Effect |
|-----|---------|--------|
| `run.budget_seconds` | `60` | Wall-clock budget for the whole external fan-out, in (0, 600]. |
| `failure_mode.quorum` | unset | When set, at least this many valid votes decide on those votes; fewer is ERROR. The hard threshold stays a majority of the enabled count. |
| `panelists[].reasoning_effort` | `low` | `codex-cli` only: `codex exec -c model_reasoning_effort=...`. |

An `http-classifier` seat is blind-only: it scores the marker-stripped
options with the same request the veto sends, at the veto block's endpoint
and path, and votes for the most probable one.
A blinded `nat-*` or `codex-cli` seat takes role `VOTER`, whose persona
(`personas/voter.md`) asks for a `CHOICE:` line. A choice that copies the label and then its
description (`<label> - <description>`) resolves to that label; a choice
naming no listed option is ERROR.

## Presence and background advice

The panel stands in for you while you are away. Presence is your idle time:

- **macOS:** IOHIDSystem `HIDIdleTime` from `ioreg`. Any keyboard or mouse
  input on the Mac resets it, so answering from a phone or over SSH reads
  as away.
- **Linux:** inside tmux, the most recent `client_activity` among the
  session's attached clients; outside tmux, the access time of `$SSH_TTY`
  (what `w` reports as idle). A session with neither that the Claude desktop
  app started (`CLAUDE_CODE_ENTRYPOINT=claude-desktop`) has no terminal to
  read, so the hook goes by the question. It gates a call only when every
  question in it is marked and starts with `[reversible]`, because then the
  panel may settle all of it. Every other call goes straight to you with
  background advice, and so does every call under `CLAUDE_PANEL=advise`.

Anything unreadable (no tool, garbled output, a time in the future) is
`unknown`, and the gating panel runs.

While you are present, `panel advise` runs the external seats for every
marked question in the background and writes the advice file. Register the
`PostToolUse` hook below so the session sees that advice after you answer;
without it the advice still lands in `decisions.jsonl` (action
`advisory`). The advisor runs only the external seats: a `claude-subagent`
seat needs a session to spawn it, so it counts as a missing verdict there.

```json
"PostToolUse": [
  {
    "matcher": "AskUserQuestion",
    "hooks": [
      { "type": "command", "command": "$HOME/.claude/hooks/panel-advice-surface.sh" }
    ]
  }
]
```

`panel-advice-surface.sh` never blocks. It waits only when a `.pending`
marker shows an advisor is running, returns the advice as
`additionalContext`, and the session mentions it in one line only when the
panel dissents from the option you chose or reports a dead seat.

### One-off bypass

To disable the panel for a single session:

```bash
CLAUDE_PANEL=off claude
```

The hook exits immediately without dispatching panelists.

To preserve user agency while keeping the panel's audit value:

```bash
CLAUDE_PANEL=advise claude
```

The panel still runs and writes telemetry, but never takes a
recommendation for you: while you are present it runs as background
advice, and while you are away the gated question is re-asked with the
panel's review attached.

## Cost

Panel cost depends on your configuration. If all panelists use
`backend: claude-subagent`, the cost is the subagent context. If you
configure `nat-*` panelists:

- **NAT backends** (NVIDIA, Anthropic, OpenAI): token costs per the
  configured model. Typical inference call: 100-200 prompt tokens (question
  + options + persona) + up to 1024 completion tokens.
- **Claude subagent panelists**: full subagent context. Per the persona
  prompt, the subagent uses tools (Read, Grep, Glob) to consult
  `~/.claude/CLAUDE.md` and `~/.claude/rules/*.md` before rendering a
  verdict. Realistically 5-15k tokens per invocation including the
  rule-file reads.

Monitor actual usage via the trace log:
```bash
grep -c 'event=trigger' ~/.claude/debug/panel-trace.log
grep -c 'outcome=HOLD' ~/.claude/debug/panel-trace.log
```

To reduce cost: `CLAUDE_PANEL=off` bypasses the panel entirely.

## Files

```
.claude/
├── hooks/
│   ├── validate-recommendation.sh       (PreToolUse hook; deploys to ~/.claude/hooks/)
│   ├── validate-recommendation_test.sh  (hook tests)
│   ├── panel-advice-surface.sh          (PostToolUse hook; surfaces background advice)
│   └── panel-advice-surface_test.sh     (hook tests)
└── skills/validate-recommendation/
    ├── SKILL.md                  (orchestration instructions Claude follows)
    ├── panel/
    │   ├── severity.py           (N-panelist decision tree; pure)
    │   ├── aggregate.py          (reads config, verdicts; emits JSON)
    │   ├── config.py             (config.yml parser)
    │   ├── dispatch.py           (one seat: nat-*, codex-cli or http-classifier)
    │   ├── run.py                (parallel external fan-out, one budget)
    │   ├── advise.py             (background, non-gating panel)
    │   ├── health.py             (names a seat that keeps failing)
    │   ├── check.py              (one harmless question to every external seat)
    │   ├── envfile.py            (loads ~/.claude/panel/env)
    │   ├── stakes.py             (stakes of a question; verdict-to-action table)
    │   ├── veto.py               (blinded HTTP-classifier veto on HOLD; score + apply)
    │   ├── cli.py                (CLI for manual debugging)
    │   └── tests/                (pytest suite)
    ├── personas/                 (per-role persona files for config-driven dispatch)
    │   ├── da.md
    │   ├── pe.md
    │   ├── qa.md
    │   └── voter.md              (blinded external seats: CHOICE + RATIONALE)
    ├── fixtures/                 (verdict + config fixtures for tests)
    └── README.md                 (this file)
```

## Running the test suites

From this skill's directory:

```bash
cd ~/.claude/skills/validate-recommendation
CLAUDE_PANEL_TRACE_LOG="$(mktemp)" PYTHONPATH="$HOME/.claude" \
    "${CLAUDE_PANEL_PYTHON:-python3.12}" -m pytest panel/tests/ -q
```

Expected: no failures. The interpreter needs `pytest`, `pyyaml`,
`requests` and `pydantic`: `tool/__init__.py` imports `requests` and
`pydantic`, so without them the dispatch tests fail on import. Point `CLAUDE_PANEL_TRACE_LOG` at a
scratch file, or some tests append verdict lines to the live trace log.
`test_veto.py` binds local sockets, so a sandbox that denies them fails
those tests. CI runs the same command from the checkout, with `PYTHONPATH` set
to the checkout's `.claude`. The suite covers the severity decision tree,
stakes, the veto, the JSON aggregator, config parsing, dispatch routing, and CLI
wiring.

## E2E smoke test (post-install)

After syncing this skill to `~/.claude/`:

1. Verify the config is present:
   ```bash
   cd ~/.claude/skills/validate-recommendation && \
       PYTHONPATH="$HOME/.claude" "${CLAUDE_PANEL_PYTHON:-python3.12}" -m panel lint-config 2>&1 | head -5
   ```
   Should print `OK: <n> enabled panelist(s) (of <m> configured)`.

2. Confirm `CLAUDE_PANEL` is unset (default = on):
   ```bash
   echo "${CLAUDE_PANEL:-on}"
   ```
   Should print `on`.

3. Open a fresh Claude Code session with `CLAUDE_PANEL_AWAY_AFTER=0 claude`.
   While you are present the hook otherwise sends a marked question
   straight to you and the panel runs only as background advice.

4. Prompt the assistant for a recommendation that triggers
   `AskUserQuestion`, e.g.:
   > "Recommend an HTTP client for a Go service that needs retries.
   > Show 3 options, and start the question with [reversible]."

5. Verify behavior:
   - The assistant should announce that it's running the panel before
     surfacing any user-facing question.
   - On HOLD: the assistant prints the panel rationales and proceeds
     without showing the question. You never see the `AskUserQuestion`
     UI for that decision.
   - On a soft dissent: it proceeds and prints the objection.
   - On a hard dissent: the question shows up with a
     `Panel HARD-DISSENT:` line appended.
   - Without the `[reversible]` tag every verdict shows you the question,
     with the panel's review attached.

6. Inspect the trace log:
   ```bash
   tail -n 20 ~/.claude/debug/panel-trace.log
   ```
   Should contain `event=trigger` and `outcome=HOLD/SOFT-DISSENT/HARD-DISSENT` lines.

7. Run with bypass to verify the off-switch:
   ```bash
   CLAUDE_PANEL=off claude
   ```
   Same prompt as step 4 — the panel should NOT fire; the question
   appears immediately with the original options.

## Troubleshooting

**Is the panel actually working?** Check the trace log:

```bash
tail -n 20 ~/.claude/debug/panel-trace.log
grep -c 'outcome=HOLD' ~/.claude/debug/panel-trace.log
grep -c 'outcome=SOFT-DISSENT' ~/.claude/debug/panel-trace.log
grep -c 'outcome=HARD-DISSENT' ~/.claude/debug/panel-trace.log
grep -c 'outcome=ERROR' ~/.claude/debug/panel-trace.log
```

If trigger count is 0 the panel is not firing (see "panel never fires"
below). If ERROR count is high while other outcomes are 0, the panel is
firing but every dispatch is failing — most likely missing credentials
for your configured backends.

**The panel never fires.** Check that the hook is registered in
`~/.claude/settings.json` under `hooks.PreToolUse` with matcher
`AskUserQuestion`. Run `jq '.hooks.PreToolUse[] | select(.matcher == "AskUserQuestion")' ~/.claude/settings.json` to verify.
Then read the `event=presence` lines: `decision=present` means you were
present, so the question went straight to you and an `event=advise_started`
line follows; `decision=advise` is the same under `CLAUDE_PANEL=advise`;
`decision=-` means the question carried no `(Recommended)` marker;
`decision=unknown` means the idle time could not be read and the gating
panel ran. A desktop-app session on Linux adds a reason: `decision=unknown
reason=desktop_reversible` was gated because the panel could settle it, and
`reason=desktop` went straight to you. The background advisor logs to
`panel-advise.log` beside the trace log.

**The summary says "Dead seat".** That seat errored in each of its last 5
decisions while the others kept the quorum. To ask every external seat one
harmless question, disabled seats included:

```bash
cd ~/.claude/skills/validate-recommendation && \
    PYTHONPATH="$HOME/.claude" "${CLAUDE_PANEL_PYTHON:-python3.12}" -m panel check-seats
```

It prints one line per seat and exits 1 when an enabled seat gave no answer.

**Every recommendation hits the ERROR path.** Check which backends are
enabled in `~/.claude/panel/config.yml`. For each `nat-*` backend,
confirm the required env var is set (NVIDIA_API_KEY, ANTHROPIC_API_KEY,
or OPENAI_API_KEY). For `claude-subagent` backends, ensure the subagent
type exists (check `~/.claude/agents/` or parent repo).

## Uninstall

1. Remove the matcher blocks from `.claude/settings.json` under
   `hooks.PreToolUse` (the entry pointing at
   `validate-recommendation.sh`) and `hooks.PostToolUse` (the entry
   pointing at `panel-advice-surface.sh`).
2. Delete the skill and hook files:
   ```bash
   rm -rf .claude/skills/validate-recommendation/
   rm -f .claude/hooks/validate-recommendation.sh \
         .claude/hooks/validate-recommendation_test.sh \
         .claude/hooks/panel-advice-surface.sh \
         .claude/hooks/panel-advice-surface_test.sh
   ```
3. Re-run `./scripts/deploy.sh` (or hand-delete from `~/.claude/`).

## Security notes

- Verdict files live at `~/.claude/panel/work/<session-id>/<panelist-id>.verdict`
  and are created with `umask 077` so they are mode 0600 (user-only readable).
- Per-session workdir is cleaned up after the skill finishes aggregating.
- For `nat-*` panelists: API credentials are passed through langchain
  providers. They are never written to files or logged in trace output
  (trace logs only record outcome, not prompts or responses).
- For `claude-subagent` panelists: the Agent tool's response is written
  verbatim to a verdict file; SKILL.md parses it for VERDICT/RATIONALE/ALTERNATIVE.
- The hook fails open: any error in hook bash logic results in `exit 0`
  (approve). This prevents broken hooks from blocking `AskUserQuestion` entirely.

## Phase 3b: `panel dispatch` (backend abstraction)

You can invoke one panelist end-to-end from the CLI for debugging:

```bash
/opt/homebrew/bin/python3.12 -m panel dispatch \
    --panelist <id-from-config.yml> \
    --prompt-file /path/to/templated-user-body.txt \
    --output /tmp/panelist.verdict
cat /tmp/panelist.verdict
```

Exit codes:
- `0` — verdict file written (HOLD, OVERTURN, or ERROR — any structured outcome)
- `1` — caller-supplied path/id invalid (no verdict file written)

The `panel dispatch` command reads the panelist config (backend, model,
auth credentials) and routes to the appropriate langchain provider
(ChatNVIDIA, ChatAnthropic, ChatOpenAI). It is invoked automatically by
SKILL.md per `nat-*` panelist; the CLI usage above is for manual debugging only.

Backend implementation routes through langchain providers directly
(`ChatNVIDIA`, `ChatAnthropic`, `ChatOpenAI`). The single mockable test
seam is `panel.dispatch._invoke_nat`; tests mock at that boundary only.

Required env vars per backend (only needed for `nat-*` panelists in config):
- `nat-nim`: `$NVIDIA_API_KEY` (langchain-nvidia-ai-endpoints reads it natively)
- `nat-anthropic`: `$ANTHROPIC_API_KEY`
- `nat-openai`: `$OPENAI_API_KEY`

Missing env vars → dispatch still exits 0; verdict file contains
`VERDICT: ERROR` with the auth failure in the rationale. Same applies
to network errors and malformed model responses.

## Phase 3c: N-panelist JSON aggregator

`panel aggregate` is now N-panelist and emits a single-line JSON
directive on stdout. SKILL.md parses it via `jq`.

### CLI

```bash
/opt/homebrew/bin/python3.12 -m panel aggregate \
    --config ~/.claude/panel/config.yml \
    --verdicts-dir ~/.claude/panel/work/<session-id>/ \
    --recommended-label "Option A (Recommended)" \
    --question-file /path/to/question.json
```

`--question-file` is the question payload that `build-prompt` also takes. The
stakes come from it: without it the directive reports `stakes: high` with
`stakes_reason: no_question`, so the user is always asked.

### JSON directive shape

```json
{
  "verdict": "HOLD | SOFT-DISSENT | HARD-DISSENT | ERROR",
  "summary": "<user-facing one-line, already sanitized>",
  "rationale_gate_passed": true | false | null,
  "stakes": "reversible | high",
  "stakes_reason": "tagged | untagged | keyword:<word> | no_question",
  "action": "proceed | proceed_noted | ask_with_review | ask",
  "panelists": [
    {"id": "<panelist-id>", "role": "DA|PE|QA|...",
     "verdict": "HOLD|OVERTURN|ERROR",
     "rationale": "<verbatim, sanitized>",
     "alternative": "<verbatim option label or 'n/a'>"}
  ],
  "escalate_to_user": true  // present and true on Phase 3c HARD-DISSENT
}
```

Phase 5+ will add a `re_brainstorm` payload on HARD-DISSENT when
`cycle < max_cycles`. Phase 3c always emits `escalate_to_user: true`
on HARD-DISSENT (no cycle machinery yet).

### Verdict file convention

Per-session subdir: `~/.claude/panel/work/<session-id>/<id>.verdict`
where `<id>` matches the panelist's `id` in `~/.claude/panel/config.yml`.
SKILL.md creates the subdir; `panel dispatch` writes verdict files for
`nat-*` panelists; SKILL.md writes verdict files for `claude-subagent`
panelists from the Agent tool's response. Missing verdict files coerce
to ERROR-status panelist rows.
