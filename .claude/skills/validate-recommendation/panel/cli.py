"""Top-level CLI dispatch for the panel package.

Subcommands shipped so far:
- aggregate         (Phase 3c — N-panelist JSON directive)
- lint-config       (Phase 3a — config validation)
- dispatch          (Phase 3b — langchain-provider-backed panelist dispatch)
- build-prompt      (blinded panelist prompt body)
- stats             (per-panelist dissent-rate health metric)
- veto-score        (blinded HTTP-classifier veto signal for one question)
- run               (parallel fan-out of every external seat, one budget)
- advise            (background non-gating panel for a hook's questions)
- check-seats       (one harmless question to every external seat)

Subcommands planned for later phases:
- record-userpick   (Phase 6)
- ls, show, label, replay, gc   (Phase 6)
- tune              (Phase 7 — NAT Eval-backed)
"""
import argparse
import os
import sys
from pathlib import Path


def _default_config_path() -> Path:
    return Path.home() / ".claude" / "panel" / "config.yml"


def _persona_blind_problems(panelists) -> list[str]:
    """Report enabled seats whose `blind` flag contradicts their persona.

    A persona that asks for `CHOICE:` is a blinded persona — it is never told
    which option was recommended — so its seat must set `blind: true`. A
    persona that asks for `VERDICT:` judges a named recommendation, so its
    seat must not be blinded. A mismatch fails silently and totally at
    runtime: a claude-subagent reply is written to its verdict file verbatim,
    and `aggregate()` scores a file carrying no `VERDICT:` line as ERROR for
    that panelist, so the seat dies on every question. (On a nat-* backend
    `dispatch.py` performs the equivalent rewrite before the file is written.)

    This lives here rather than in `load_config` because it is a property of
    the persona files, not of the config document: `load_config` stays a pure
    parser, and an unblinded claude-subagent seat remains legal on its own.
    """
    from panel.personas import PersonaError, load_persona_by_role

    problems: list[str] = []
    for p in panelists:
        if not p.enabled:
            continue
        who = f"panelist '{p.id}' (role {p.role})"
        try:
            persona = load_persona_by_role(p.role)
        except PersonaError as e:
            problems.append(f"PERSONA/BLIND ERROR: {who} has no usable persona: {e}")
            continue
        wants_choice = "CHOICE:" in persona.system_prompt
        wants_verdict = "VERDICT:" in persona.system_prompt
        if wants_choice and not wants_verdict:
            if not p.blind:
                problems.append(
                    f"PERSONA/BLIND ERROR: {who} has a persona that demands a "
                    f"CHOICE: reply, so it must set blind: true"
                )
        elif wants_verdict and not wants_choice:
            if p.blind:
                problems.append(
                    f"PERSONA/BLIND ERROR: {who} has a persona that demands a "
                    f"VERDICT: reply, so it must not set blind: true"
                )
        else:
            problems.append(
                f"PERSONA/BLIND ERROR: {who} has a persona with no single output "
                f"contract: its system prompt must ask for exactly one of "
                f"CHOICE: or VERDICT:"
            )
    return problems


def main(argv: list[str] | None = None) -> int:
    from panel.envfile import load_panel_env
    load_panel_env()
    parser = argparse.ArgumentParser(
        prog="panel", description="validate-recommendation panel CLI"
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    agg = sub.add_parser(
        "aggregate", help="Aggregate N-panelist verdicts into a JSON directive"
    )
    agg.add_argument(
        "--config", default=None,
        help="Path to config.yml (default: ~/.claude/panel/config.yml)",
    )
    agg.add_argument(
        "--verdicts-dir", required=True,
        help="Directory containing <panelist-id>.verdict files",
    )
    agg.add_argument(
        "--recommended-label", required=True,
        help="Label identifying the recommended option; threaded to severity layer (token interpolation into summary text is reserved for a future phase)",
    )
    agg.add_argument(
        "--question-id", default=None,
        help="Optional canonical id for this question; recorded in the decisions.jsonl telemetry row for later join",
    )
    agg.add_argument(
        "--veto-signal", default=None,
        help="This question's veto signal file (default: <verdicts-dir>/veto.signal); deleted after reading",
    )
    agg.add_argument(
        "--question-file", default=None,
        help="The build-prompt question JSON; lets aggregate reject a veto signal scored for another question",
    )

    lint = sub.add_parser("lint-config", help="Validate panel config.yml")
    lint.add_argument(
        "--config", default=None,
        help="Path to config.yml (default: ~/.claude/panel/config.yml)",
    )

    disp = sub.add_parser(
        "dispatch",
        help="Run one panelist via its configured backend (stub in Phase 3a)",
    )
    disp.add_argument("--panelist", required=True, help="Panelist id from config.yml")
    disp.add_argument(
        "--config", default=None,
        help="Path to config.yml (default: ~/.claude/panel/config.yml)",
    )
    disp.add_argument("--persona", required=True, help="Path to persona file")
    disp.add_argument(
        "--prompt-file", required=True, help="Templated user prompt body"
    )
    disp.add_argument("--output", required=True, help="Verdict file output path")
    disp.add_argument(
        "--question-file", default=None,
        help="The build-prompt question JSON (required by http-classifier seats)",
    )

    bp = sub.add_parser(
        "build-prompt", help="Build a panelist prompt body (blinded per config)"
    )
    bp.add_argument("--panelist", required=True, help="Panelist id from config.yml")
    bp.add_argument(
        "--config", default=None,
        help="Path to config.yml (default: ~/.claude/panel/config.yml)",
    )
    bp.add_argument(
        "--question-file", required=True,
        help="JSON file: {question, options:[{label,description}], recommended_label, reasoning}",
    )
    bp.add_argument("--output", required=True, help="Prompt body output path")

    st = sub.add_parser("stats", help="Per-panelist dissent-rate health metric")
    st.add_argument(
        "--jsonl", default=None,
        help="Path to decisions.jsonl (default: ~/.claude/panel/decisions.jsonl)",
    )
    st.add_argument("--min-n", type=int, default=20, help="Minimum votes before flagging")

    vs = sub.add_parser(
        "veto-score",
        help="Score one question with the veto model (blinded) and write the signal file",
    )
    vs.add_argument(
        "--config", default=None,
        help="Path to config.yml (default: ~/.claude/panel/config.yml)",
    )
    vs.add_argument(
        "--question-file", required=True,
        help="The build-prompt question JSON; only question and options are read",
    )
    vs.add_argument("--output", required=True, help="Signal file path (<workdir>/veto.signal)")

    rn = sub.add_parser(
        "run", help="Dispatch every enabled external seat in parallel under one budget",
    )
    rn.add_argument("--config", default=None)
    rn.add_argument("--question-file", required=True, help="The build-prompt question JSON")
    rn.add_argument("--workdir", required=True, help="Per-question dir for prompts and verdicts")
    rn.add_argument("--budget-seconds", type=float, default=None,
                    help="Override run.budget_seconds for this call")
    rn.add_argument("--aggregate", action="store_true",
                    help="Also print the directive JSON (all seats must be external)")
    rn.add_argument("--question-id", default=None)

    adv = sub.add_parser(
        "advise", help="Panel every marked question of a hook input; write advice JSON",
    )
    adv.add_argument("--config", default=None)
    adv.add_argument("--hook-input", required=True, help="The PreToolUse hook JSON")
    adv.add_argument("--workdir", required=True)
    adv.add_argument("--output", required=True, help="Advice file path")

    chk = sub.add_parser(
        "check-seats", help="Ask every external seat, disabled ones too, one harmless question",
    )
    chk.add_argument("--config", default=None)

    args = parser.parse_args(argv)

    if args.cmd == "aggregate":
        from panel.aggregate import aggregate
        cfg_path = args.config or _default_config_path()
        print(aggregate(
            str(cfg_path), args.verdicts_dir, args.recommended_label,
            question_id=args.question_id,
            veto_signal=args.veto_signal,
            question_file=args.question_file,
        ))
        return 0

    if args.cmd == "lint-config":
        from panel.config import load_config, ConfigError
        cfg_path = args.config or _default_config_path()
        try:
            cfg = load_config(cfg_path)
        except ConfigError as e:
            print(f"CONFIG ERROR: {e}", file=sys.stderr)
            return 1
        problems = _persona_blind_problems(cfg.panelists)
        if problems:
            for line in problems:
                print(line, file=sys.stderr)
            return 1
        enabled = [p for p in cfg.panelists if p.enabled]
        print(
            f"OK: {len(enabled)} enabled panelist(s) "
            f"(of {len(cfg.panelists)} configured)"
        )
        for p in enabled:
            extra = f"model={p.model}" if p.model else f"subagent={p.subagent_type}"
            blind = ", blind" if p.blind else ""
            print(f"  - {p.id} (role={p.role}, backend={p.backend}, {extra}{blind})")
        v = cfg.veto
        if v.enabled:
            raw = os.environ.get("CLAUDE_PANEL_VETO_ENDPOINT") or v.base_url
            if raw:
                from urllib.parse import urlparse
                u = urlparse(raw)
                # Scheme and host only: the path and any query stay out of
                # the transcript.
                endpoint = f"{u.scheme}://{u.hostname}" + (f":{u.port}" if u.port else "")
            else:
                endpoint = "unset: set veto.base_url or $CLAUDE_PANEL_VETO_ENDPOINT"
            print(f"  veto: enabled ({v.mode}), model={v.model}, endpoint={endpoint}")
        else:
            print("  veto: disabled")
        return 0

    if args.cmd == "dispatch":
        from panel.dispatch import dispatch
        return dispatch(
            panelist_id=args.panelist,
            config_path=args.config or _default_config_path(),
            persona_path=args.persona,
            prompt_file=args.prompt_file,
            output=args.output,
            question_file=args.question_file,
        )

    if args.cmd == "build-prompt":
        import json as _json
        from panel.config import load_config
        from panel.run import build_prompt
        cfg = load_config(args.config or _default_config_path())
        match = [p for p in cfg.panelists if p.id == args.panelist]
        if not match:
            print(f"panel: no such panelist: {args.panelist}", file=sys.stderr)
            return 1
        payload = _json.loads(Path(args.question_file).read_text(encoding="utf-8"))
        # A blinded panelist never receives the reasoning: build_prompt drops
        # it, and build_prompt_body refuses the build if it arrives anyway.
        Path(args.output).write_text(build_prompt(match[0], payload), encoding="utf-8")
        return 0

    if args.cmd == "stats":
        from panel.stats import load_rows, panelist_dissent_rates, health_flags
        jsonl = args.jsonl or (Path.home() / ".claude" / "panel" / "decisions.jsonl")
        rows = load_rows(jsonl)
        own = [r for r in rows if not r.get("source")]
        rates = panelist_dissent_rates(own)
        flags = health_flags(rates, min_n=args.min_n)
        if not rates:
            print("no decisions recorded yet")
            return 0
        for pid in sorted(rates):
            s = rates[pid]
            print(
                f"  {pid:<14} n={s['n']:<5} overturns={s['overturns']:<5} "
                f"dissent-rate={s['dissent_rate'] * 100:5.1f}%  {flags[pid]}"
            )
        if len(own) < len(rows):
            print(f"  (left out {len(rows) - len(own)} decision(s) tagged with another source)")
        return 0

    if args.cmd == "veto-score":
        return _veto_score(args)

    if args.cmd == "advise":
        from panel.config import ConfigError
        from panel.advise import advise
        try:
            return advise(str(args.config or _default_config_path()), args.hook_input,
                          args.workdir, args.output)
        except ConfigError as e:
            print(f"CONFIG ERROR: {e}", file=sys.stderr)
            return 1

    if args.cmd == "check-seats":
        from panel.config import ConfigError
        from panel.check import check_seats
        try:
            return check_seats(str(args.config or _default_config_path()))
        except ConfigError as e:
            print(f"CONFIG ERROR: {e}", file=sys.stderr)
            return 1

    if args.cmd == "run":
        from panel.config import ConfigError
        from panel.run import main as run_main
        if args.config is None:
            args.config = str(_default_config_path())
        try:
            return run_main(args)
        except ConfigError as e:
            print(f"CONFIG ERROR: {e}", file=sys.stderr)
            return 1

    parser.error(f"unknown command: {args.cmd}")
    return 2


def _veto_score(args) -> int:
    """Write <output> for one question, or nothing when the veto is disabled.

    Exit 0 when the signal was written (ok or error) or the veto is off;
    exit 1 only for an invalid caller-supplied path or config. Any stale
    signal is removed first, so a failed run cannot leave the previous
    question's signal behind for aggregate to read.
    """
    import json as _json
    from panel.config import ConfigError, load_config
    from panel.veto import score, write_signal

    out = Path(args.output).expanduser()
    try:
        out.unlink()
    except FileNotFoundError:
        pass
    except OSError as e:
        print(f"panel: veto-score: cannot clear {out}: {e}", file=sys.stderr)
        return 1

    try:
        cfg = load_config(args.config or _default_config_path())
    except ConfigError as e:
        print(f"CONFIG ERROR: {e}", file=sys.stderr)
        return 1
    if not cfg.veto.enabled:
        return 0

    try:
        payload = _json.loads(Path(args.question_file).expanduser().read_text(encoding="utf-8"))
        question = str(payload["question"])
        # Blinding: only the question and the options are read. The payload's
        # recommended_label and reasoning never leave this function.
        options = [(str(o["label"]), str(o.get("description") or ""))
                   for o in payload["options"]]
    except (OSError, ValueError, KeyError, TypeError) as e:
        print(f"panel: veto-score: bad question file: {e}", file=sys.stderr)
        return 1

    try:
        write_signal(out, score(cfg.veto, question, options))
    except OSError as e:
        print(f"panel: veto-score: cannot write {out}: {e}", file=sys.stderr)
        return 1
    return 0
