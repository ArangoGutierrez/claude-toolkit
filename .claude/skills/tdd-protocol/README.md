# /tdd-protocol — the Red → Green → Mutate → Refactor cycle

`/tdd-protocol` is the reference for this toolkit's TDD cycle: Plan → Red (write
a failing test) → Green (minimum code to pass it) → Mutate (a mutation-testing
gate) → Refactor, never skipping a phase. No hook blocks an implementation write
that has no failing test yet: the cycle holds by discipline, and the
`test-quality-lint.sh` hook flags theater tests once they are written.

## When to use it

- Starting implementation work — load the full cycle and its phase signals
  (`[RED]`, `[GREEN]`, `[MUTATE]`, `[REFACTOR]`) before touching any code.
- You caught yourself writing implementation before a failing test exists:
  that is the wrong phase. Write the failing test first, then go back to the
  implementation.
- Deciding whether to run the mutation gate (`mutation-gate.sh`) between Green
  and Refactor, and interpreting what a survived-mutant result means.
- A diff is growing large and you want to isolate Red (test-writing) from
  Green (implementation) into separate subagent contexts, so the test author
  doesn't unconsciously shape the tests around the implementation they're
  already picturing.
- **Not for:** deciding *what* to build — that's `superpowers:brainstorming`
  and `superpowers:writing-plans`; this skill governs the code-writing cycle
  once a plan already exists.

## Examples

    > /tdd-protocol
    → Loads the cycle into context: Plan → Red → Green → Mutate → Refactor.
      For the task at hand, write the failing test first and signal `[RED]`
      before any implementation file is touched.

    > a Write/Edit leaves a Go test function with no assertion in it
    → `test-quality-lint.sh` (PostToolUse) exits 2 with "TEST QUALITY LINT:
      Theater test patterns detected in foo_test.go" and the issues it found
      on stderr; fix the test before going on.

    > after Green, run the mutation gate before Refactor
    → `mutation-gate.sh` runs gremlins (Go) or Stryker (TS/JS) on just the
      changed packages; a result like "MUTATION GATE FAILED: 45% of mutants
      survived (threshold: 30%)" means the tests are theater — go back to
      Red and strengthen them before Refactor.

## Setup

`test-quality-lint.sh` (PostToolUse hook on `Write|Edit`) ships wired into this
toolkit's hook config. The Mutate phase is optional and needs one mutation tool
on `PATH`:

```sh
go install github.com/go-gremlins/gremlins/cmd/gremlins@latest   # Go
npx stryker init                                                  # TS/JS, once per repo
```

Without either, `mutation-gate.sh` skips the gate for that language instead of
blocking.

## Notes

- Related: [`worktree-guide`](../worktree-guide/) for where this cycle runs;
  `superpowers:brainstorming` and `superpowers:writing-plans` own the Plan
  phase upstream of it. Index:
  [`docs/skills-and-commands.md`](../../../docs/skills-and-commands.md).
