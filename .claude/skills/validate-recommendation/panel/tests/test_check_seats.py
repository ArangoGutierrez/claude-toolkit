"""`panel check-seats`: ask every external seat one harmless question.

It is how a seat that died is noticed, and a disabled seat that answers again.
Real subprocesses end to end with a fake `codex` that picks its behaviour from
the model name; the classifier seat has no endpoint, so it fails without any
network call.
"""
import os
import stat
import subprocess
import sys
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
  good) printf 'CHOICE: Apple\nRATIONALE: It is a fruit.\n' > "$out" ;;
  bad) echo 'model is gone' >&2; exit 3 ;;
esac
"""


@pytest.fixture
def check(tmp_path):
    exe = tmp_path / "codex"
    exe.write_text(FAKE_CODEX)
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)
    env = dict(os.environ, CLAUDE_PANEL_CODEX_BIN=str(exe), PYTHONDONTWRITEBYTECODE="1")
    env.pop("CLAUDE_PANEL_VETO_ENDPOINT", None)

    def _run(*seats):
        lines = ["version: 1", "panelists:"]
        for sid, enabled, model in seats:
            rest = ("backend: claude-subagent, subagent_type: x, role: PE" if model == "subagent"
                    else f"backend: {'http-classifier' if model == 'scorer' else 'codex-cli'}, "
                         f"model: {model}, role: VOTER")
            lines.append(f"  - {{id: {sid}, enabled: {str(enabled).lower()}, blind: true, "
                         f"timeout_seconds: 20, {rest}}}")
        cfg = tmp_path / "config.yml"
        cfg.write_text("\n".join(lines) + "\n")
        return subprocess.run(
            [sys.executable, "-m", "panel", "check-seats", "--config", str(cfg)],
            cwd=SKILL_DIR, env=env, capture_output=True, text=True, timeout=60)
    return _run


def test_every_external_seat_is_asked_and_a_dead_disabled_one_is_not_a_failure(check, decisions_log):
    proc = check(("codex", True, "good"), ("classifier", False, "scorer"),
                 ("pe", False, "subagent"))
    assert proc.returncode == 0, proc.stderr
    lines = proc.stdout.splitlines()
    assert len(lines) == 2  # the subagent seat cannot be asked from a script
    assert lines[0].startswith("seat codex: answered in ")
    assert lines[1].startswith("seat classifier (disabled): no answer: ")
    # A health probe is not a decision: it must not feed the statistics.
    assert not decisions_log.exists()


def test_an_enabled_seat_without_an_answer_fails_the_check_and_names_the_error(check):
    proc = check(("codex", True, "bad"))
    assert proc.returncode == 1
    assert proc.stdout == "seat codex: no answer: codex exited 3: model is gone\n"


def test_a_disabled_seat_that_answers_again_is_pointed_out(check):
    proc = check(("codex", True, "good"), ("old", False, "good"))
    assert proc.returncode == 0
    old = proc.stdout.splitlines()[1]
    assert old.startswith("seat old (disabled): answered in ")
    assert old.endswith("; it can be enabled again")
