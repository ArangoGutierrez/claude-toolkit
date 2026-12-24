"""Name the seats that have stopped answering.

A failed seat drops out of a directive that still has its quorum, so nothing
on screen says it is gone. Every row in decisions.jsonl lists the seats that
errored; a seat that errored now and in its previous DEAD_AFTER - 1 decisions
is reported. Reads the log only: no network calls.
"""
from __future__ import annotations

from panel.sanitize import strip_markdown
from panel.severity import ParsedVerdict, first_sentence
from panel.stats import load_rows
from panel.telemetry import resolve_jsonl_path

DEAD_AFTER = 5
_PREFIX = "panelist invocation failed: "
_MAX_ERROR = 120


def error_clause(rationale: str) -> str:
    """An ERROR verdict's rationale as one short clause."""
    text = first_sentence(strip_markdown(rationale).removeprefix(_PREFIX))
    return text.rstrip(".")[:_MAX_ERROR]


def _outcomes(rows: list, seat: str) -> list[bool]:
    """One entry per decision the seat took part in: True when it errored.

    A row without `errored` (written by an older version) says nothing about a
    seat that is missing from it, so it is skipped rather than guessed.
    """
    out = []
    for row in rows:
        verdict = next((p.get("verdict") for p in row.get("panelists") or []
                        if p.get("id") == seat), None)
        if seat in (row.get("errored") or []) or verdict == "ERROR":
            out.append(True)
        elif verdict is not None:
            out.append(False)
    return out


def dead_seat_note(errored: list[ParsedVerdict], jsonl: str | None,
                   source: str | None = None) -> str:
    """One sentence per dead seat, or "". Call it before this decision's own
    row is written: `errored` is the current decision, the log the ones before."""
    if not errored:
        return ""
    rows = [r for r in load_rows(resolve_jsonl_path(jsonl))
            if isinstance(r, dict) and r.get("source") == source]
    notes = []
    for seat in errored:
        before = _outcomes(rows, seat.id)[-(DEAD_AFTER - 1):]
        if len(before) == DEAD_AFTER - 1 and all(before):
            notes.append(f"Dead seat: {seat.id} errored in each of its last {DEAD_AFTER} "
                         f"decisions ({error_clause(seat.rationale)}).")
    return " ".join(notes)
