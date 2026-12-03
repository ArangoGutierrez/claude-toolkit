"""dispatch for v2 voters: blinded CHOICE replies, codex-cli, http-classifier.

codex-cli is exercised through a real subprocess: a fake `codex` script
(pointed at by $CLAUDE_PANEL_CODEX_BIN) records its argv and stdin and
writes its reply to the -o path, exactly where the real CLI writes it.
http-classifier goes through veto.score's single seam, _post_classifier.
"""
import json
import os
import stat
import textwrap
from pathlib import Path
from unittest.mock import patch

import pytest

from panel.dispatch import dispatch

SYSTEM = "SYSTEM-PROMPT-MARKER: pick one option."
USER = "USER-PROMPT-MARKER: question body."


def _files(tmp_path, seat_yaml: str):
    cfg = tmp_path / "config.yml"
    cfg.write_text("version: 1\npanelists:\n" + textwrap.indent(
        textwrap.dedent(seat_yaml).strip(), "  ") + "\n")
    persona = tmp_path / "voter.md"
    persona.write_text(textwrap.dedent(f"""
        ---
        role: VOTER
        description: test voter
        intended_backends: [codex-cli]
        ---

        # System prompt

        {SYSTEM}
        CHOICE: <label>

        # User prompt template

        Question: <question text>
    """).strip() + "\n")
    prompt = tmp_path / "prompt.txt"
    prompt.write_text(USER)
    return cfg, persona, prompt, tmp_path / "out.verdict"


def _run(seat_id, cfg, persona, prompt, out, **kw):
    rc = dispatch(seat_id, cfg, persona, prompt, out, **kw)
    return rc, out.read_text() if out.exists() else None


# ---- blinded nat seat -------------------------------------------------------

NAT_BLIND = "- {id: nm, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}"


def test_blind_nat_seat_writes_choice_and_rationale(tmp_path):
    files = _files(tmp_path, NAT_BLIND)
    reply = "thinking...\nCHOICE: Option B\nRATIONALE: smaller blast radius.\n"
    with patch("panel.dispatch._invoke_nat", return_value=reply):
        rc, text = _run("nm", *files)
    assert rc == 0
    assert text == "CHOICE: Option B\nRATIONALE: smaller blast radius.\n"


def test_blind_nat_seat_without_choice_is_error(tmp_path):
    files = _files(tmp_path, NAT_BLIND)
    with patch("panel.dispatch._invoke_nat", return_value="VERDICT: HOLD\nRATIONALE: x\n"):
        rc, text = _run("nm", *files)
    assert rc == 0
    assert text == (
        "VERDICT: ERROR\nRATIONALE: panelist response missing CHOICE field\n"
        "ALTERNATIVE: n/a\n"
    )


# ---- codex-cli --------------------------------------------------------------

FAKE_CODEX = r"""#!/bin/bash
# Fake codex: record argv and stdin, then answer per $FAKE_MODE.
printf '%s\n' "$@" > "$FAKE_DIR/argv"
cat > "$FAKE_DIR/stdin"
out=""; cwdir=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -C) cwdir="$2"; shift ;;
  esac
  shift
done
printf '%s\n' "$cwdir" > "$FAKE_DIR/cdir"
case "$FAKE_MODE" in
  fail) echo "noise" >&2; echo "boom" >&2; exit 3 ;;
  slow) sleep 5 ;;
esac
printf 'CHOICE: Option B\nRATIONALE: codex says B.\n' > "$out"
"""


@pytest.fixture
def fake_codex(tmp_path, monkeypatch):
    d = tmp_path / "fake"
    d.mkdir()
    exe = d / "codex"
    exe.write_text(FAKE_CODEX)
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setenv("CLAUDE_PANEL_CODEX_BIN", str(exe))
    monkeypatch.setenv("FAKE_DIR", str(d))
    monkeypatch.setenv("FAKE_MODE", "ok")
    return d


CODEX_SEAT = ("- {id: cx, role: VOTER, enabled: true, backend: codex-cli, "
              "model: gpt-test, reasoning_effort: medium, blind: true, timeout_seconds: 1}")


def test_codex_seat_runs_codex_read_only_and_ephemeral(tmp_path, fake_codex):
    files = _files(tmp_path, CODEX_SEAT)
    rc, text = _run("cx", *files)
    assert rc == 0
    assert text == "CHOICE: Option B\nRATIONALE: codex says B.\n"
    argv = (fake_codex / "argv").read_text().splitlines()
    assert argv[:7] == ["exec", "--ephemeral", "--ignore-user-config", "--ignore-rules",
                        "--skip-git-repo-check", "-s", "read-only"]
    assert argv[argv.index("-m") + 1] == "gpt-test"
    assert argv[argv.index("-c") + 1] == 'model_reasoning_effort="medium"'
    assert argv[-1] == "-"
    stdin = (fake_codex / "stdin").read_text()
    assert "SYSTEM-PROMPT-MARKER" in stdin and "USER-PROMPT-MARKER" in stdin
    # codex worked in a throwaway empty dir, removed afterwards
    cdir = Path((fake_codex / "cdir").read_text().strip())
    assert cdir != Path.cwd() and cdir.name.startswith("panel-codex-")
    assert not cdir.exists()


def test_codex_nonzero_exit_is_error_with_last_stderr_line(tmp_path, fake_codex, monkeypatch):
    monkeypatch.setenv("FAKE_MODE", "fail")
    rc, text = _run("cx", *_files(tmp_path, CODEX_SEAT))
    assert rc == 0
    assert text == (
        "VERDICT: ERROR\nRATIONALE: panelist invocation failed: codex exited 3: boom\n"
        "ALTERNATIVE: n/a\n"
    )


def test_codex_timeout_is_error(tmp_path, fake_codex, monkeypatch):
    monkeypatch.setenv("FAKE_MODE", "slow")
    rc, text = _run("cx", *_files(tmp_path, CODEX_SEAT))
    assert rc == 0
    assert text == (
        "VERDICT: ERROR\nRATIONALE: panelist invocation failed: codex timed out after 1s\n"
        "ALTERNATIVE: n/a\n"
    )


# ---- http-classifier ----------------------------------------------------------

CLASSIFIER_SEAT = "- {id: oj, role: VOTER, enabled: true, backend: http-classifier, model: j-1, blind: true}"


def _question(tmp_path):
    q = tmp_path / "question.json"
    q.write_text(json.dumps({
        "question": "Which store?",
        "options": [{"label": "Alpha (Recommended)", "description": "a"},
                    {"label": "Beta", "description": "b"}],
        "recommended_label": "Alpha (Recommended)",
        "reasoning": "secret reasoning",
    }))
    return q


def test_classifier_seat_votes_for_the_most_probable_option(tmp_path, monkeypatch):
    import panel.veto as veto_mod
    sent = {}

    def fake_post(url, body, api_key, timeout):
        sent.update(url=url, body=body)
        return {"model": "j-1", "answers": {"best_option": {
            "probabilities": {"Alpha": 0.2, "Beta": 0.8}}}}

    monkeypatch.setattr(veto_mod, "_post_classifier", fake_post)
    monkeypatch.setenv("CLAUDE_PANEL_VETO_ENDPOINT", "https://classifier.example.com")
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    rc, text = _run("oj", *_files(tmp_path, CLASSIFIER_SEAT), question_file=_question(tmp_path))
    assert rc == 0
    assert text == "CHOICE: Beta\nRATIONALE: P=0.80 for this option; runner-up Alpha P=0.20\n"
    assert sent["url"] == "https://classifier.example.com/v1/classify"
    assert sent["body"]["model"] == "j-1"
    assert "secret reasoning" not in json.dumps(sent["body"])
    assert "Recommended" not in json.dumps(sent["body"])


def test_classifier_seat_error_becomes_error_verdict(tmp_path, monkeypatch):
    monkeypatch.delenv("CLAUDE_PANEL_VETO_ENDPOINT", raising=False)
    rc, text = _run("oj", *_files(tmp_path, CLASSIFIER_SEAT), question_file=_question(tmp_path))
    assert rc == 0
    assert text == (
        "VERDICT: ERROR\nRATIONALE: panelist invocation failed: no_endpoint: "
        "set veto.base_url or $CLAUDE_PANEL_VETO_ENDPOINT\nALTERNATIVE: n/a\n"
    )


def test_classifier_seat_uses_the_veto_blocks_endpoint_and_path(tmp_path, monkeypatch):
    import panel.veto as veto_mod
    sent = {}

    def fake_post(url, body, api_key, timeout):
        sent.update(url=url, body=body)
        return {"model": "j-1", "answers": {"best_option": {
            "probabilities": {"Alpha": 0.9, "Beta": 0.1}}}}

    monkeypatch.setattr(veto_mod, "_post_classifier", fake_post)
    monkeypatch.delenv("CLAUDE_PANEL_VETO_ENDPOINT", raising=False)
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    cfg, persona, prompt, out = _files(tmp_path, CLASSIFIER_SEAT)
    cfg.write_text(cfg.read_text() + textwrap.dedent("""
        veto:
          base_url: https://classifier.example.com/gateway
          path: /api/v2/score
    """))
    rc, text = _run("oj", cfg, persona, prompt, out, question_file=_question(tmp_path))
    assert rc == 0
    assert text.startswith("CHOICE: Alpha\n")
    assert sent["url"] == "https://classifier.example.com/gateway/api/v2/score"
    assert sent["body"]["model"] == "j-1"


def test_classifier_seat_without_question_file_is_a_caller_bug(tmp_path):
    rc, text = _run("oj", *_files(tmp_path, CLASSIFIER_SEAT))
    assert rc == 1
    assert text is None
