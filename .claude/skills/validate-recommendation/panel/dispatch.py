"""Panelist dispatch: langchain providers, the codex CLI, and HTTP classifiers.

Called per nat-* panelist via `python -m panel dispatch --panelist <id>
--config <path> --persona <path> --prompt-file <path> --output <path>`.

Contract:
- Returns 0 if a verdict file was written (success path OR ERROR path).
- Returns 1 only when caller-supplied paths/ids are invalid.
- All runtime failures (network, timeout, parse error, unsupported
  backend, OVERTURN + ALTERNATIVE:n/a) become VERDICT: ERROR verdict files.
- Verdict files are written with mode 0600 (umask 077).

The single mockable seam for nat-* seats is `_invoke_nat(panelist, system,
user)`. Tests mock it entirely. codex-cli seats run `codex exec` as a real
subprocess (tests substitute a fake binary via $CLAUDE_PANEL_CODEX_BIN), and
http-classifier seats go through panel.veto.score, whose seam is
_post_classifier.

A blinded seat replies with CHOICE/RATIONALE and its verdict file carries
those two lines; aggregate() maps the CHOICE onto HOLD/OVERTURN. Below it lies langchain (ChatNVIDIA / ChatAnthropic /
ChatOpenAI) and below langchain, real HTTP. Tests never mock requests/
httpx/nat.*/langchain.* directly (decoupled from upstream version bumps).
"""
from __future__ import annotations
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from tool.backends import invoke_llm
from panel.config import load_config, ConfigError, Panelist
from panel.personas import load_persona, PersonaError
from panel.verdict import parse_verdict


def _invoke_nat(panelist: Panelist, system: str, user: str) -> object:
    """The single mockable seam — tests mock this function entirely.

    Thin adapter over tool.backends.invoke_llm; the provider dispatch logic
    lives in the shared engine so any council-style skill can reuse it.
    """
    return invoke_llm(
        backend=panelist.backend, model=panelist.model, system=system, user=user,
        temperature=panelist.temperature, max_tokens=panelist.max_tokens,
    )


CODEX_BIN_ENV = "CLAUDE_PANEL_CODEX_BIN"


def _invoke_codex(panelist: Panelist, system: str, user: str) -> str:
    """Run one `codex exec` turn and return its last message.

    Read-only sandbox, ephemeral session, user config and exec-policy rules
    ignored (no MCP servers, plugins or hooks load), working root an empty
    throwaway directory. The prompt goes on stdin so it never shows in argv.
    """
    workdir = tempfile.mkdtemp(prefix="panel-codex-")
    out = os.path.join(workdir, "last-message.txt")
    argv = [
        os.environ.get(CODEX_BIN_ENV) or "codex", "exec",
        "--ephemeral", "--ignore-user-config", "--ignore-rules",
        "--skip-git-repo-check", "-s", "read-only", "-C", workdir,
        "-m", panelist.model,
        "-c", f'model_reasoning_effort="{panelist.reasoning_effort}"',
        "--color", "never", "-o", out, "-",
    ]
    try:
        try:
            proc = subprocess.run(
                argv, input=f"{system}\n\n{user}", capture_output=True, text=True,
                # Same process group as this dispatch: `panel run` kills the
                # group at the deadline, and that must take codex with it.
                timeout=panelist.timeout_seconds,
            )
        except subprocess.TimeoutExpired as e:
            raise RuntimeError(
                f"codex timed out after {panelist.timeout_seconds}s") from e
        if proc.returncode != 0:
            tail = (proc.stderr or "").strip().splitlines()
            raise RuntimeError(
                f"codex exited {proc.returncode}: {tail[-1] if tail else 'no stderr'}")
        try:
            return Path(out).read_text(encoding="utf-8")
        except OSError as e:
            raise RuntimeError("codex wrote no final message") from e
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def _invoke_classifier(panelist: Panelist, question_file: Path, veto) -> str:
    """Score the blinded options with an HTTP classifier; vote for the top one.

    Reuses panel.veto.score, so the request is exactly what the veto sends:
    the question and the marker-stripped options, never the recommendation
    or the reasoning. The seat uses the veto block's endpoint and path (and
    their env overrides) with its own model and timeout.
    """
    import json
    from dataclasses import replace
    from panel.veto import score

    payload = json.loads(question_file.read_text(encoding="utf-8"))
    options = [(str(o["label"]), str(o.get("description") or ""))
               for o in payload["options"]]
    seat = replace(veto, enabled=True, model=panelist.model,
                   timeout_seconds=float(panelist.timeout_seconds))
    signal = score(seat, str(payload["question"]), options)
    if signal.get("status") != "ok":
        raise RuntimeError(f"{signal.get('error_code')}: {signal.get('error')}")
    ranked = sorted(signal["probabilities"].items(), key=lambda kv: kv[1], reverse=True)
    (best, p_best), (second, p_second) = ranked[0], ranked[1]
    return (f"CHOICE: {best}\n"
            f"RATIONALE: P={p_best:.2f} for this option; runner-up {second} P={p_second:.2f}\n")


def dispatch(
    panelist_id: str,
    config_path: str | Path,
    persona_path: str | Path,
    prompt_file: str | Path,
    output: str | Path,
    question_file: str | Path | None = None,
) -> int:
    """Run one panelist via its langchain backend and write a verdict file.

    Returns:
        0 — verdict file written (HOLD/OVERTURN/ERROR — any structured outcome)
        1 — caller-supplied path/id invalid (no verdict written)
    """
    output_path = Path(output).expanduser()

    try:
        cfg = load_config(config_path)
    except ConfigError as e:
        print(f"dispatch: config error: {e}", file=sys.stderr)
        return 1

    panelist = next((p for p in cfg.panelists if p.id == panelist_id), None)
    if panelist is None:
        print(f"dispatch: panelist id '{panelist_id}' not found in config",
              file=sys.stderr)
        return 1

    try:
        persona = load_persona(persona_path)
    except PersonaError as e:
        print(f"dispatch: persona error: {e}", file=sys.stderr)
        return 1

    prompt_path = Path(prompt_file).expanduser()
    if not prompt_path.is_file():
        print(f"dispatch: prompt file missing: {prompt_path}", file=sys.stderr)
        return 1
    user_prompt = prompt_path.read_text(encoding="utf-8")

    question_path = None
    if panelist.backend == "http-classifier":
        question_path = Path(question_file).expanduser() if question_file else None
        if question_path is None or not question_path.is_file():
            print(f"dispatch: backend 'http-classifier' needs --question-file "
                  f"(got {question_file!r})", file=sys.stderr)
            return 1

    system = persona.system_prompt
    if persona.one_shot_example:
        system = system + "\n\n" + persona.one_shot_example

    try:
        if panelist.backend == "codex-cli":
            text = _invoke_codex(panelist, system, user_prompt)
        elif panelist.backend == "http-classifier":
            text = _invoke_classifier(panelist, question_path, cfg.veto)
        else:
            text = _extract_content(_invoke_nat(panelist, system, user_prompt))
        parsed = parse_verdict(text)
        if panelist.blind:
            if not parsed.choice.strip():
                _write_verdict_file(output_path, _format_verdict(
                    "ERROR", "panelist response missing CHOICE field", "n/a",
                ))
                return 0
            _write_verdict_file(output_path, _format_choice(
                parsed.choice, parsed.rationale,
            ))
            return 0
        if not parsed.verdict:
            _write_verdict_file(output_path, _format_verdict(
                "ERROR",
                "panelist response missing VERDICT field",
                "n/a",
            ))
            return 0
        if parsed.verdict == "OVERTURN" and parsed.alternative.strip().lower() in ("n/a", ""):
            _write_verdict_file(output_path, _format_verdict(
                "ERROR",
                "panelist returned OVERTURN without a concrete ALTERNATIVE",
                "n/a",
            ))
            return 0
        _write_verdict_file(output_path, _format_verdict(
            parsed.verdict, parsed.rationale, parsed.alternative,
        ))
        return 0
    except Exception as e:
        msg = " ".join(str(e).split())[:200]
        _write_verdict_file(output_path, _format_verdict(
            "ERROR", f"panelist invocation failed: {msg}", "n/a",
        ))
        return 0


def _extract_content(response: object) -> str:
    """Pull text content out of langchain AIMessage / dict / str variants."""
    if hasattr(response, "content"):
        c = response.content
        return c if isinstance(c, str) else str(c)
    if isinstance(response, dict) and "content" in response:
        return str(response["content"])
    if isinstance(response, str):
        return response
    return str(response)


def _format_verdict(verdict: str, rationale: str, alternative: str) -> str:
    rationale_one_line = " ".join(rationale.split())
    alt_one_line = " ".join(alternative.split()) if alternative else "n/a"
    return (
        f"VERDICT: {verdict}\n"
        f"RATIONALE: {rationale_one_line}\n"
        f"ALTERNATIVE: {alt_one_line}\n"
    )


def _format_choice(choice: str, rationale: str) -> str:
    return (
        f"CHOICE: {' '.join(choice.split())}\n"
        f"RATIONALE: {' '.join(rationale.split())}\n"
    )


def _write_verdict_file(path: Path, content: str) -> None:
    """Write verdict file with mode 0600 (umask 077)."""
    old_umask = os.umask(0o077)
    try:
        path.write_text(content, encoding="utf-8")
    finally:
        os.umask(old_umask)


