"""`panel advise`: the background, non-gating panel.

While the user is at the keyboard the hook approves the AskUserQuestion at
once and starts this command detached. It reads the hook's JSON, runs the
external seats (`panel run`) for every question whose options carry a
"(Recommended)" marker, and writes one advice file:

    {"created_at": ..., "session_id": ..., "advice": [
        {"question", "recommended_label", "verdict", "summary"}, ...]}

The file is written 0600 and atomically (temp file + rename), so a reader
never sees half of it. Each decision is recorded with action "advisory":
the user answered without waiting for the panel.
"""
from __future__ import annotations

import json
import os
import tempfile
import time
from pathlib import Path

from panel.aggregate import aggregate
from panel.run import run

MARKER = "(Recommended)"


def marked_questions(hook_input: dict) -> list[dict]:
    """Build-prompt payloads for every question with a (Recommended) option.

    A '(Recommended; Panel-flagged)' label does not contain the marker
    substring, so a re-asked question is skipped, as in the hook.
    """
    payloads = []
    for q in (hook_input.get("tool_input") or {}).get("questions") or []:
        options = q.get("options") or []
        rec = next((o for o in options if MARKER in str(o.get("label", ""))), None)
        if rec is None:
            continue
        payloads.append({
            "question": str(q.get("question", "")),
            "options": [{"label": str(o.get("label", "")),
                         "description": str(o.get("description") or "")} for o in options],
            "recommended_label": str(rec["label"]),
            "reasoning": str(rec.get("description") or "(no reasoning supplied)"),
        })
    return payloads


def _write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def advise(config_path: str, hook_input_path: str, workdir: str, output: str) -> int:
    hook_input = json.loads(Path(hook_input_path).expanduser().read_text(encoding="utf-8"))
    work = Path(workdir).expanduser()
    work.mkdir(parents=True, exist_ok=True)
    work.chmod(0o700)
    advice = []
    for i, payload in enumerate(marked_questions(hook_input)):
        qfile = work / f"q{i}.json"
        qfile.write_text(json.dumps(payload), encoding="utf-8")
        qdir = work / f"q{i}"
        run(config_path, qfile, qdir)
        directive = json.loads(aggregate(
            str(config_path), str(qdir), payload["recommended_label"],
            question_file=str(qfile), action_override="advisory",
            session=str(hook_input.get("session_id") or "") or None,
        ))
        advice.append({
            "question": payload["question"],
            "recommended_label": payload["recommended_label"],
            "verdict": directive["verdict"],
            "summary": directive["summary"],
        })
    _write_atomic(Path(output).expanduser(), json.dumps({
        "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "session_id": str(hook_input.get("session_id", "")),
        "advice": advice,
    }) + "\n")
    return 0
