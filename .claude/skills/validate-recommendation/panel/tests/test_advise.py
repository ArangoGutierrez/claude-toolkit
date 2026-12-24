"""`panel advise`: the background, non-gating panel.

While the user is at the keyboard the hook lets the question through at once
and starts `panel advise` detached. advise reads the hook's own JSON, runs
the external seats for every question carrying a (Recommended) marker, and
writes one advice file that a later hook surfaces. Real subprocesses end to
end, with a fake `codex` picked by model name.
"""
import json
import os
import stat
import subprocess
import sys
import textwrap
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
  hold) printf 'CHOICE: Alpha\nRATIONALE: Alpha is simpler. More.\n' > "$out" ;;
  over) printf 'CHOICE: Beta\nRATIONALE: Beta is safer.\n' > "$out" ;;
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
    e.update(CLAUDE_PANEL_CODEX_BIN=str(exe), PYTHONDONTWRITEBYTECODE="1",
             CLAUDE_PANEL="on")
    e.pop("CLAUDE_SESSION_ID", None)
    e.pop("CLAUDE_CODE_SESSION_ID", None)
    return e


def _config(tmp_path, models):
    seats = "\n".join(
        f"  - {{id: {m}{i}, role: VOTER, enabled: true, backend: codex-cli, "
        f"model: {m}, blind: true, timeout_seconds: 30}}"
        for i, m in enumerate(models))
    p = tmp_path / "config.yml"
    p.write_text("version: 1\npanelists:\n" + seats + "\n" + textwrap.dedent(f"""
        failure_mode:
          quorum: 2
        run:
          budget_seconds: 20
        telemetry:
          jsonl: {tmp_path / 'decisions.jsonl'}
    """))
    return p


def _hook_input(tmp_path, questions):
    p = tmp_path / "hook.json"
    p.write_text(json.dumps({"session_id": "s-1", "tool_name": "AskUserQuestion",
                             "tool_input": {"questions": questions}}))
    return p


def _q(text, rec_marker="(Recommended)"):
    return {"question": text, "header": "h", "multiSelect": False, "options": [
        {"label": f"Alpha {rec_marker}", "description": "a is small"},
        {"label": "Beta", "description": "b is safe"}]}


def _advise(tmp_path, env, cfg, hook):
    out = tmp_path / "advice.json"
    proc = subprocess.run(
        [sys.executable, "-m", "panel", "advise", "--config", str(cfg),
         "--hook-input", str(hook), "--workdir", str(tmp_path / "work"),
         "--output", str(out)],
        cwd=SKILL_DIR, env=env, capture_output=True, text=True, timeout=60)
    return proc, out


def test_advise_writes_one_entry_per_marked_question(tmp_path, env):
    hook = _hook_input(tmp_path, [_q("Which store?"),
                                  {"question": "Unmarked?", "header": "h", "multiSelect": False,
                                   "options": [{"label": "X", "description": ""},
                                               {"label": "Y", "description": ""}]}])
    proc, out = _advise(tmp_path, env, _config(tmp_path, ["hold", "hold", "over"]), hook)
    assert proc.returncode == 0, proc.stderr
    advice = json.loads(out.read_text())["advice"]
    assert len(advice) == 1
    a = advice[0]
    assert a["question"] == "Which store?"
    assert a["recommended_label"] == "Alpha (Recommended)"
    assert a["verdict"] == "SOFT-DISSENT"
    assert a["summary"] == "**Panel review:** 2 of 3 hold. over2 → Beta: Beta is safer."
    assert stat.S_IMODE(out.stat().st_mode) == 0o600


def test_advise_skips_panel_flagged_questions(tmp_path, env):
    hook = _hook_input(tmp_path, [_q("Re-ask?", rec_marker="(Recommended; Panel-flagged)")])
    proc, out = _advise(tmp_path, env, _config(tmp_path, ["hold", "hold", "hold"]), hook)
    assert proc.returncode == 0, proc.stderr
    assert json.loads(out.read_text())["advice"] == []


def test_advise_records_the_decision_as_advisory(tmp_path, env):
    hook = _hook_input(tmp_path, [_q("Which store?")])
    proc, _ = _advise(tmp_path, env, _config(tmp_path, ["hold", "hold", "hold"]), hook)
    assert proc.returncode == 0, proc.stderr
    # conftest redirects telemetry through $CLAUDE_PANEL_DECISIONS_JSONL
    log = Path(env["CLAUDE_PANEL_DECISIONS_JSONL"])
    rows = [json.loads(line) for line in log.read_text().splitlines()]
    assert rows[-1]["verdict"] == "HOLD"
    assert rows[-1]["action"] == "advisory"
    # the hook input's session id, not "unknown": nothing exports it to advise
    assert rows[-1]["session"] == "s-1"
