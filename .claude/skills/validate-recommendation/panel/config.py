"""Load and validate ~/.claude/panel/config.yml.

YAML-based config (NAT-compatible). Enforces the odd-N invariant on the
COUNT OF ENABLED PANELISTS (not total). Whitelists backend strings so
typos surface at load time, not dispatch time. Model backends (nat-*,
codex-cli, http-classifier) require 'model'; claude-subagent backend requires
'subagent_type'.
"""
from __future__ import annotations
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal
from urllib.parse import urlparse

import yaml

VALID_BACKENDS = {
    "nat-nim", "nat-anthropic", "nat-openai", "claude-subagent",
    "codex-cli", "http-classifier",
}
# Backends that call a named model and so require `model`.
MODEL_BACKENDS = {"nat-nim", "nat-anthropic", "nat-openai", "codex-cli", "http-classifier"}
# Backends that can only answer blinded (a CHOICE, never a VERDICT).
BLIND_ONLY_BACKENDS = {"http-classifier"}
# Reasoning levels `codex exec -c model_reasoning_effort=...` accepts.
VALID_REASONING_EFFORTS = {"low", "medium", "high", "xhigh", "max", "ultra"}
VALID_HARD_THRESHOLDS = {"majority", "supermajority"}
VALID_FAILURE_MODES = {"strict", "graceful", "auto"}
VALID_VETO_MODES = {"shadow", "enforce"}
VALID_VETO_BACKENDS = {"http-classifier"}
DEFAULT_CLASSIFIER_PATH = "/v1/classify"
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}


class ConfigError(Exception):
    pass


@dataclass
class Panelist:
    id: str
    role: str
    enabled: bool
    backend: str
    model: str = ""           # required for nat-* backends
    subagent_type: str = ""   # required for claude-subagent backend
    max_tokens: int = 32768
    temperature: float = 0.3
    timeout_seconds: int = 60
    blind: bool = False       # hide the recommendation from this panelist
    reasoning_effort: str = "low"  # codex-cli only


@dataclass
class RationaleGate:
    requires_principle_or_alternative: bool = True
    principle_patterns: list[str] = field(default_factory=lambda: [
        r"\b(YAGNI|atomicity|TDD|priority order|conventions?)\b",
        r"\bviolates? (the )?(principle|convention|rule)\b",
        r"\bbreaks?\b.*\b(rule|convention|invariant)\b",
    ])


@dataclass
class Severity:
    hard_threshold: Literal["majority", "supermajority"] = "majority"
    rationale_gate: RationaleGate = field(default_factory=RationaleGate)


@dataclass
class FailureMode:
    on_panelist_error: Literal["strict", "graceful", "auto"] = "auto"
    # When set, a panel with at least `quorum` valid votes decides on them
    # (severity.decide); fewer is ERROR. None keeps on_panelist_error alone.
    quorum: int | None = None


@dataclass
class Run:
    """`panel run`: the wall-clock budget for the whole external fan-out."""
    budget_seconds: float = 60


@dataclass
class ReBrainstorm:
    enabled: bool = True
    max_cycles: int = 2


@dataclass
class Telemetry:
    jsonl: str = "~/.claude/panel/decisions.jsonl"
    otel_endpoint: str | None = None
    # Tags every row. Set only by a different panel writing to the same file
    # (one run from another agent CLI, say), so its votes stay out of this
    # panel's statistics.
    source: str | None = None


@dataclass
class Veto:
    """Optional blinded check on HOLD auto-takes. It never votes.

    backend 'http-classifier' POSTs the blinded options as JSON to
    <base_url><path> and reads back one probability per option (the request
    and response shapes are in panel/veto.py). base_url and path may be left
    at their defaults and supplied at run time through
    $CLAUDE_PANEL_VETO_ENDPOINT and $CLAUDE_PANEL_VETO_PATH, so a private
    endpoint never has to live in a shared config file. http-classifier
    panelist seats use the same endpoint and path.
    """
    enabled: bool = False
    mode: Literal["shadow", "enforce"] = "shadow"
    backend: str = "http-classifier"
    base_url: str = ""
    path: str = DEFAULT_CLASSIFIER_PATH
    model: str = ""
    timeout_seconds: float = 10.0
    p_max: float = 0.2      # veto only if P(recommended) <= p_max
    margin: float = 0.3     # ... and P(best) - P(recommended) >= margin


def path_is_acceptable(path: str) -> bool:
    """An absolute URL path and nothing more: it starts with one '/', and
    carries no query, fragment, whitespace, '..' segment or other host."""
    if not path.startswith("/") or path.startswith("//"):
        return False
    if not (path.isascii() and path.isprintable()) or any(c in path for c in "?# \t"):
        return False
    return ".." not in path.split("/")


def endpoint_is_acceptable(url: str) -> bool:
    """https anywhere; plain http only to a loopback host (local server).

    URLs carrying userinfo are refused: a key belongs in the env vars, and
    an `@` in the authority is also how lookalike hosts are built.
    """
    parsed = urlparse(url)
    if parsed.username is not None or parsed.password is not None:
        return False
    if parsed.scheme == "https":
        return bool(parsed.hostname)
    return parsed.scheme == "http" and parsed.hostname in LOOPBACK_HOSTS


@dataclass
class Config:
    version: str
    panelists: list[Panelist]
    severity: Severity = field(default_factory=Severity)
    failure_mode: FailureMode = field(default_factory=FailureMode)
    re_brainstorm: ReBrainstorm = field(default_factory=ReBrainstorm)
    telemetry: Telemetry = field(default_factory=Telemetry)
    veto: Veto = field(default_factory=Veto)
    run: Run = field(default_factory=Run)


def load_config(path: str | Path) -> Config:
    path = Path(path).expanduser()
    if not path.is_file():
        raise ConfigError(f"config file missing: {path}")
    try:
        raw = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except yaml.YAMLError as e:
        raise ConfigError(f"config YAML parse error: {e}") from e

    panelists_raw = raw.get("panelists") or []
    if not panelists_raw:
        raise ConfigError("config: panelists must be non-empty")

    panelists: list[Panelist] = []
    for i, p in enumerate(panelists_raw):
        pid = p.get("id")
        if not pid:
            raise ConfigError(f"config: panelists[{i}] missing 'id'")
        backend = p.get("backend")
        if backend not in VALID_BACKENDS:
            raise ConfigError(
                f"config: panelists[{i}].backend must be one of "
                f"{sorted(VALID_BACKENDS)}, got '{backend}'"
            )
        model = p.get("model", "")
        subagent_type = p.get("subagent_type", "")
        if backend in MODEL_BACKENDS and not model:
            raise ConfigError(
                f"config: panelists[{i}].model is required for backend '{backend}'"
            )
        if backend == "claude-subagent" and not subagent_type:
            raise ConfigError(
                f"config: panelists[{i}].subagent_type is required for "
                f"backend 'claude-subagent'"
            )
        blind = bool(p.get("blind", False))
        if backend in BLIND_ONLY_BACKENDS and not blind:
            raise ConfigError(
                f"config: panelists[{i}] (id '{pid}') uses backend '{backend}', "
                f"which only answers blinded; set blind: true"
            )
        reasoning_effort = str(p.get("reasoning_effort", "low"))
        if reasoning_effort not in VALID_REASONING_EFFORTS:
            raise ConfigError(
                f"config: panelists[{i}].reasoning_effort must be one of "
                f"{sorted(VALID_REASONING_EFFORTS)}, got '{reasoning_effort}'"
            )
        panelists.append(Panelist(
            id=pid,
            role=p.get("role", ""),
            enabled=bool(p.get("enabled", False)),
            backend=backend,
            model=model,
            subagent_type=subagent_type,
            max_tokens=int(p.get("max_tokens", 32768)),
            temperature=float(p.get("temperature", 0.3)),
            timeout_seconds=int(p.get("timeout_seconds", 60)),
            blind=blind,
            reasoning_effort=reasoning_effort,
        ))

    enabled_count = sum(1 for p in panelists if p.enabled)
    if enabled_count == 0:
        raise ConfigError("config: at least one panelist must be enabled")
    if enabled_count % 2 == 0:
        raise ConfigError(
            f"config: enabled-panelist count must be odd (got {enabled_count}). "
            "Even N produces tie-prone votes; the odd-N invariant is required."
        )

    severity_raw = raw.get("severity") or {}
    rg_raw = severity_raw.get("rationale_gate") or {}
    severity = Severity(
        hard_threshold=severity_raw.get("hard_threshold", "majority"),
        rationale_gate=RationaleGate(
            requires_principle_or_alternative=rg_raw.get(
                "requires_principle_or_alternative", True
            ),
            principle_patterns=rg_raw.get(
                "principle_patterns", RationaleGate().principle_patterns
            ),
        ),
    )
    if severity.hard_threshold not in VALID_HARD_THRESHOLDS:
        raise ConfigError(
            f"severity.hard_threshold must be one of "
            f"{sorted(VALID_HARD_THRESHOLDS)}, got '{severity.hard_threshold}'"
        )

    fm_raw = raw.get("failure_mode") or {}
    quorum = fm_raw.get("quorum")
    failure_mode = FailureMode(
        on_panelist_error=fm_raw.get("on_panelist_error", "auto"),
        quorum=None if quorum is None else int(quorum),
    )
    if failure_mode.quorum is not None and not 1 <= failure_mode.quorum <= enabled_count:
        raise ConfigError(
            f"failure_mode.quorum must be in [1, {enabled_count}] "
            f"(the enabled-panelist count), got {failure_mode.quorum}"
        )
    if failure_mode.on_panelist_error not in VALID_FAILURE_MODES:
        raise ConfigError(
            f"failure_mode.on_panelist_error must be one of "
            f"{sorted(VALID_FAILURE_MODES)}, got '{failure_mode.on_panelist_error}'"
        )

    rb_raw = raw.get("re_brainstorm") or {}
    re_brainstorm = ReBrainstorm(
        enabled=bool(rb_raw.get("enabled", True)),
        max_cycles=int(rb_raw.get("max_cycles", 2)),
    )
    if not (0 <= re_brainstorm.max_cycles <= 5):
        raise ConfigError(
            f"re_brainstorm.max_cycles must be in [0, 5], got {re_brainstorm.max_cycles}"
        )

    tel_raw = raw.get("telemetry") or {}
    telemetry = Telemetry(
        jsonl=tel_raw.get("jsonl", "~/.claude/panel/decisions.jsonl"),
        otel_endpoint=tel_raw.get("otel_endpoint"),
        source=tel_raw.get("source"),
    )

    return Config(
        version=str(raw.get("version", "1")),
        panelists=panelists,
        severity=severity,
        failure_mode=failure_mode,
        re_brainstorm=re_brainstorm,
        telemetry=telemetry,
        veto=_load_veto(raw.get("veto")),
        run=_load_run(raw.get("run")),
    )


def _load_run(r) -> Run:
    r = r or {}
    if not isinstance(r, dict):
        raise ConfigError(f"run must be a mapping, got {type(r).__name__}")
    budget = r.get("budget_seconds", 60)
    if isinstance(budget, bool) or not isinstance(budget, (int, float)) \
            or not 0 < budget <= 600:
        raise ConfigError(f"run.budget_seconds must be in (0, 600], got {budget}")
    return Run(budget_seconds=budget)


def _load_veto(v) -> Veto:
    """Parse and validate the optional veto block. Absent means disabled.

    Types are checked strictly: `enabled: "false"` must not turn into True,
    and a malformed block must surface as a ConfigError from lint-config,
    never as a traceback from aggregate.
    """
    if v is None:
        v = {}
    if not isinstance(v, dict):
        raise ConfigError(f"veto must be a mapping, got {type(v).__name__}")

    def _bool(name, default):
        value = v.get(name, default)
        if not isinstance(value, bool):
            raise ConfigError(f"veto.{name} must be true or false, got {value!r}")
        return value

    def _str(name, default):
        value = v.get(name, default)
        if value is None:
            value = ""
        if not isinstance(value, str):
            raise ConfigError(f"veto.{name} must be a string, got {value!r}")
        return value

    def _num(name, default):
        value = v.get(name, default)
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ConfigError(f"veto.{name} must be a number, got {value!r}")
        return float(value)

    veto = Veto(
        enabled=_bool("enabled", False),
        mode=_str("mode", "shadow"),
        backend=_str("backend", "http-classifier"),
        base_url=_str("base_url", ""),
        path=_str("path", DEFAULT_CLASSIFIER_PATH),
        model=_str("model", ""),
        timeout_seconds=_num("timeout_seconds", 10.0),
        p_max=_num("p_max", 0.2),
        margin=_num("margin", 0.3),
    )

    if veto.mode not in VALID_VETO_MODES:
        raise ConfigError(
            f"veto.mode must be one of {sorted(VALID_VETO_MODES)}, got '{veto.mode}'"
        )
    if veto.backend not in VALID_VETO_BACKENDS:
        raise ConfigError(
            f"veto.backend must be one of {sorted(VALID_VETO_BACKENDS)}, "
            f"got '{veto.backend}'"
        )
    for name in ("p_max", "margin"):
        value = getattr(veto, name)
        if not 0.0 <= value <= 1.0:
            raise ConfigError(f"veto.{name} must be in [0, 1], got {value}")
    if not 0.0 < veto.timeout_seconds <= 60.0:
        raise ConfigError(
            f"veto.timeout_seconds must be in (0, 60], got {veto.timeout_seconds}"
        )
    if veto.base_url:
        if urlparse(veto.base_url).username is not None:
            raise ConfigError("veto.base_url must not embed credentials; use the key env vars")
        if not endpoint_is_acceptable(veto.base_url):
            raise ConfigError(
                f"veto.base_url must use https (plain http only to a loopback "
                f"host), got '{veto.base_url}'"
            )
    if not path_is_acceptable(veto.path):
        raise ConfigError(
            f"veto.path must be an absolute URL path such as "
            f"'{DEFAULT_CLASSIFIER_PATH}' (no query, fragment, '..' or host), "
            f"got '{veto.path}'"
        )
    if veto.enabled and not veto.model:
        raise ConfigError("veto.model is required when veto.enabled is true")
    return veto
