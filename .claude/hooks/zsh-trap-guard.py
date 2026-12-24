#!/usr/bin/env python3
"""zsh-trap-guard.py - block two zsh traps in Bash-tool commands.

Hook: PreToolUse (matcher: Bash)

Does nothing unless the Bash tool runs zsh: under bash both habits are valid.
Claude Code takes the shell from CLAUDE_CODE_SHELL, then $SHELL, then the first
zsh, then bash, on the machine (code.claude.com/docs/en/env-vars); the hook sees
the same two variables, and bash_tool_shell() repeats that order.

Two bash habits fail under zsh:
  - $PIPESTATUS does not exist: it expands empty, and under `set -u` it aborts
    the command. zsh spells it $pipestatus, 1-indexed.
  - An unquoted word starting with '=' is EQUALS expansion: `echo =====`
    aborts the WHOLE command line ("==== not found"), `[ a == b ]` fails with
    "= not found", and `=ls` silently becomes /bin/ls.

Heredoc bodies are not shell words, so they are stripped before either check.
One left-to-right scan then tracks quotes, backslash escapes and comments the
way zsh does: escaped characters, '# ...' comments and single-quoted spans are
dropped from both checks; double-quoted spans stay in for $PIPESTATUS (zsh
expands there) but not for '=' (nor [[ ]] or (( )), where '==' is an operator).

Exit 0 = allow. Exit 2 = block (stderr becomes the model's feedback).
Malformed input never blocks.
"""
import json
import os
import re
import sys

MSG_PIPESTATUS = (
    "BLOCKED: zsh has no $PIPESTATUS (empty, and fatal under set -u); "
    "use $pipestatus (1-indexed) or run the pipeline from a #!/bin/bash script."
)
MSG_EQUALS = (
    "BLOCKED: zsh expands an unquoted word starting with '=' "
    "(echo ===== aborts the whole line; [ a == b ] fails; =ls becomes /bin/ls). "
    "Quote it or use [[ ]]."
)

# `<<WORD`, `<<'WORD'`, `<<"WORD"`, `<<-WORD`; never the `<<<` here-string.
HEREDOC_OP = re.compile(r"(?<!<)<<(?!<)(-?)[ \t]*(['\"]?)([A-Za-z_][\w.-]*)\2")
# An unquoted '#' after one of these (or at the start) begins a comment.
WORD_BREAK = " \t\n;&|()"
DBRACKET = re.compile(r"\[\[.*?\]\]", re.S)
# (( )) and $(( )): zsh arithmetic, where == is a comparison, not an EQUALS word.
ARITH = re.compile(r"\$?\(\(.*?\)\)", re.S)

PIPESTATUS_RE = re.compile(r"\$\{?PIPESTATUS\b")
EQUALS_RE = re.compile(r"(?:^|[\s;&|(])=[^\s;&|)]")


# Searched after PATH when neither variable names a usable shell.
STANDARD_DIRS = ("/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin")


def shell_name(path):
    """'zsh' or 'bash' when path is an executable of that name, else None."""
    name = os.path.basename(path)
    if name in ("zsh", "bash") and os.path.isfile(path) and os.access(path, os.X_OK):
        return name
    return None


def bash_tool_shell():
    """The shell Claude Code's Bash tool uses: 'zsh', 'bash' or None."""
    for var in ("CLAUDE_CODE_SHELL", "SHELL"):
        name = shell_name(os.environ.get(var, ""))
        if name:
            return name
    dirs = [d for d in os.environ.get("PATH", "").split(os.pathsep) if d]
    for name in ("zsh", "bash"):
        for folder in dirs + list(STANDARD_DIRS):
            if shell_name(os.path.join(folder, name)):
                return name
    return None


def strip_heredoc_bodies(cmd):
    """Drop every line from after a heredoc operator through its terminator."""
    out = []
    pending = []  # queue of (terminator, strip_tabs) awaiting their bodies
    for line in cmd.split("\n"):
        if pending:
            term, strip_tabs = pending[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == term:
                pending.pop(0)
            continue
        out.append(line)
        for m in HEREDOC_OP.finditer(line):
            pending.append((m.group(3), m.group(1) == "-"))
    return "\n".join(out)


def scan(text):
    """Return (pipestatus_view, equals_view) of text.

    Both views drop comments and replace each escaped character and each
    single-quoted span with '_', so neither can form a '$' or a word-initial
    '='. The pipestatus view keeps double-quoted spans; the equals view
    replaces them with '_' too, so `echo "a"=b` is not an '=' word.
    """
    ps, eq = [], []
    quote = None  # None, "'" or '"'
    word_start = True
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if quote == "'":
            if c == "'":
                quote = None
            i += 1
            continue
        if quote == '"':
            if c == "\\":
                ps.append("_")
                i += 2
                continue
            if c == '"':
                quote = None
            ps.append(c)
            i += 1
            continue
        if c == "\\":
            if text[i + 1:i + 2] != "\n":  # backslash-newline joins the lines
                ps.append("_")
                eq.append("_")
                word_start = False
            i += 2
            continue
        if c == "#" and word_start:
            end = text.find("\n", i)
            i = n if end < 0 else end
            continue
        if c == "'" or c == '"':
            quote = c
            ps.append("_" if c == "'" else c)
            eq.append("_")
            word_start = False
            i += 1
            continue
        ps.append(c)
        eq.append(c)
        word_start = c in WORD_BREAK
        i += 1
    return "".join(ps), "".join(eq)


def strip_dbracket(text):
    return DBRACKET.sub("", text)


def strip_arith(text):
    return ARITH.sub("", text)


def main():
    if bash_tool_shell() != "zsh":
        return 0
    try:
        data = json.load(sys.stdin)
        cmd = data["tool_input"]["command"]
    except Exception:
        return 0
    if not isinstance(cmd, str) or not cmd:
        return 0

    ps_view, eq_view = scan(strip_heredoc_bodies(cmd))

    if PIPESTATUS_RE.search(ps_view):
        print(MSG_PIPESTATUS, file=sys.stderr)
        return 2

    if EQUALS_RE.search(strip_arith(strip_dbracket(eq_view))):
        print(MSG_EQUALS, file=sys.stderr)
        return 2

    return 0


if __name__ == "__main__":
    sys.exit(main())
