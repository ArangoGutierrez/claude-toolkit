"""Config contract for panel v2: external voter backends, quorum, run budget.

v2 seats are external models that vote blinded on merits: codex-cli (a
local `codex exec` subprocess), nat-nim (Nemotron), and http-classifier
(an endpoint returning one probability per option, scored as a voter). The
run budget bounds the whole fan-out; quorum says how many valid votes a decision needs.
"""
import textwrap

import pytest


def _write_yaml(tmp_path, content):
    p = tmp_path / "config.yml"
    p.write_text(textwrap.dedent(content).strip() + "\n")
    return p


def _three_seats(extra: str = "") -> str:
    return """
        version: 1
        panelists:
          - {id: cx, role: VOTER, enabled: true, backend: codex-cli, model: gpt-x, blind: true}
          - {id: nm, role: VOTER, enabled: true, backend: nat-nim, model: m-1, blind: true}
          - {id: oj, role: VOTER, enabled: true, backend: http-classifier, model: j-1, blind: true}
    """ + extra


def test_codex_cli_seat_loads_with_default_reasoning_effort(tmp_path):
    from panel.config import load_config
    cfg = load_config(_write_yaml(tmp_path, _three_seats()))
    cx = cfg.panelists[0]
    assert (cx.backend, cx.model, cx.blind) == ("codex-cli", "gpt-x", True)
    assert cx.reasoning_effort == "low"


def test_codex_cli_requires_a_model(tmp_path):
    from panel.config import load_config, ConfigError
    cfg = _write_yaml(tmp_path, """
        version: 1
        panelists:
          - {id: cx, role: VOTER, enabled: true, backend: codex-cli, blind: true}
    """)
    with pytest.raises(ConfigError) as exc:
        load_config(cfg)
    assert str(exc.value) == "config: panelists[0].model is required for backend 'codex-cli'"


def test_reasoning_effort_outside_the_codex_levels_is_rejected(tmp_path):
    from panel.config import load_config, ConfigError
    cfg = _write_yaml(tmp_path, """
        version: 1
        panelists:
          - {id: cx, role: VOTER, enabled: true, backend: codex-cli, model: g, blind: true, reasoning_effort: turbo}
    """)
    with pytest.raises(ConfigError) as exc:
        load_config(cfg)
    assert str(exc.value) == (
        "config: panelists[0].reasoning_effort must be one of "
        "['high', 'low', 'max', 'medium', 'ultra', 'xhigh'], got 'turbo'"
    )


def test_http_classifier_seat_must_be_blind(tmp_path):
    from panel.config import load_config, ConfigError
    cfg = _write_yaml(tmp_path, """
        version: 1
        panelists:
          - {id: oj, role: VOTER, enabled: true, backend: http-classifier, model: j-1}
    """)
    with pytest.raises(ConfigError) as exc:
        load_config(cfg)
    assert str(exc.value) == (
        "config: panelists[0] (id 'oj') uses backend 'http-classifier', which "
        "only answers blinded; set blind: true"
    )


def test_blind_nat_seat_is_accepted(tmp_path):
    """v2 contract: dispatch.py now has a CHOICE path, so a blinded nat-* seat
    is a working voter, not a dead one."""
    from panel.config import load_config
    cfg = load_config(_write_yaml(tmp_path, _three_seats()))
    assert cfg.panelists[1].backend == "nat-nim"
    assert cfg.panelists[1].blind is True


def test_quorum_defaults_to_none_and_parses(tmp_path):
    from panel.config import load_config
    assert load_config(_write_yaml(tmp_path, _three_seats())).failure_mode.quorum is None
    cfg = load_config(_write_yaml(tmp_path, _three_seats("""
        failure_mode:
          quorum: 2
    """)))
    assert cfg.failure_mode.quorum == 2


@pytest.mark.parametrize("bad", [0, 4])
def test_quorum_outside_the_enabled_count_is_rejected(tmp_path, bad):
    from panel.config import load_config, ConfigError
    cfg = _write_yaml(tmp_path, _three_seats(f"""
        failure_mode:
          quorum: {bad}
    """))
    with pytest.raises(ConfigError) as exc:
        load_config(cfg)
    assert str(exc.value) == (
        f"failure_mode.quorum must be in [1, 3] (the enabled-panelist count), got {bad}"
    )


def test_run_budget_defaults_to_60_and_parses(tmp_path):
    from panel.config import load_config
    assert load_config(_write_yaml(tmp_path, _three_seats())).run.budget_seconds == 60
    cfg = load_config(_write_yaml(tmp_path, _three_seats("""
        run:
          budget_seconds: 45
    """)))
    assert cfg.run.budget_seconds == 45


@pytest.mark.parametrize("bad", [0, 601])
def test_run_budget_out_of_range_is_rejected(tmp_path, bad):
    from panel.config import load_config, ConfigError
    cfg = _write_yaml(tmp_path, _three_seats(f"""
        run:
          budget_seconds: {bad}
    """))
    with pytest.raises(ConfigError) as exc:
        load_config(cfg)
    assert str(exc.value) == f"run.budget_seconds must be in (0, 600], got {bad}"
