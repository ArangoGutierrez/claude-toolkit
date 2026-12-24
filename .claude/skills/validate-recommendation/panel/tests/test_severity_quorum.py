"""failure_mode.quorum: decide on the valid votes when enough of them arrived.

At N=3 the `auto` failure mode is strict, so one failed voter turns the
whole panel into ERROR. With quorum set, a panel that still has `quorum`
valid votes decides on them, and the dissent threshold stays a majority of
the ENABLED count, so a 1-1 split among two survivors is a soft dissent,
not a hard one.
"""
import textwrap

from panel.severity import ParsedVerdict, decide


def _cfg(tmp_path, quorum_line: str):
    from panel.config import load_config
    p = tmp_path / "config.yml"
    p.write_text(textwrap.dedent(f"""
        version: 1
        panelists:
          - {{id: a, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}}
          - {{id: b, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}}
          - {{id: c, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}}
        failure_mode:
          on_panelist_error: auto
          {quorum_line}
    """).strip() + "\n")
    return load_config(p)


def _v(pid, verdict, alt="n/a", rationale="because"):
    return ParsedVerdict(id=pid, role="VOTER", verdict=verdict,
                         rationale=rationale, alternative=alt)


def _err(pid):
    return _v(pid, "ERROR", rationale="panelist timed out after 60s (run budget)")


def test_two_holds_and_one_error_hold_with_quorum(tmp_path):
    d = decide(_cfg(tmp_path, "quorum: 2"), [_err("a"), _v("b", "HOLD"), _v("c", "HOLD")])
    assert d.verdict == "HOLD"


def test_split_survivors_are_a_soft_dissent(tmp_path):
    d = decide(_cfg(tmp_path, "quorum: 2"),
               [_err("a"), _v("b", "HOLD"), _v("c", "OVERTURN", alt="Option B")])
    assert d.verdict == "SOFT-DISSENT"


def test_two_overturns_and_one_error_are_a_hard_dissent(tmp_path):
    d = decide(_cfg(tmp_path, "quorum: 2"),
               [_err("a"), _v("b", "OVERTURN", alt="Option B"),
                _v("c", "OVERTURN", alt="Option B")])
    assert d.verdict == "HARD-DISSENT"


def test_below_quorum_is_an_error(tmp_path):
    d = decide(_cfg(tmp_path, "quorum: 2"), [_err("a"), _err("b"), _v("c", "HOLD")])
    assert d.verdict == "ERROR"


def test_no_quorum_keeps_strict_behaviour_at_three(tmp_path):
    """Regression guard: without quorum the old strict@N=3 rule still applies."""
    d = decide(_cfg(tmp_path, ""), [_err("a"), _v("b", "HOLD"), _v("c", "HOLD")])
    assert d.verdict == "ERROR"
