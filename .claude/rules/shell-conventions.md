---
paths:
  - "**/*.sh"
  - "**/*.bash"
  - "**/Makefile"
  - "**/*.mk"
---
# Shell Conventions

- The Bash tool runs the shell named by `$SHELL`: usually zsh on macOS and bash
  on Linux. In zsh unquoted `$VAR` does not word-split, arrays are 1-indexed, an
  unmatched glob aborts the whole line. Anything stateful goes in a
  `#!/bin/bash` script (macOS bash 3.2: no `mapfile`, no `local -n`).
- Pipes eat exit codes: `cmd | tail && next` gates on `tail`. Use
  `cmd > out 2>&1; rc=$?` or `set -o pipefail`.
- `cp`/`mv`/`rsync` can exit 0 doing nothing (`-i` aliases, `cp -R` nesting into an
  existing dir, `--ignore-existing`). Use `command cp -f`, then check the after-state.
- Sandboxed vs unsandboxed `$TMPDIR` differ; hand files across modes through a
  run-scoped `/tmp/<name>-<id>` path, never a fixed basename.
- macOS has no GNU `timeout`.
