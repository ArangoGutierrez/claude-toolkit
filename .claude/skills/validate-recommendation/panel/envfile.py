"""Load the panel's endpoints and key from ~/.claude/panel/env.

The hook's background `panel advise` and any sandboxed shell never read
the shell profile, so without this file the seats that take their endpoint
or key from the environment run without one and the panel falls below
quorum. The file holds only panel variables, one `NAME=value` per line
(`export ` and matching quotes allowed). Only allowlisted names load, a variable already set always
wins, and a file other users can read is ignored.
"""
from __future__ import annotations

import os
import re
import stat
import sys
from pathlib import Path

ENV_FILE_ENV = "CLAUDE_PANEL_ENV_FILE"
_LINE = re.compile(r"^(?:export\s+)?([A-Z_][A-Z0-9_]*)=(.*)$")
_ALLOWED = re.compile(r"^(CLAUDE_PANEL_[A-Z0-9_]+|PANEL_[A-Z0-9_]+|NVIDIA_API_KEY)$")


def default_path() -> Path:
    return Path(os.environ.get(ENV_FILE_ENV) or Path.home() / ".claude" / "panel" / "env")


def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def load_panel_env(path: str | Path | None = None) -> list[str]:
    """Set allowlisted, still-unset variables from the env file.

    Returns the names it set, in file order.
    """
    p = Path(path) if path is not None else default_path()
    try:
        st = p.stat()
    except OSError:
        return []
    if st.st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        print(f"panel: ignoring {p}: readable by other users (chmod 600 it)", file=sys.stderr)
        return []
    loaded: list[str] = []
    for raw in p.read_text(encoding="utf-8").splitlines():
        m = _LINE.match(raw.strip())
        if not m:
            continue
        name, value = m.group(1), _unquote(m.group(2))
        if not _ALLOWED.match(name) or name in os.environ:
            continue
        os.environ[name] = value
        loaded.append(name)
    return loaded
