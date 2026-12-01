# Engineering Standards

Edit the first line for your own identity and stack. Everything else is meant to
hold for any project. Language and domain guidance lives in path-scoped
`rules/*.md`, which load only when a matching file is read.

## Hard rules
- Never push, open, comment on, review, merge, or send anything outside this machine
  without explicit approval for that specific action. Approval to do the work is not
  approval to post it. Subagents return drafts; they never post.
- Commits: conventional `type(scope): why`, signed and signed off (`git commit -s -S`).
  No AI co-author or "Generated with" trailers.
- Verify before claiming: a "done", "passes", or "X does not exist" claim cites a command
  run against the final state. A search that could not have matched proves no absence.
- Written text (files, commits, PRs): no emoji, no em-dash, no filler words. The
  `ai-tell-guard` hook blocks them.

## Design forks
At a real design fork (architecture, security posture, API shape, anything irreversible
or outward-facing) ask with `AskUserQuestion`, never in prose. Give exactly one option
labeled "(Recommended)" with its reasoning; the `validate-recommendation` hook may route
it to the review panel. Start the question with `[reversible]` when undoing is cheap and
nothing leaves the machine. Trivial reversible choices: just decide.

## Pointers
- PRs: draft first, one concern, short body (problem, change, test results).
- Past failure modes curated by `/reflection`: `~/.claude/skills/anti-patterns/learned.md`.
