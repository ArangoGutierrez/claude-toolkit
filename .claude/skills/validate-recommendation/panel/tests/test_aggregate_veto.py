"""aggregate() wiring for the veto signal.

No mocks: real config.yml, real verdict files, a real veto.signal in the
verdicts directory, and the real decisions.jsonl row (redirected by the
autouse conftest fixture).
"""
from __future__ import annotations

import json
import textwrap

import pytest

from panel.aggregate import aggregate
from panel.veto import question_digest

PANEL = """
version: 1
panelists:
  - id: da-test
    role: DA
    enabled: true
    backend: nat-nim
    model: test-model
"""


def _setup(tmp_path, veto_yaml: str, probs: dict | None):
    cfg = tmp_path / "config.yml"
    cfg.write_text(textwrap.dedent(PANEL).strip() + "\n" + textwrap.dedent(veto_yaml))
    work = tmp_path / "work"
    work.mkdir()
    (work / "da-test.verdict").write_text(
        "VERDICT: HOLD\nRATIONALE: Fits the constraints.\nALTERNATIVE: n/a\n"
    )
    if probs is not None:
        (work / "veto.signal").write_text(json.dumps(
            {"status": "ok", "model": "example-classifier", "probabilities": probs,
             "latency_ms": 7}))
    return str(cfg), str(work)


def _veto(mode: str) -> str:
    return f"""
        veto:
          enabled: true
          mode: {mode}
          base_url: https://classifier.example.test/gateway
          model: example-classifier
    """


def _last_row(path):
    return json.loads(path.read_text().splitlines()[-1])


DISAGREE = {"Option A": 0.05, "Option B": 0.95}


def test_enforce_downgrades_the_hold_and_records_it(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, _veto("enforce"), DISAGREE)
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)"))
    assert out["verdict"] == "SOFT-DISSENT"
    assert out["summary"].startswith(
        "**Panel review:** Veto model example-classifier (blinded) prefers Option B")
    row = _last_row(decisions_log)
    assert row["verdict"] == "SOFT-DISSENT"
    assert row["veto"]["applied"] is True


def test_shadow_keeps_the_hold_and_records_what_it_would_do(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, _veto("shadow"), DISAGREE)
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)"))
    assert out["verdict"] == "HOLD"
    row = _last_row(decisions_log)
    assert row["veto"]["would_veto"] is True
    assert row["veto"]["applied"] is False
    assert row["veto"]["p_recommended"] == 0.05


def test_disabled_veto_ignores_a_signal_and_adds_no_telemetry_key(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, "", DISAGREE)
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)"))
    assert out["verdict"] == "HOLD"
    assert "veto" not in _last_row(decisions_log)


def test_enabled_veto_without_a_signal_file_is_recorded_as_absent(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, _veto("enforce"), None)
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)"))
    assert out["verdict"] == "HOLD"
    assert _last_row(decisions_log)["veto"] == {"status": "absent", "mode": "enforce"}


def test_the_directive_json_shape_is_pinned(tmp_path):
    # SKILL.md parses the directive with jq; the veto must not add keys to it.
    # The stakes policy adds exactly three: stakes, stakes_reason, action.
    cfg, work = _setup(tmp_path, _veto("enforce"), DISAGREE)
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)"))
    assert set(out) == {"verdict", "summary", "rationale_gate_passed", "panelists",
                        "stakes", "stakes_reason", "action"}


def _question_file(tmp_path, question, labels):
    p = tmp_path / "q.json"
    p.write_text(json.dumps({
        "question": question,
        "options": [{"label": lab, "description": ""} for lab in labels],
        "recommended_label": labels[0], "reasoning": "",
    }))
    return str(p)


def test_explicit_signal_path_is_read_and_then_consumed(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, _veto("enforce"), None)
    sig = tmp_path / "work" / "veto-q1.signal"
    sig.write_text(json.dumps({"status": "ok", "model": "example-classifier",
                               "probabilities": DISAGREE}))
    out = json.loads(aggregate(cfg, work, "Option A (Recommended)", veto_signal=str(sig)))
    assert out["verdict"] == "SOFT-DISSENT"
    # Consumed: a later question in this session can never read it again.
    assert not sig.exists()


def test_signal_from_another_question_with_the_same_labels_is_stale(tmp_path, decisions_log):
    cfg, work = _setup(tmp_path, _veto("enforce"), None)
    sig = tmp_path / "work" / "veto.signal"
    sig.write_text(json.dumps({
        "status": "ok", "model": "example-classifier",
        "probabilities": {"Yes": 0.05, "No": 0.95},
        "question_digest": question_digest("Ship it on Friday?", ["Yes", "No"]),
    }))
    qfile = _question_file(tmp_path, "Enable the cache by default?",
                           ["Yes (Recommended)", "No"])
    out = json.loads(aggregate(cfg, work, "Yes (Recommended)", question_file=qfile))
    assert out["verdict"] == "HOLD"
    assert _last_row(decisions_log)["veto"]["status"] == "stale_signal"


def test_trace_line_names_the_veto_outcome(tmp_path, monkeypatch):
    log = tmp_path / "trace.log"
    monkeypatch.setenv("CLAUDE_PANEL_TRACE_LOG", str(log))
    cfg, work = _setup(tmp_path, _veto("enforce"), DISAGREE)
    aggregate(cfg, work, "Option A (Recommended)")
    assert "veto=ok/applied" in log.read_text()
