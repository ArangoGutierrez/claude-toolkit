"""A seat that keeps failing must be named, not absorbed by the quorum.

With quorum 2 of 3 the two healthy seats decide and the failed one leaves the
directive entirely, so a seat can be dead for days with nothing on screen.
aggregate() records which seats errored and, once a seat has errored in each
of its last 5 decisions, says so in the summary.
Real aggregate() runs over verdict files; no mocks, no network.
"""
import json

import pytest

from panel.aggregate import aggregate

LABEL = "Alpha (Recommended)"
TIMEOUT = "VERDICT: ERROR\nRATIONALE: panelist invocation failed: timeout: no answer in 15s\nALTERNATIVE: n/a\n"
HOLD = "CHOICE: Alpha\nRATIONALE: Alpha is simpler.\n"
OVER = "CHOICE: Beta\nRATIONALE: Beta is safer.\n"
NOTE = ("Dead seat: classifier errored in each of its last 5 decisions "
        "(timeout: no answer in 15s).")


def _config(tmp_path, source=None):
    seats = "".join(
        f"  - {{id: {i}, role: VOTER, enabled: true, backend: codex-cli, model: m, blind: true}}\n"
        for i in ("codex", "nemotron", "classifier"))
    p = tmp_path / f"config-{source}.yml"
    p.write_text("version: 1\npanelists:\n" + seats + "failure_mode:\n  quorum: 2\n"
                 + (f"telemetry:\n  source: {source}\n" if source else ""))
    return p


def _decide(tmp_path, classifier=TIMEOUT, codex=HOLD, nemotron=HOLD, source=None):
    v = tmp_path / "verdicts"
    v.mkdir(exist_ok=True)
    for seat, text in (("codex", codex), ("nemotron", nemotron), ("classifier", classifier)):
        (v / f"{seat}.verdict").write_text(text)
    return json.loads(aggregate(str(_config(tmp_path, source)), str(v), LABEL))


def _rows(log):
    return [json.loads(line) for line in log.read_text().splitlines()]


def test_a_row_names_the_seats_that_errored(tmp_path, decisions_log):
    _decide(tmp_path)
    _decide(tmp_path, classifier=HOLD)
    rows = _rows(decisions_log)
    assert [r["errored"] for r in rows] == [["classifier"], []]
    # Errors stay out of `panelists`, which the dissent rate counts as votes.
    assert [p["id"] for p in rows[0]["panelists"]] == ["codex", "nemotron"]


def test_the_fifth_error_in_a_row_is_reported_and_the_fourth_is_not(tmp_path):
    summaries = [_decide(tmp_path)["summary"] for _ in range(5)]
    assert [NOTE in s for s in summaries] == [False] * 4 + [True]
    assert summaries[4] == f"2 of 2 hold (codex, nemotron). Alpha is simpler. {NOTE}"


def test_one_answer_starts_the_count_again(tmp_path):
    for verdict in [TIMEOUT] * 4 + [HOLD] + [TIMEOUT] * 3:
        _decide(tmp_path, classifier=verdict)
    assert "Dead seat" not in _decide(tmp_path)["summary"]
    assert NOTE in _decide(tmp_path)["summary"]


def test_a_seat_that_answers_now_is_not_dead(tmp_path):
    for _ in range(6):
        _decide(tmp_path)
    assert "Dead seat" not in _decide(tmp_path, classifier=HOLD)["summary"]


def test_the_note_also_follows_a_dissent_and_a_panel_below_quorum(tmp_path):
    for _ in range(4):
        _decide(tmp_path)
    assert _decide(tmp_path, codex=OVER)["summary"].endswith(NOTE)
    below = _decide(tmp_path, codex=TIMEOUT)
    assert below["verdict"] == "ERROR"
    assert below["summary"].endswith(NOTE)  # codex failed once: not dead


def test_errors_below_quorum_count_towards_the_five(tmp_path):
    """Those rows list the failed seat in `panelists` with verdict ERROR."""
    for _ in range(4):
        _decide(tmp_path, codex=TIMEOUT)
    assert NOTE in _decide(tmp_path)["summary"]


def test_rows_from_another_source_or_an_older_version_do_not_count(tmp_path, decisions_log):
    for _ in range(4):
        _decide(tmp_path, source="other-panel")
    with decisions_log.open("a") as f:
        # an older version's row: the failed seat is absent and nothing says why
        f.write(json.dumps({"event": "decision", "panelists": [
            {"id": "codex", "role": "VOTER", "verdict": "HOLD"}]}) + "\n")
        f.write("[1]\nnot json\n")
    assert "Dead seat" not in _decide(tmp_path)["summary"]


@pytest.mark.parametrize("rationale, shown", [
    ("panelist invocation failed: http_error: status 404. Body follows", "http_error: status 404"),
    ("x" * 300, "x" * 120),
])
def test_the_error_is_one_short_clause(tmp_path, rationale, shown):
    text = f"VERDICT: ERROR\nRATIONALE: {rationale}\nALTERNATIVE: n/a\n"
    for _ in range(4):
        _decide(tmp_path, classifier=text)
    assert f"last 5 decisions ({shown})." in _decide(tmp_path, classifier=text)["summary"]
