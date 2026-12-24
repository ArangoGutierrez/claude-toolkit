"""Blinded, non-voting veto on HOLD auto-takes, scored by an HTTP classifier.

On HOLD the skill takes the recommended option without asking the user.
This module adds one cheap reader that never saw the recommendation and is
not a Claude model: it asks a classifier endpoint which option is best on
its merits. In enforce
mode, when that reader clearly prefers another option, the HOLD becomes a
SOFT-DISSENT and the user is asked. It never casts a vote, it never
produces a HOLD, and every failure is a no-op: the panel verdict stands.

Two halves, kept apart on purpose:
- score(): network I/O, run by `panel veto-score` inside the skill's
  fan-out message, result written to <workdir>/veto.signal. The single
  mockable seam is _post_classifier().
- apply_veto(): pure, run by aggregate() right after severity.decide().

Blinding: the request carries exactly what a blinded seat sees, the
question and the marker-stripped, rotated options with their descriptions
(prompt.blinded_options). It never says which option was recommended, and
it is byte-identical whichever option carried the marker. If "recommend"
survives stripping anywhere (a bracketed or bare-word marker, a description
or question that names it), the veto refuses to score that question rather
than send a hint.

Wire contract: POST <base_url><path> (path default /v1/classify) with
  {"model", "state": {"decision": question},
   "questions": {"best_option": {"type": "choice", "instructions",
                                 "criteria": {label: description}}}}
and expect {"answers": {"best_option": {"probabilities": {label: p}}}}
over exactly the labels sent. $CLAUDE_PANEL_VETO_ENDPOINT and
$CLAUDE_PANEL_VETO_PATH override base_url and path.

Key: $PANEL_VETO_API_KEY only, as a bearer token. No other seat's key is
ever sent to the classifier endpoint.
"""
from __future__ import annotations

import hashlib
import http.client
import json
import math
import os
import re
import socket
import threading
import time
import urllib.error
import urllib.request
from dataclasses import replace
from pathlib import Path
from urllib.parse import urlparse

from panel.config import LOOPBACK_HOSTS, Veto, endpoint_is_acceptable, path_is_acceptable
from panel.prompt import blinded_options, strip_marker
from panel.sanitize import strip_markdown
from panel.severity import Directive

SIGNAL_FILENAME = "veto.signal"
QUESTION_KEY = "best_option"
INSTRUCTIONS = (
    "An engineer must pick exactly one option for the decision described in "
    "the state. Which option is the best choice on its merits?"
)
VETO_KEY_ENV = "PANEL_VETO_API_KEY"
ENDPOINT_ENV = "CLAUDE_PANEL_VETO_ENDPOINT"
PATH_ENV = "CLAUDE_PANEL_VETO_PATH"
_MAX_RESPONSE_BYTES = 1 << 20
_RECOMMEND_RE = re.compile(r"recommend", re.IGNORECASE)


def question_digest(question: str, labels: list[str]) -> str:
    """Stable id for one question: its text plus its marker-stripped labels.

    Order-insensitive over labels, so the rotation does not change it. Used
    to tell a signal for this question from a leftover one for another.
    """
    key = json.dumps([question, sorted(label.casefold() for label in labels)],
                     ensure_ascii=False)
    return hashlib.sha256(key.encode("utf-8")).hexdigest()


def question_digest_from_payload(payload: dict) -> str:
    """Digest for a build-prompt question payload (as SKILL.md writes it)."""
    question = str(payload["question"])
    options = [(str(o["label"]), "") for o in payload["options"]]
    return question_digest(question, [label for label, _ in blinded_options(question, options)])


class _Failure(Exception):
    """A scoring failure with a short, stable code for telemetry."""

    def __init__(self, code: str, detail: str):
        super().__init__(detail)
        self.code = code
        self.detail = detail


# ---- score(): network half ----

def score(veto: Veto, question: str, options: list[tuple[str, str]]) -> dict:
    """Ask the decision model which option is best. Never raises.

    Returns a signal dict:
      {"status": "ok", "model", "probabilities": {label: p}, "latency_ms"}
      {"status": "error", "error_code", "error", "latency_ms"}
    Probabilities are renormalized over the labels sent and rounded to 6
    decimals, so they sum to 1 within rounding.
    """
    started = time.monotonic()
    try:
        digest = question_digest(
            question, [label for label, _ in blinded_options(question, options)])
    except Exception:  # noqa: BLE001 - a digest failure must not break scoring
        digest = None
    try:
        probabilities, model = _score(veto, question, options)
    except _Failure as f:
        return {"status": "error", "error_code": f.code,
                "error": " ".join(f.detail.split())[:200],
                "question_digest": digest, "latency_ms": _elapsed_ms(started)}
    except Exception as e:  # noqa: BLE001 - score() is documented never to raise
        return {"status": "error", "error_code": "internal", "error": type(e).__name__,
                "question_digest": digest, "latency_ms": _elapsed_ms(started)}
    return {"status": "ok", "model": model, "probabilities": probabilities,
            "question_digest": digest, "latency_ms": _elapsed_ms(started)}


def _score(veto: Veto, question: str, options: list[tuple[str, str]]):
    shown = blinded_options(question, options)
    labels = [label for label, _ in shown]
    if len(labels) < 2:
        raise _Failure("too_few_options", "a choice needs at least two options")
    if len({label.casefold() for label in labels}) != len(labels):
        raise _Failure("duplicate_labels",
                       "two options share a label once the marker is stripped")
    texts = [question] + labels + [desc or "" for _, desc in shown]
    if any(_RECOMMEND_RE.search(t) for t in texts):
        raise _Failure("unblindable",
                       "'recommend' survives marker stripping; refusing to hint the endpoint")

    base = (os.environ.get(ENDPOINT_ENV) or veto.base_url).rstrip("/")
    if not base:
        raise _Failure("no_endpoint", f"set veto.base_url or ${ENDPOINT_ENV}")
    if not endpoint_is_acceptable(base):
        raise _Failure("insecure_endpoint",
                       "endpoint must use https (plain http only to a loopback host)")
    path = os.environ.get(PATH_ENV) or veto.path
    if not path_is_acceptable(path):
        raise _Failure("bad_path",
                       "endpoint path must be an absolute URL path "
                       "(no query, fragment, '..' or host)")
    api_key = os.environ.get(VETO_KEY_ENV, "")
    if not api_key:
        raise _Failure("no_api_key", f"set ${VETO_KEY_ENV}")
    if not (api_key.isascii() and api_key.isprintable()):
        raise _Failure("bad_api_key", "the API key has non-printable characters")

    body = {
        "model": veto.model,
        "state": {"decision": question},
        "questions": {QUESTION_KEY: {
            "type": "choice",
            "instructions": INSTRUCTIONS,
            "criteria": {label: (desc or None) for label, desc in shown},
        }},
    }
    try:
        response = _call_with_deadline(
            _post_classifier, veto.timeout_seconds,
            f"{base}{path}", body, api_key, veto.timeout_seconds,
        )
    except urllib.error.HTTPError as e:
        e.close()
        raise _Failure(f"http_{e.code}", f"HTTP {e.code} from the veto endpoint") from e
    except (TimeoutError, socket.timeout) as e:
        raise _Failure("timeout", f"no answer within {veto.timeout_seconds}s") from e
    except urllib.error.URLError as e:
        if isinstance(e.reason, (TimeoutError, socket.timeout)):
            raise _Failure("timeout", f"no answer within {veto.timeout_seconds}s") from e
        raise _Failure("unreachable", str(e.reason)) from e
    except http.client.HTTPException as e:
        raise _Failure("protocol_error", type(e).__name__) from e
    except OSError as e:
        raise _Failure("unreachable", str(e)) from e
    except ValueError as e:
        raise _Failure("bad_response", "response body is not JSON") from e

    if not isinstance(response, dict):
        raise _Failure("bad_response", "response body is not a JSON object")
    model = str(response.get("model") or veto.model)
    return _parse_probabilities(response, labels), model


def _parse_probabilities(response: dict, labels: list[str]) -> dict[str, float]:
    try:
        raw = response["answers"][QUESTION_KEY]["probabilities"]
    except (KeyError, TypeError) as e:
        raise _Failure("bad_response", f"no probabilities for '{QUESTION_KEY}'") from e
    if not isinstance(raw, dict) or set(raw) != set(labels):
        raise _Failure("bad_response", "answer labels differ from the labels sent")
    values: dict[str, float] = {}
    for label, p in raw.items():
        if isinstance(p, bool) or not isinstance(p, (int, float)):
            raise _Failure("bad_response", f"probability for '{label}' is not a number")
        try:
            fp = float(p)
        except OverflowError as e:
            raise _Failure("bad_response", f"probability for '{label}' overflows") from e
        if not math.isfinite(fp) or fp < 0:
            raise _Failure("bad_response", f"probability for '{label}' is out of range")
        values[label] = fp
    total = sum(values.values())
    if not math.isfinite(total) or total <= 0:
        raise _Failure("bad_response", "probabilities do not sum to a positive finite value")
    return {label: round(p / total, 6) for label, p in values.items()}


def _call_with_deadline(fn, deadline: float, *args):
    """Run fn(*args) with a total wall-clock deadline.

    urllib's timeout bounds each socket operation, not the call: a server
    that drips bytes, or slow DNS, could hold the skill's fan-out message
    far past timeout_seconds. The worker is a daemon thread, so a CLI that
    gives up on it still exits.
    """
    box: dict = {}

    def run():
        try:
            box["value"] = fn(*args)
        except BaseException as e:  # noqa: BLE001 - re-raised in the caller
            box["error"] = e

    worker = threading.Thread(target=run, daemon=True)
    worker.start()
    worker.join(deadline)
    if worker.is_alive():
        raise TimeoutError(f"no answer within {deadline}s")
    if "error" in box:
        raise box["error"]
    return box["value"]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuse redirects: following one would resend the bearer key to a host
    that endpoint_is_acceptable() never checked. A 3xx surfaces as HTTPError."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _post_classifier(url: str, body: dict, api_key: str, timeout: float) -> dict:
    """The single mockable seam: one POST, JSON in, JSON out.

    Loopback hosts bypass any configured HTTP proxy; every other host uses
    the environment's proxy settings, as the langchain backends do.
    """
    request = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8"),
        method="POST",
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    handlers: list = [_NoRedirect()]
    if urlparse(url).hostname in LOOPBACK_HOSTS:
        handlers.append(urllib.request.ProxyHandler({}))
    opener = urllib.request.build_opener(*handlers)
    with opener.open(request, timeout=timeout) as r:
        return json.loads(r.read(_MAX_RESPONSE_BYTES))


def _elapsed_ms(started: float) -> int:
    return int((time.monotonic() - started) * 1000)


# ---- signal file ----

def write_signal(path: str | Path, signal: dict) -> None:
    """Write the signal as JSON with mode 0600."""
    path = Path(path).expanduser()
    old_umask = os.umask(0o077)
    try:
        path.write_text(json.dumps(signal, ensure_ascii=False), encoding="utf-8")
    finally:
        os.umask(old_umask)
    os.chmod(path, 0o600)


def read_signal(path: str | Path) -> dict | None:
    """Read a signal. None when absent; an error signal when unreadable."""
    path = Path(path).expanduser()
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        data = None
    if not isinstance(data, dict):
        return {"status": "error", "error_code": "unreadable_signal",
                "error": "signal file is not a JSON object"}
    return data


# ---- apply_veto(): pure half ----

def apply_veto(
    directive: Directive,
    signal: dict | None,
    recommended_label: str,
    veto: Veto,
    expected_digest: str | None = None,
) -> tuple[Directive, dict | None]:
    """Return (directive, telemetry record). Pure; never raises.

    The only transition is HOLD -> SOFT-DISSENT, and only in enforce mode.
    The record is None when the veto is disabled, so decisions.jsonl rows
    for operators without a veto keep their old shape. When expected_digest
    is given, a signal whose question_digest differs is stale and ignored.
    """
    if not veto.enabled:
        return directive, None
    record: dict = {"status": "absent", "mode": veto.mode}
    if signal is None:
        return directive, record
    if signal.get("status") != "ok":
        record["status"] = "error"
        record["error_code"] = str(signal.get("error_code") or "unknown")
        return directive, record

    if expected_digest is not None and signal.get("question_digest") != expected_digest:
        record["status"] = "stale_signal"
        return directive, record

    probs = _valid_probabilities(signal.get("probabilities"))
    if probs is None:
        record["status"] = "error"
        record["error_code"] = "unreadable_signal"
        return directive, record

    wanted = strip_marker(recommended_label).casefold()
    matches = [p for label, p in probs.items() if label.casefold() == wanted]
    if len(matches) != 1:
        # A signal for a different question (stale file) or an ambiguous one.
        record["status"] = "label_mismatch"
        return directive, record
    p_rec = matches[0]
    best_label, p_best = min(probs.items(), key=lambda kv: (-kv[1], kv[0].casefold()))
    # A tie with the recommendation counts as agreement, whatever the
    # alphabetical order of the tied labels.
    best_is_rec = p_rec >= p_best

    would_veto = (not best_is_rec) and p_rec <= veto.p_max and (p_best - p_rec) >= veto.margin
    applied = would_veto and veto.mode == "enforce" and directive.verdict == "HOLD"
    record.update(
        status="ok",
        model=signal.get("model"),
        p_recommended=round(p_rec, 4),
        p_best=round(p_best, 4),
        best_is_recommended=best_is_rec,
        would_veto=would_veto,
        applied=applied,
        latency_ms=signal.get("latency_ms"),
        question_digest=signal.get("question_digest"),
    )
    if not applied:
        return directive, record

    model = strip_markdown(str(signal.get("model") or veto.model))
    note = (
        f"Veto model {model} (blinded) prefers {strip_markdown(best_label)} "
        f"(p={p_best:.2f} vs {p_rec:.2f} for the recommendation)."
    )
    return replace(
        directive,
        verdict="SOFT-DISSENT",
        summary=f"**Panel review:** {note} {directive.summary}",
        rationale_gate_passed=False,
    ), record


def _valid_probabilities(raw) -> dict[str, float] | None:
    """Probabilities from a signal file, or None unless every value is a
    real number in [0, 1]. The file is trusted no further than that."""
    if not isinstance(raw, dict) or not raw:
        return None
    out: dict[str, float] = {}
    for label, p in raw.items():
        if isinstance(p, bool) or not isinstance(p, (int, float)):
            return None
        try:
            fp = float(p)
        except OverflowError:
            return None
        if not (math.isfinite(fp) and 0.0 <= fp <= 1.0):
            return None
        out[str(label)] = fp
    return out
