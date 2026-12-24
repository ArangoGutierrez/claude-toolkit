"""`panel check-seats`: ask every external seat one harmless question.

Run it by hand or on a schedule. Disabled external seats are asked too, so a
seat that was switched off because its backend died is noticed when it answers
again. claude-subagent seats need a Claude session and are skipped. Nothing is
aggregated, so the probe leaves no row in decisions.jsonl.

Exit 0 when every enabled seat answered, 1 when one did not.
"""
from __future__ import annotations

import json
import tempfile
from pathlib import Path

from panel.health import error_clause
from panel.run import run
from panel.verdict import parse_verdict_file

QUESTION = {
    "question": "Which of these is a fruit?",
    "options": [{"label": "Apple", "description": "Grows on a tree and is eaten raw."},
                {"label": "Hammer", "description": "A tool for driving nails."}],
}


def check_seats(config_path: str) -> int:
    with tempfile.TemporaryDirectory(prefix="panel-check-") as tmp:
        question = Path(tmp) / "question.json"
        question.write_text(json.dumps(QUESTION), encoding="utf-8")
        cfg, timing = run(config_path, question, tmp, include_disabled=True)
        failed = False
        for seat in cfg.panelists:
            if seat.id not in timing:
                continue
            name = seat.id if seat.enabled else f"{seat.id} (disabled)"
            record = timing[seat.id]
            if record["status"] == "ok":
                again = "" if seat.enabled else "; it can be enabled again"
                print(f"seat {name}: answered in {record['latency_ms'] / 1000:.1f}s{again}")
                continue
            verdict = Path(tmp) / f"{seat.id}.verdict"
            error = (error_clause(parse_verdict_file(verdict).rationale)
                     if verdict.is_file() else record["status"])
            print(f"seat {name}: no answer: {error}")
            failed = failed or seat.enabled
    return 1 if failed else 0
