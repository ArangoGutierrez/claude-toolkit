"""Append-only JSONL telemetry for panel decisions.

One `decision` record per aggregate run, appended to the path from
config (`telemetry.jsonl`). This is what makes the panel auditable:
`decisions.jsonl` has never been written since the config field was
added, so panel effectiveness has been unmeasurable.

Best-effort, modeled on trace.py: every write failure is swallowed so
telemetry can NEVER break the panel's stdout directive (the skill parses
that stdout via jq). The user-visible question always survives.

Record schema (v=1):
    v                     : schema version (1)
    event                 : "decision"
    ts                    : UTC ISO-8601, e.g. "2026-07-09T12:34:56Z"
    session               : the Claude Code session id, "unknown" when nothing
                            supplies one. Rows from older versions can hold a
                            parent process id instead
    source                : optional; the config's `telemetry.source`, set by a
                            panel other than this one that shares the file
    question_id           : optional canonical id; null until a caller threads one
    question_digest       : sha256 of the JSON [question, sorted casefolded
                            option labels without the marker]; null when the
                            question is unreadable. Recompute it from the
                            AskUserQuestion call in a transcript to match a
                            vote with what the user chose
    recommended_label     : the option the panel reviewed
    verdict               : HOLD | SOFT-DISSENT | HARD-DISSENT | ERROR
    rationale_gate_passed : true | false | null
    panelists             : [{id, role, verdict}, ...], the votes that decided
    errored               : [id, ...] of every seat that gave no usable vote;
                            with a quorum these are absent from `panelists`
    veto                  : optional; present only when the veto is enabled.
                            {status, mode} always; on status "ok" also model,
                            p_recommended, p_best, best_is_recommended,
                            would_veto, applied, latency_ms; on "error" an
                            error_code. Option labels are not recorded.

Panelist rationale/alternative text is intentionally NOT recorded — it
is free-form and derived from question context; telemetry stays to
non-sensitive structured signal.
"""
from __future__ import annotations
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
DEFAULT_JSONL = "~/.claude/panel/decisions.jsonl"
ENV_OVERRIDE = "CLAUDE_PANEL_DECISIONS_JSONL"


def session_id() -> str:
    """The session a panel process works for: $CLAUDE_SESSION_ID when a caller
    exported one, else the id Claude Code gives every Bash call."""
    return (os.environ.get("CLAUDE_SESSION_ID")
            or os.environ.get("CLAUDE_CODE_SESSION_ID") or "unknown")


def resolve_jsonl_path(configured: str | None = None) -> Path:
    """Resolve the decisions.jsonl path, expanding a leading '~' via $HOME.

    Precedence: $CLAUDE_PANEL_DECISIONS_JSONL (a redirect knob, mirroring
    trace.py's $CLAUDE_PANEL_TRACE_LOG — used by tests to stay hermetic and
    for alternative routing) > the configured path > the built-in default.
    """
    override = os.environ.get(ENV_OVERRIDE)
    return Path(override or configured or DEFAULT_JSONL).expanduser()


def _warn_drop(reason: str, path) -> None:
    """Emit ONE stderr line when a decision record is dropped.

    Best-effort: this runs on the panel's failure path where the stdout
    directive (parsed by the skill via jq) still has to survive, so the
    warning must never raise and must never touch stdout.
    """
    try:
        # sys.stderr.write, not print(file=sys.stderr): when sys.stderr is
        # None, print silently falls back to STDOUT (would corrupt the jq-
        # parsed directive); .write raises AttributeError into the swallow.
        sys.stderr.write(
            f"[panel-telemetry] WARNING: decision record dropped ({reason}: {path}) "
            f"— run aggregate sandbox-disabled or widen the sandbox allowlist\n"
        )
    except Exception:
        pass


def append_decision(record: dict[str, Any], jsonl_path: str | None = None) -> bool:
    """Append one decision record as a single JSONL line. Best-effort.

    Stamps `v` (schema version) and `ts` (UTC ISO) when absent. Uses
    O_APPEND semantics (open mode "a") with one write() per record so
    concurrent appends do not interleave. Returns True when the row was
    written, False when the write was swallowed. Callers on the panel
    path ignore the return; tests assert on it.
    """
    record.setdefault("v", SCHEMA_VERSION)
    record.setdefault("ts", datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))

    try:
        line = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
    except (TypeError, ValueError):
        _warn_drop("serialize", resolve_jsonl_path(jsonl_path))
        return False

    path = resolve_jsonl_path(jsonl_path)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(path.parent, 0o700)
    except OSError:
        _warn_drop("mkdir", path)
        return False

    try:
        with open(path, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        _warn_drop("write", path)
        return False

    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    return True
