"""N-panelist aggregator emitting JSON directives.

Reads ~/.claude/panel/config.yml, finds enabled panelists, reads
<verdicts-dir>/<id>.verdict for each, calls severity.decide(), serializes
the Directive to single-line JSON, prints to stdout.

The text-output 2-panelist Phase 2 version is gone — SKILL.md is being
rewritten in Phase 3c Task 4 to parse JSON via jq.
"""
from __future__ import annotations
import json
import os
import sys
from dataclasses import asdict
from pathlib import Path

from panel.config import load_config
from panel.prompt import strip_marker
from panel.health import dead_seat_note
from panel.severity import decide, errored, ParsedVerdict
from panel.verdict import parse_verdict_file
from panel.trace import log_verdict
from panel.telemetry import append_decision, session_id
from panel.veto import SIGNAL_FILENAME, apply_veto, question_digest_from_payload, read_signal
from panel.stakes import Stakes, action as stakes_action, classify


def aggregate(
    config_path: str,
    verdicts_dir: str,
    recommended_label: str,
    question_id: str | None = None,
    veto_signal: str | None = None,
    question_file: str | None = None,
    action_override: str | None = None,
    session: str | None = None,
) -> str:
    """Build the JSON directive from per-panelist verdict files.

    Returns a single-line JSON string (no trailing newline). Caller is
    responsible for printing it.

    Missing verdict files for enabled panelists are not fatal — the
    aggregator synthesizes an ERROR panelist row and lets severity.decide()
    handle it via the failure mode.

    `question_id` is an optional canonical identifier threaded into the
    decisions.jsonl telemetry row so a future user_pick/label event can
    join to it; it is null when the caller does not supply one.

    `veto_signal` is this question's signal file (default:
    <verdicts_dir>/veto.signal); it is deleted after it is read. When
    `question_file` (the build-prompt payload) is given, a signal scored
    for a different question is ignored as stale.

    `session` names the session for telemetry when the environment does not
    (`panel advise` runs detached and knows it only from the hook input).
    """
    cfg = load_config(config_path)
    enabled = [p for p in cfg.panelists if p.enabled]

    verdicts_path = Path(verdicts_dir).expanduser()
    labels = _option_labels(question_file)
    parsed: list[ParsedVerdict] = []
    for p in enabled:
        f = verdicts_path / f"{p.id}.verdict"
        if not f.is_file():
            parsed.append(ParsedVerdict(
                id=p.id, role=p.role,
                verdict="ERROR",
                rationale=f"verdict file missing: {f}",
                alternative="n/a",
            ))
            continue
        v = parse_verdict_file(f)
        if p.blind:
            verdict, rationale, alternative = _map_blinded_choice(v, recommended_label, labels)
        else:
            verdict, rationale, alternative = v.verdict, v.rationale, v.alternative
        parsed.append(ParsedVerdict(
            id=p.id, role=p.role,
            verdict=verdict,
            rationale=rationale,
            alternative=alternative,
        ))

    directive = decide(cfg, parsed, cycle=None)
    # The veto runs after the vote and can only turn a HOLD into a
    # SOFT-DISSENT (enforce mode). Its signal is read only when enabled, so a
    # leftover file never acts on an operator who has not opted in.
    signal, expected = None, None
    if cfg.veto.enabled:
        signal_path = (Path(veto_signal).expanduser() if veto_signal
                       else verdicts_path / SIGNAL_FILENAME)
        signal = read_signal(signal_path)
        _consume(signal_path)
        if question_file:
            # an unreadable question matches no signal: unverifiable means stale
            expected = _question_digest(question_file) or "unverifiable"
    directive, veto_record = apply_veto(
        directive, signal, recommended_label, cfg.veto, expected_digest=expected,
    )
    failed = errored(parsed)
    _append_note(directive, failed, cfg)
    stakes = _question_stakes(question_file)
    act = action_override or stakes_action(
        directive.verdict, stakes.level, os.environ.get("CLAUDE_PANEL", "on"))
    # action and stakes go first: log_verdict keeps only 160 characters.
    log_verdict(directive.verdict,
                f"action={act} stakes={stakes.level} {_trace_line(directive, veto_record)}",
                session=session)
    _record_decision(cfg, directive, recommended_label, question_id, veto_record,
                     stakes=stakes, act=act, session=session,
                     digest=_question_digest(question_file),
                     failed=[p.id for p in failed])

    payload = _to_serializable_dict(directive)
    payload.update(stakes=stakes.level, stakes_reason=stakes.reason, action=act)
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":"))


def _append_note(directive, failed: list[ParsedVerdict], cfg) -> None:
    """Add the dead-seat note to the summary, which every reader shows."""
    try:
        note = dead_seat_note(failed, cfg.telemetry.jsonl, cfg.telemetry.source)
    except Exception as exc:  # noqa: BLE001 - a bad log must not break the directive
        print(f"panel: dead-seat check skipped ({exc})", file=sys.stderr)
        return
    if note:
        summary = directive.summary.rstrip()
        directive.summary = f"{summary}{'' if summary.endswith('.') else '.'} {note}"


def _option_labels(question_file: str | None) -> list[str]:
    """Marker-stripped option labels of the question, or [] if unreadable."""
    if not question_file:
        return []
    try:
        payload = json.loads(Path(question_file).expanduser().read_text(encoding="utf-8"))
        return [strip_marker(str(o["label"])) for o in payload["options"]]
    except Exception:  # noqa: BLE001 - fall back to exact-match mapping
        return []


_LABEL_TAIL_STARTS = (" ", "-", ":", "(", ",", ".", chr(8212), chr(8211))


def _resolve_choice(choice: str, labels: list[str]) -> str | None:
    """Map a CHOICE onto one option label.

    Models often copy the label and then its description ('<label> - <desc>'),
    so a choice that starts with a label followed by a separator resolves to
    that label; the longest such label wins. Without labels the choice is
    taken as is. None means it names no option.
    """
    if not labels:
        return choice
    folded = choice.casefold()
    for label in labels:
        if folded == label.casefold():
            return label
    prefixed = [label for label in labels
                if folded.startswith(label.casefold())
                and choice[len(label):len(label) + 1] in _LABEL_TAIL_STARTS]
    return max(prefixed, key=len) if prefixed else None


def _map_blinded_choice(v, recommended_label: str, labels: list[str] | None = None):
    """Translate a blinded panelist's CHOICE into the frozen verdict contract.

    A blinded panelist never saw which option was recommended, so it answers
    with the option it considers best. Agreement with the recommendation is
    HOLD; disagreement is OVERTURN naming that option as the alternative.
    Comparison is marker- and case-insensitive because the panelist was
    shown marker-stripped labels.
    """
    choice = strip_marker((v.choice or "").strip())
    if not choice:
        return "ERROR", (v.rationale or "blinded panelist emitted no CHOICE"), "n/a"
    resolved = _resolve_choice(choice, labels or [])
    if resolved is None:
        return "ERROR", f"blinded panelist chose no listed option: {choice[:80]}", "n/a"
    choice = resolved
    if choice.casefold() == strip_marker(recommended_label).casefold():
        return "HOLD", v.rationale, "n/a"
    return "OVERTURN", v.rationale, choice


def _record_decision(
    cfg, directive, recommended_label: str, question_id: str | None,
    veto_record: dict | None = None, stakes: Stakes | None = None,
    act: str | None = None, session: str | None = None, digest: str | None = None,
    failed: list[str] | None = None,
) -> None:
    """Append one decision row to decisions.jsonl. Best-effort.

    Wrapped so ANY failure (serialization, an unexpected directive shape,
    a bad telemetry path) is swallowed: telemetry must never break the
    stdout directive the skill parses. append_decision already swallows
    OSError internally; this guard covers everything above it.
    """
    try:
        record = {
            "event": "decision",
            "session": session or session_id(),
            "question_id": question_id,
            "question_digest": digest,
            "recommended_label": recommended_label,
            "verdict": directive.verdict,
            "rationale_gate_passed": directive.rationale_gate_passed,
            "panelists": [
                {"id": p.id, "role": p.role, "verdict": p.verdict}
                for p in directive.panelists
            ],
            "errored": failed or [],
        }
        if cfg.telemetry.source:
            record["source"] = cfg.telemetry.source
        if veto_record is not None:
            record["veto"] = veto_record
        if stakes is not None:
            record["stakes"] = stakes.level
            record["stakes_reason"] = stakes.reason
            record["action"] = act
        append_decision(record, cfg.telemetry.jsonl)
    except Exception as exc:  # noqa: BLE001 — telemetry is best-effort; never break the directive
        print(f"panel: telemetry write skipped ({exc})", file=sys.stderr)


def _to_serializable_dict(directive) -> dict:
    """Convert Directive to a dict with None-valued optional keys dropped."""
    raw = asdict(directive)
    # Drop optional fields when None — keeps the JSON shape clean per spec.
    if raw.get("re_brainstorm") is None:
        raw.pop("re_brainstorm", None)
    if raw.get("escalate_to_user") is None:
        raw.pop("escalate_to_user", None)
    return raw


def _trace_line(directive, veto_record: dict | None = None) -> str:
    """Format the trace log message for this aggregate call."""
    parts = []
    for p in directive.panelists:
        parts.append(f"{p.id}={p.verdict}")
    if veto_record is not None:
        status = veto_record.get("status", "unknown")
        if status == "error":
            status = f"error:{veto_record.get('error_code', 'unknown')}"
        elif veto_record.get("applied"):
            status += "/applied"
        elif veto_record.get("would_veto"):
            status += "/would"
        parts.append(f"veto={status}")
    return " ".join(parts) if parts else "no-panelists"


def _consume(path: Path) -> None:
    """Delete a signal once read, so no later question can pick it up."""
    try:
        path.unlink()
    except OSError:
        pass


def _question_digest(question_file: str | None) -> str | None:
    """Digest of the question being aggregated, or None if it is unreadable."""
    if not question_file:
        return None
    try:
        payload = json.loads(Path(question_file).expanduser().read_text(encoding="utf-8"))
        return question_digest_from_payload(payload)
    except Exception:  # noqa: BLE001 - veto and telemetry only; never break aggregate
        return None


def _question_stakes(question_file: str | None) -> Stakes:
    """Stakes of the question being aggregated. Anything unreadable is high:
    the policy must fail toward asking the user, never toward proceeding."""
    if not question_file:
        return Stakes("high", "no_question")
    try:
        payload = json.loads(Path(question_file).expanduser().read_text(encoding="utf-8"))
        return classify(payload)
    except Exception:  # noqa: BLE001 - fail toward asking the user
        return Stakes("high", "no_question")
