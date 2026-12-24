"""`panel run`: one process fans out every external seat in parallel.

Real subprocesses end to end: `python -m panel run` spawns one
`panel dispatch` per seat, each of which runs a fake `codex` script. The
fake's behaviour is picked by the seat's model name, so one config can hold
a seat that agrees, one that dissents and one that hangs past the budget.
"""
import json
import os
import stat
import subprocess
import sys
import textwrap
import time
from pathlib import Path

import pytest

SKILL_DIR = Path(__file__).resolve().parent.parent.parent

FAKE_CODEX = r"""#!/bin/bash
model=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in -m) model="$2"; shift ;; -o) out="$2"; shift ;; esac
  shift
done
cat > /dev/null
case "$model" in
  hold) printf 'CHOICE: Alpha\nRATIONALE: alpha is simpler.\n' > "$out" ;;
  over) printf 'CHOICE: Beta\nRATIONALE: beta is safer.\n' > "$out" ;;
  slow) echo $$ > "$FAKE_DIR/slow.pid"; sleep 30; printf 'CHOICE: Alpha\n' > "$out" ;;
  fail) echo "backend unreachable" >&2; exit 3 ;;
esac
"""


@pytest.fixture
def env(tmp_path):
    d = tmp_path / "fake"
    d.mkdir()
    exe = d / "codex"
    exe.write_text(FAKE_CODEX)
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)
    e = dict(os.environ)
    e.update(CLAUDE_PANEL_CODEX_BIN=str(exe), FAKE_DIR=str(d),
             PYTHONDONTWRITEBYTECODE="1")
    return e


def _config(tmp_path, models, extra=""):
    seats = "\n".join(
        f"  - {{id: s{i}, role: VOTER, enabled: true, backend: codex-cli, "
        f"model: {m}, blind: true, timeout_seconds: 30}}"
        for i, m in enumerate(models))
    p = tmp_path / "config.yml"
    p.write_text("version: 1\npanelists:\n" + seats + "\n" + textwrap.dedent(f"""
        failure_mode:
          quorum: 2
        run:
          budget_seconds: 3
        telemetry:
          jsonl: {tmp_path / 'decisions.jsonl'}
    """) + extra)
    return p


def _question(tmp_path):
    q = tmp_path / "q.json"
    q.write_text(json.dumps({
        "question": "Which store?",
        "options": [{"label": "Alpha (Recommended)", "description": "a"},
                    {"label": "Beta", "description": "b"}],
        "recommended_label": "Alpha (Recommended)",
        "reasoning": "r",
    }))
    return q


def _run(tmp_path, env, cfg, *extra):
    work = tmp_path / "work"
    started = time.monotonic()
    proc = subprocess.run(
        [sys.executable, "-m", "panel", "run", "--config", str(cfg),
         "--question-file", str(_question(tmp_path)), "--workdir", str(work), *extra],
        cwd=SKILL_DIR, env=env, capture_output=True, text=True, timeout=60)
    return proc, work, time.monotonic() - started


def test_run_aggregates_a_split_with_a_timed_out_seat(tmp_path, env):
    proc, work, elapsed = _run(tmp_path, env, _config(tmp_path, ["hold", "over", "slow"]),
                               "--aggregate")
    assert proc.returncode == 0, proc.stderr
    directive = json.loads(proc.stdout)
    assert directive["verdict"] == "SOFT-DISSENT"
    # the budget (3s) bounds the run, not the hung seat's 30s sleep
    assert elapsed < 10
    assert (work / "s2.verdict").read_text() == (
        "VERDICT: ERROR\nRATIONALE: panelist timed out after 3s (run budget)\n"
        "ALTERNATIVE: n/a\n")
    timing = json.loads((work / "run.json").read_text())
    assert timing["s0"]["status"] == "ok" and isinstance(timing["s0"]["latency_ms"], int)
    assert timing["s2"]["status"] == "timeout"


def test_run_kills_the_hung_codex_grandchild(tmp_path, env):
    proc, _, _ = _run(tmp_path, env, _config(tmp_path, ["hold", "hold", "slow"]), "--aggregate")
    assert proc.returncode == 0, proc.stderr
    pid = int((Path(env["FAKE_DIR"]) / "slow.pid").read_text())
    time.sleep(0.2)
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


def test_run_all_agree_is_hold(tmp_path, env):
    proc, _, _ = _run(tmp_path, env, _config(tmp_path, ["hold", "hold", "hold"]), "--aggregate")
    assert proc.returncode == 0, proc.stderr
    assert json.loads(proc.stdout)["verdict"] == "HOLD"


def test_run_without_aggregate_only_writes_verdicts(tmp_path, env):
    proc, work, _ = _run(tmp_path, env, _config(tmp_path, ["hold", "over", "hold"]))
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout == ""
    assert (work / "s1.verdict").read_text() == "CHOICE: Beta\nRATIONALE: beta is safer.\n"


def test_run_aggregate_refuses_pending_subagent_seats(tmp_path, env):
    cfg = _config(tmp_path, ["hold", "hold"], extra=textwrap.dedent("""
        """))
    # add an enabled claude-subagent seat: 3 enabled, odd
    text = cfg.read_text().replace(
        "failure_mode:",
        "  - {id: pe, role: PE, enabled: true, backend: claude-subagent, "
        "subagent_type: principal-engineer, blind: true}\nfailure_mode:", 1)
    cfg.write_text(text)
    proc, work, _ = _run(tmp_path, env, cfg, "--aggregate")
    assert proc.returncode == 2
    assert proc.stderr.strip().splitlines()[-1] == (
        "panel run: --aggregate needs every enabled seat to be external; "
        "pending claude-subagent seats: pe")
    assert (work / "s0.verdict").exists()


def test_run_json_marks_an_errored_seat_as_error_not_ok(tmp_path, env):
    """A seat whose backend fails still exits 0 (dispatch writes an ERROR
    verdict), so rc alone said "ok". run.json is what an operator reads to see
    which voters are down: on 2026-12-02 two dead voters showed as "ok"."""
    proc, work, _ = _run(tmp_path, env, _config(tmp_path, ["hold", "fail", "hold"]),
                         "--aggregate")
    assert proc.returncode == 0, proc.stderr
    assert (work / "s1.verdict").read_text().startswith("VERDICT: ERROR\n")
    timing = json.loads((work / "run.json").read_text())
    assert timing["s0"]["status"] == "ok"
    assert timing["s1"]["status"] == "error"
