"""Panel v2 aggregation: resolve blinded choices to labels, short summaries.

Seen in the first real e2e run (2026-12-01): Nemotron answered
'CHOICE: <recommended label> - <its description>', which the exact-match
mapping scored as an OVERTURN against the option it had picked, turning a
2-1 hold into a HARD-DISSENT.
"""
import json
import textwrap

from panel.aggregate import aggregate
from panel.severity import ParsedVerdict, decide

REC = "Add them to the decisions.jsonl row (Recommended)"
OPTIONS = [
    {"label": REC, "description": "One record per decision already exists."},
    {"label": "Keep them only in run.json", "description": "Deleted at cleanup."},
    {"label": "New metrics file", "description": "A separate jsonl."},
]


def _setup(tmp_path, verdicts: dict[str, str]):
    cfg = tmp_path / "config.yml"
    seats = "\n".join(
        f"  - {{id: {pid}, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}}"
        for pid in verdicts)
    cfg.write_text("version: 1\npanelists:\n" + seats + "\n" + textwrap.dedent("""
        failure_mode:
          quorum: 2
    """))
    work = tmp_path / "work"
    work.mkdir()
    for pid, text in verdicts.items():
        (work / f"{pid}.verdict").write_text(text)
    q = tmp_path / "q.json"
    q.write_text(json.dumps({"question": "[reversible] Where?", "options": OPTIONS,
                             "recommended_label": REC, "reasoning": "r"}))
    return str(cfg), str(work), str(q)


def test_choice_with_the_description_appended_is_the_recommended_option(tmp_path):
    cfg, work, q = _setup(tmp_path, {
        "codex": "CHOICE: Add them to the decisions.jsonl row\nRATIONALE: joins.\n",
        "nemotron": ("CHOICE: Add them to the decisions.jsonl row - One record per "
                     "decision already exists.\nRATIONALE: atomic.\n"),
        "classifier": "CHOICE: New metrics file\nRATIONALE: P=0.49.\n",
    })
    d = json.loads(aggregate(cfg, work, REC, question_file=q))
    by_id = {p["id"]: p for p in d["panelists"]}
    assert by_id["nemotron"]["verdict"] == "HOLD"
    assert d["verdict"] == "SOFT-DISSENT"


def test_dissent_alternative_is_resolved_to_the_bare_label(tmp_path):
    cfg, work, q = _setup(tmp_path, {
        "codex": "CHOICE: Keep them only in run.json - Deleted at cleanup.\nRATIONALE: x.\n",
        "nemotron": "CHOICE: Add them to the decisions.jsonl row\nRATIONALE: y.\n",
        "classifier": "CHOICE: Add them to the decisions.jsonl row\nRATIONALE: z.\n",
    })
    d = json.loads(aggregate(cfg, work, REC, question_file=q))
    by_id = {p["id"]: p for p in d["panelists"]}
    assert by_id["codex"]["verdict"] == "OVERTURN"
    assert by_id["codex"]["alternative"] == "Keep them only in run.json"


def test_choice_matching_no_option_is_an_error(tmp_path):
    cfg, work, q = _setup(tmp_path, {
        "codex": "CHOICE: Something else entirely\nRATIONALE: x.\n",
        "nemotron": "CHOICE: Add them to the decisions.jsonl row\nRATIONALE: y.\n",
        "classifier": "CHOICE: Add them to the decisions.jsonl row\nRATIONALE: z.\n",
    })
    d = json.loads(aggregate(cfg, work, REC, question_file=q))
    assert d["verdict"] == "HOLD"
    assert [p["id"] for p in d["panelists"]] == ["nemotron", "classifier"]


def test_dissent_summary_counts_holds_and_names_dissenting_seats(tmp_path):
    from panel.config import load_config
    cfg_path = tmp_path / "c.yml"
    cfg_path.write_text(textwrap.dedent("""
        version: 1
        panelists:
          - {id: codex, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}
          - {id: classifier, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}
          - {id: nemotron, role: VOTER, enabled: true, backend: nat-nim, model: m, blind: true}
        failure_mode:
          quorum: 1
    """))
    d = decide(load_config(cfg_path), [
        ParsedVerdict("codex", "VOTER", "HOLD", "Joins latency to verdicts. More text.", "n/a"),
        ParsedVerdict("classifier", "VOTER", "OVERTURN",
                      "P=0.49 for this option. Runner-up P=0.40.", "New metrics file"),
        ParsedVerdict("nemotron", "VOTER", "ERROR", "panelist timed out after 45s", "n/a"),
    ])
    assert d.summary == ("**Panel review:** 1 of 2 hold. "
                         "classifier → New metrics file: P=0.49 for this option.")
