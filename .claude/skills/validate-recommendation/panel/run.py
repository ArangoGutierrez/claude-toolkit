"""`panel run`: dispatch every enabled external seat in parallel, one process.

Each external seat (any backend except claude-subagent) gets its blinded or
unblinded prompt built here and runs as its own `python -m panel dispatch`
subprocess in a fresh process group. The whole fan-out shares one wall-clock
budget (`run.budget_seconds`); a seat still running when its deadline passes
has its process group killed (which takes a `codex` grandchild with it) and
gets an ERROR verdict naming the timeout. Per-seat status and latency land in
<workdir>/run.json and one line per seat on stderr.

With --aggregate, and only when no claude-subagent seat is enabled, the
directive JSON is printed on stdout, exactly as `panel aggregate` prints it.
"""
from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from panel.config import Config, Panelist, load_config
from panel.prompt import build_prompt_body

SKILL_DIR = Path(__file__).resolve().parent.parent
PERSONAS_DIR = SKILL_DIR / "personas"
_POLL_SECONDS = 0.05
_START_GRACE_SECONDS = 5


def build_prompt(panelist: Panelist, payload: dict) -> str:
    """The prompt body for one seat; a blinded seat never gets the reasoning."""
    return build_prompt_body(
        payload["question"],
        [(o["label"], o["description"]) for o in payload["options"]],
        payload.get("recommended_label", ""),
        "" if panelist.blind else payload.get("reasoning", "(no reasoning supplied)"),
        blind=panelist.blind,
    )


def _write_private(path: Path, text: str) -> None:
    old = os.umask(0o077)
    try:
        path.write_text(text, encoding="utf-8")
    finally:
        os.umask(old)


def _open_private(path: Path):
    """A 0600 file for one seat's stderr: a pipe nobody drains can fill and
    stall the seat until its deadline, a file cannot."""
    return os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w")


def _timeout_verdict(seconds: float, why: str) -> str:
    return (f"VERDICT: ERROR\nRATIONALE: panelist timed out after {seconds:g}s ({why})\n"
            f"ALTERNATIVE: n/a\n")


def _kill_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    proc.wait()


class _Seat:
    def __init__(self, panelist: Panelist, proc: subprocess.Popen, limit: float, why: str):
        self.panelist = panelist
        self.proc = proc
        self.limit = limit
        self.why = why


def run(config_path: str | Path, question_file: str | Path, workdir: str | Path,
        budget_seconds: float | None = None,
        include_disabled: bool = False) -> tuple[Config, dict]:
    """Fan out the external seats; return (config, {seat id: timing record}).

    include_disabled asks the disabled external seats too (`check-seats`).
    """
    cfg = load_config(config_path)
    budget = float(budget_seconds or cfg.run.budget_seconds)
    work = Path(workdir).expanduser()
    work.mkdir(parents=True, exist_ok=True)
    work.chmod(0o700)
    question_path = Path(question_file).expanduser()
    payload = json.loads(question_path.read_text(encoding="utf-8"))

    started = time.monotonic()
    running: list[_Seat] = []
    for p in cfg.panelists:
        if p.backend == "claude-subagent" or not (p.enabled or include_disabled):
            continue
        prompt = work / f"{p.id}.prompt.txt"
        _write_private(prompt, build_prompt(p, payload))
        (work / f"{p.id}.verdict").unlink(missing_ok=True)
        env = dict(os.environ, CLAUDE_NAT_HTTP_TIMEOUT=str(p.timeout_seconds))
        proc = subprocess.Popen(
            [sys.executable, "-m", "panel", "dispatch", "--panelist", p.id,
             "--config", str(config_path),
             "--persona", str(PERSONAS_DIR / f"{p.role.lower()}.md"),
             "--prompt-file", str(prompt), "--question-file", str(question_path),
             "--output", str(work / f"{p.id}.verdict")],
            cwd=SKILL_DIR, env=env, start_new_session=True,
            stdout=subprocess.DEVNULL, stderr=_open_private(work / f"{p.id}.stderr"),
        )
        # A seat gets its own timeout plus start-up grace, never more than
        # the shared budget.
        own = p.timeout_seconds + _START_GRACE_SECONDS
        limit, why = (budget, "run budget") if budget <= own else (own, "seat timeout")
        running.append(_Seat(p, proc, limit, why))

    timing: dict[str, dict] = {}
    while running:
        elapsed = time.monotonic() - started
        for seat in list(running):
            rc = seat.proc.poll()
            if rc is None and elapsed < seat.limit:
                continue
            timing[seat.panelist.id] = _finish(seat, rc, work, elapsed)
            running.remove(seat)
        if running:
            time.sleep(_POLL_SECONDS)

    _write_private(work / "run.json", json.dumps(timing, indent=2) + "\n")
    return cfg, timing


def _finish(seat: _Seat, rc: int | None, work: Path, elapsed: float) -> dict:
    """Close one seat out: kill it if still running, log, return its record."""
    pid = seat.panelist.id
    verdict = work / f"{pid}.verdict"
    if rc is None:
        _kill_group(seat.proc)
        _write_private(verdict, _timeout_verdict(seat.limit, seat.why))
        status = "timeout"
    else:
        status = "ok" if rc == 0 and verdict.is_file() else f"exit_{rc}"
        # dispatch exits 0 after writing an ERROR verdict for a failed backend
        if status == "ok" and _read(verdict).startswith("VERDICT: ERROR"):
            status = "error"
        if status != "ok":
            err = _read(work / f"{pid}.stderr").strip()
            if err:
                print(f"panel run: {pid}: {err.splitlines()[-1]}", file=sys.stderr)
    first = verdict.read_text(encoding="utf-8").splitlines()[:1] if verdict.is_file() else []
    print(f"panel run: {pid:<10} {status:<8} {elapsed:6.1f}s  "
          f"{first[0] if first else '(no verdict)'}", file=sys.stderr)
    return {"status": status, "latency_ms": int(elapsed * 1000),
            "backend": seat.panelist.backend}


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def main(args) -> int:
    cfg, _ = run(args.config, args.question_file, args.workdir, args.budget_seconds)
    if not args.aggregate:
        return 0
    pending = [p.id for p in cfg.panelists if p.enabled and p.backend == "claude-subagent"]
    if pending:
        print("panel run: --aggregate needs every enabled seat to be external; "
              f"pending claude-subagent seats: {', '.join(pending)}", file=sys.stderr)
        return 2
    from panel.aggregate import aggregate
    payload = json.loads(Path(args.question_file).expanduser().read_text(encoding="utf-8"))
    print(aggregate(
        str(args.config), str(args.workdir), payload.get("recommended_label", ""),
        question_id=args.question_id, question_file=str(args.question_file),
    ))
    return 0
