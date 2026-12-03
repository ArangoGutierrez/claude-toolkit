"""CLI tests for `panel veto-score`.

Contract, mirroring `panel dispatch`:
- exit 0 when the signal was written, or when the veto is disabled;
- exit 1 only when a caller-supplied path is invalid;
- any stale signal at --output is removed first, so a failed run can
  never leave the previous question's signal behind for aggregate.
The endpoint is replaced at the single seam (_post_classifier).
"""
from __future__ import annotations

import json
import os
import textwrap

import pytest

from panel import veto as veto_mod
from panel.cli import main

PANEL = """
version: 1
panelists:
  - id: da
    role: DA
    enabled: true
    backend: nat-nim
    model: test-model
"""

VETO_ON = """
veto:
  enabled: true
  mode: shadow
  base_url: https://classifier.example.test/gateway
  model: example-classifier
"""


def _config(tmp_path, veto: str) -> str:
    p = tmp_path / "config.yml"
    p.write_text(textwrap.dedent(PANEL).strip() + "\n" + textwrap.dedent(veto))
    return str(p)


def _question(tmp_path, recommended: str = "NATS") -> str:
    """Build the payload the way SKILL.md does: reasoning IS the recommended
    option's description, so the description text is not a secret; what must
    never reach the endpoint is WHICH option was recommended."""
    descriptions = {"NATS": "already deployed", "Kafka": "durable log"}
    options = [
        {"label": f"{name} (Recommended)" if name == recommended else name,
         "description": desc}
        for name, desc in descriptions.items()
    ]
    p = tmp_path / f"q-{recommended}.json"
    p.write_text(json.dumps({
        "question": "Which queue should the ingest path use?",
        "options": options,
        "recommended_label": f"{recommended} (Recommended)",
        "reasoning": descriptions[recommended],
    }))
    return str(p)


@pytest.fixture
def seam(monkeypatch):
    bodies: list[dict] = []

    def fake(url, body, api_key, timeout):
        bodies.append(body)
        return {"model": "example-classifier", "answers": {"best_option": {
            "probabilities": {"NATS": 0.3, "Kafka": 0.7}}}}

    monkeypatch.setattr(veto_mod, "_post_classifier", fake)
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.delenv("CLAUDE_PANEL_VETO_ENDPOINT", raising=False)
    return bodies


def test_disabled_veto_writes_nothing_and_clears_a_stale_signal(tmp_path, seam):
    out = tmp_path / "veto.signal"
    out.write_text('{"status":"ok","probabilities":{"NATS":0.0,"Kafka":1.0}}')
    rc = main(["veto-score", "--config", _config(tmp_path, ""),
               "--question-file", _question(tmp_path), "--output", str(out)])
    assert rc == 0
    assert not out.exists()
    assert seam == []


def test_enabled_veto_writes_an_owner_only_ok_signal(tmp_path, seam):
    out = tmp_path / "veto.signal"
    rc = main(["veto-score", "--config", _config(tmp_path, VETO_ON),
               "--question-file", _question(tmp_path), "--output", str(out)])
    assert rc == 0
    sig = json.loads(out.read_text())
    assert sig["status"] == "ok"
    assert sig["probabilities"] == {"NATS": 0.3, "Kafka": 0.7}
    assert (os.stat(out).st_mode & 0o777) == 0o600


def test_the_request_does_not_depend_on_which_option_was_recommended(tmp_path, seam):
    cfg = _config(tmp_path, VETO_ON)
    for rec in ("NATS", "Kafka"):
        main(["veto-score", "--config", cfg,
              "--question-file", _question(tmp_path, rec),
              "--output", str(tmp_path / "veto.signal")])
    assert seam[0] == seam[1]
    assert "Recommended" not in json.dumps(seam[0])


def test_endpoint_failure_still_exits_zero_with_an_error_signal(tmp_path, monkeypatch):
    def boom(*a, **k):
        raise TimeoutError("read timed out")

    monkeypatch.setattr(veto_mod, "_post_classifier", boom)
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    out = tmp_path / "veto.signal"
    rc = main(["veto-score", "--config", _config(tmp_path, VETO_ON),
               "--question-file", _question(tmp_path), "--output", str(out)])
    assert rc == 0
    assert json.loads(out.read_text())["error_code"] == "timeout"


def test_missing_question_file_exits_one(tmp_path, seam):
    rc = main(["veto-score", "--config", _config(tmp_path, VETO_ON),
               "--question-file", str(tmp_path / "absent.json"),
               "--output", str(tmp_path / "veto.signal")])
    assert rc == 1


def test_lint_config_reports_the_veto_state(tmp_path, capsys, monkeypatch):
    # The env override would replace the config's endpoint in the output.
    monkeypatch.delenv("CLAUDE_PANEL_VETO_ENDPOINT", raising=False)
    rc = main(["lint-config", "--config", _config(tmp_path, VETO_ON)])
    out = capsys.readouterr().out
    assert rc == 0
    assert "veto: enabled (shadow), model=example-classifier, endpoint=https://classifier.example.test" in out
    # Only scheme and host are printed; the path can carry routing detail.
    assert "/gateway" not in out
