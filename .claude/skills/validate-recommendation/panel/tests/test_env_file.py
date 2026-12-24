"""~/.claude/panel/env: the panel's endpoints and key for processes that never
read ~/.zshenv (the PreToolUse hook's background `panel advise`, sandboxed
shells). On 2026-12-02 every live advise run fell below quorum because the
nat-nim and classifier seats had no endpoint in the hook's environment.
"""
import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

from panel.envfile import load_panel_env

SKILL_DIR = Path(__file__).resolve().parent.parent.parent
VARS = ("CLAUDE_PANEL_DA_ENDPOINT", "CLAUDE_PANEL_VETO_ENDPOINT",
        "PANEL_DA_API_KEY", "AWS_SECRET_ACCESS_KEY")


@pytest.fixture
def clean(monkeypatch):
    for v in VARS:
        monkeypatch.delenv(v, raising=False)


def _write(tmp_path, body, mode=0o600):
    p = tmp_path / "env"
    p.write_text(textwrap.dedent(body))
    p.chmod(mode)
    return p


def test_loads_panel_variables_into_unset_environment(tmp_path, clean):
    p = _write(tmp_path, """\
        # panel endpoints
        export CLAUDE_PANEL_DA_ENDPOINT='https://nim.example.test/v1/chat/completions'
        PANEL_DA_API_KEY="k-123"

        CLAUDE_PANEL_VETO_ENDPOINT=https://classifier.example.test/v1
        """)
    assert load_panel_env(p) == ["CLAUDE_PANEL_DA_ENDPOINT", "PANEL_DA_API_KEY",
                                 "CLAUDE_PANEL_VETO_ENDPOINT"]
    assert os.environ["CLAUDE_PANEL_DA_ENDPOINT"] == "https://nim.example.test/v1/chat/completions"
    assert os.environ["PANEL_DA_API_KEY"] == "k-123"
    assert os.environ["CLAUDE_PANEL_VETO_ENDPOINT"] == "https://classifier.example.test/v1"


def test_never_overrides_a_variable_already_set(tmp_path, clean, monkeypatch):
    monkeypatch.setenv("PANEL_DA_API_KEY", "from-shell")
    p = _write(tmp_path, "PANEL_DA_API_KEY='from-file'\n")
    assert load_panel_env(p) == []
    assert os.environ["PANEL_DA_API_KEY"] == "from-shell"


def test_ignores_variables_outside_the_panel_allowlist(tmp_path, clean):
    p = _write(tmp_path, "AWS_SECRET_ACCESS_KEY=leak\nPANEL_DA_API_KEY=k\n")
    assert load_panel_env(p) == ["PANEL_DA_API_KEY"]
    assert "AWS_SECRET_ACCESS_KEY" not in os.environ


def test_refuses_a_file_other_users_can_read(tmp_path, clean, capsys):
    p = _write(tmp_path, "PANEL_DA_API_KEY=k\n", mode=0o644)
    assert load_panel_env(p) == []
    assert "PANEL_DA_API_KEY" not in os.environ
    assert capsys.readouterr().err == (
        f"panel: ignoring {p}: readable by other users (chmod 600 it)\n")


def test_missing_file_is_a_silent_no_op(tmp_path, clean, capsys):
    assert load_panel_env(tmp_path / "nope") == []
    assert capsys.readouterr().err == ""


def _lint(tmp_path, env):
    cfg = tmp_path / "config.yml"
    cfg.write_text("version: 1\npanelists:\n"
                   "  - {id: s0, role: VOTER, enabled: true, backend: codex-cli, "
                   "model: m, blind: true}\n"
                   "veto:\n  enabled: true\n  model: example-classifier\n")
    return subprocess.run([sys.executable, "-m", "panel", "lint-config", "--config", str(cfg)],
                          cwd=SKILL_DIR, env=env, capture_output=True, text=True, timeout=60)


def test_python_m_panel_loads_the_env_file_before_any_subcommand(tmp_path, clean):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1",
               CLAUDE_PANEL_ENV_FILE=str(_write(
                   tmp_path, "CLAUDE_PANEL_VETO_ENDPOINT=https://classifier.example.test/v1/classify\n")))
    proc = _lint(tmp_path, env)
    assert "veto: enabled (shadow), model=example-classifier, endpoint=https://classifier.example.test\n" in proc.stdout, proc.stdout + proc.stderr


def test_without_the_env_file_the_endpoint_stays_unset(tmp_path, clean):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1",
               CLAUDE_PANEL_ENV_FILE=str(tmp_path / "absent"))
    proc = _lint(tmp_path, env)
    assert "endpoint=unset: set veto.base_url or $CLAUDE_PANEL_VETO_ENDPOINT\n" in proc.stdout, proc.stdout + proc.stderr
