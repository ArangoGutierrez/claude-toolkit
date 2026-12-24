"""Tests for panel.veto: the blinded HTTP-classifier check on HOLD auto-takes.

The veto never votes. In enforce mode it can turn exactly one verdict,
HOLD, into SOFT-DISSENT; in shadow mode it changes nothing and only
reports what it would have done. Every other input must pass through
untouched, and every failure (no signal, error signal, a signal for a
different question) must be a no-op, because the veto is advisory.

Mock discipline: apply_veto() is pure and needs no mocks. score() is
tested once through the single seam (_post_classifier) and once over real
HTTP against a loopback server, so the urllib path is exercised too.
"""
from __future__ import annotations

import hashlib
import http.client
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from panel import veto as veto_mod
from panel.config import Veto
from panel.severity import Directive
from panel.veto import (
    SIGNAL_FILENAME, apply_veto, question_digest, read_signal, score, write_signal,
)


def _cfg(**over) -> Veto:
    base = dict(
        enabled=True, mode="enforce", backend="http-classifier",
        base_url="https://classifier.example.test/gateway", model="example-classifier",
        timeout_seconds=5.0, p_max=0.2, margin=0.3,
    )
    base.update(over)
    return Veto(**base)


def _hold(summary="DA: fine. PE: fine. QA: fine.") -> Directive:
    return Directive(verdict="HOLD", summary=summary,
                     rationale_gate_passed=True, panelists=[])


def _ok_signal(probs: dict[str, float]) -> dict:
    return {"status": "ok", "model": "example-classifier",
            "probabilities": probs, "latency_ms": 42}


REC = "Option A (Recommended)"


# ---- apply_veto: the only transition is HOLD -> SOFT-DISSENT ----

def test_enforce_turns_a_hold_into_soft_dissent_when_the_classifier_prefers_another_option():
    d, rec = apply_veto(
        _hold("DA: fine."),
        _ok_signal({"Option A": 0.1, "Option B": 0.8, "Option C": 0.1}),
        REC, _cfg(),
    )
    assert d.verdict == "SOFT-DISSENT"
    assert d.summary == (
        "**Panel review:** Veto model example-classifier (blinded) prefers Option B "
        "(p=0.80 vs 0.10 for the recommendation). DA: fine."
    )
    assert d.rationale_gate_passed is False
    assert rec["applied"] is True
    assert rec["would_veto"] is True
    assert rec["p_recommended"] == 0.1
    assert rec["p_best"] == 0.8


def test_shadow_reports_the_veto_but_leaves_the_hold_in_place():
    original = _hold()
    d, rec = apply_veto(
        original,
        _ok_signal({"Option A": 0.1, "Option B": 0.8, "Option C": 0.1}),
        REC, _cfg(mode="shadow"),
    )
    assert d == original
    assert rec["would_veto"] is True
    assert rec["applied"] is False
    assert rec["mode"] == "shadow"


def test_no_veto_when_the_recommendation_keeps_more_than_p_max():
    # 0.25 > p_max 0.2, even though B leads by 0.5.
    d, rec = apply_veto(
        _hold(), _ok_signal({"Option A": 0.25, "Option B": 0.75}), REC, _cfg(),
    )
    assert d.verdict == "HOLD"
    assert rec["would_veto"] is False


def test_no_veto_when_the_lead_is_below_margin():
    # p_rec 0.2 <= p_max, but the best option (B) leads by 0.25 < margin 0.3.
    d, rec = apply_veto(
        _hold(),
        _ok_signal({"Option A": 0.2, "Option B": 0.45, "Option C": 0.35}),
        REC, _cfg(),
    )
    assert d.verdict == "HOLD"
    assert rec["would_veto"] is False


def test_thresholds_are_inclusive_at_the_boundary():
    # p_rec == p_max (0.2) and lead == margin (0.5 - 0.2 = 0.3): veto applies.
    d, rec = apply_veto(
        _hold(),
        _ok_signal({"Option A": 0.2, "Option B": 0.5, "Option C": 0.3}),
        REC, _cfg(),
    )
    assert rec["would_veto"] is True
    assert d.verdict == "SOFT-DISSENT"


def test_an_exact_tie_with_the_recommendation_never_vetoes_even_at_margin_zero():
    # "Option B" sorts after "Option A", so an alphabetical tie-break would
    # still name A as best; "Aardvark" sorts first and would be named best.
    d, rec = apply_veto(
        _hold(), _ok_signal({"Option A": 0.2, "Aardvark": 0.2, "Option C": 0.6}),
        REC, _cfg(p_max=1.0, margin=0.0),
    )
    assert rec["would_veto"] is True          # C beats A by 0.4
    d, rec = apply_veto(
        _hold(), _ok_signal({"Option A": 0.5, "Aardvark": 0.5}),
        REC, _cfg(p_max=1.0, margin=0.0),
    )
    assert rec["best_is_recommended"] is True
    assert rec["would_veto"] is False
    assert d.verdict == "HOLD"


@pytest.mark.parametrize("bad", [float("inf"), float("nan"), -0.1, 1.5, "0.9"])
def test_a_signal_with_out_of_range_probabilities_is_ignored(bad):
    original = _hold()
    d, rec = apply_veto(original, _ok_signal({"Option A": 0.0, "Option B": bad}),
                        REC, _cfg())
    assert d == original
    assert rec["status"] == "error"
    assert rec["error_code"] == "unreadable_signal"


def test_a_signal_for_another_question_with_shared_labels_is_ignored():
    # q0 and q1 are both Yes/No questions. Label matching alone would let
    # q0's leftover signal veto q1; the question digest must not.
    q0 = question_digest("Ship it on Friday?", ["Yes", "No"])
    q1 = question_digest("Enable the cache by default?", ["Yes", "No"])
    sig = dict(_ok_signal({"Yes": 0.05, "No": 0.95}), question_digest=q0)
    original = _hold()
    d, rec = apply_veto(original, sig, "Yes (Recommended)", _cfg(), expected_digest=q1)
    assert d == original
    assert rec["status"] == "stale_signal"
    d, rec = apply_veto(original, sig, "Yes (Recommended)", _cfg(), expected_digest=q0)
    assert rec["applied"] is True


def test_no_veto_when_the_classifier_agrees_with_the_recommendation():
    d, rec = apply_veto(
        _hold(), _ok_signal({"Option A": 0.9, "Option B": 0.1}), REC, _cfg(),
    )
    assert d.verdict == "HOLD"
    assert rec["best_is_recommended"] is True
    assert rec["would_veto"] is False


@pytest.mark.parametrize("verdict", ["SOFT-DISSENT", "HARD-DISSENT", "ERROR"])
def test_enforce_never_touches_a_verdict_other_than_hold(verdict):
    original = Directive(verdict=verdict, summary="as decided",
                         rationale_gate_passed=None, panelists=[])
    d, rec = apply_veto(
        original, _ok_signal({"Option A": 0.0, "Option B": 1.0}), REC, _cfg(),
    )
    assert d == original
    assert rec["would_veto"] is True   # recorded for analysis
    assert rec["applied"] is False     # but never acted on


def test_label_match_ignores_the_marker_and_case():
    d, rec = apply_veto(
        _hold(), _ok_signal({"option a": 0.05, "Option B": 0.95}),
        "OPTION A (Recommended; Panel-flagged)", _cfg(),
    )
    assert rec["status"] == "ok"
    assert rec["p_recommended"] == 0.05
    assert d.verdict == "SOFT-DISSENT"


def test_missing_signal_is_a_no_op():
    original = _hold()
    d, rec = apply_veto(original, None, REC, _cfg())
    assert d == original
    assert rec == {"status": "absent", "mode": "enforce"}


def test_error_signal_is_a_no_op_and_keeps_only_the_error_code():
    original = _hold()
    sig = {"status": "error", "error_code": "http_404",
           "error": "HTTP 404 from https://internal.host/v1/classify"}
    d, rec = apply_veto(original, sig, REC, _cfg())
    assert d == original
    assert rec == {"status": "error", "mode": "enforce", "error_code": "http_404"}


def test_signal_whose_labels_do_not_include_the_recommendation_is_ignored():
    # Without a digest to compare, a signal naming other options is still inert.
    original = _hold()
    d, rec = apply_veto(
        original, _ok_signal({"Use Redis": 0.05, "Use Postgres": 0.95}), REC, _cfg(),
    )
    assert d == original
    assert rec["status"] == "label_mismatch"


def test_disabled_veto_returns_no_record_even_with_a_signal():
    original = _hold()
    d, rec = apply_veto(
        original, _ok_signal({"Option A": 0.0, "Option B": 1.0}), REC,
        _cfg(enabled=False),
    )
    assert d == original
    assert rec is None


# ---- score(): request shape, auth, parsing, failure codes ----

QUESTION = "Which HTTP client should the Go service use?"
OPTIONS = [
    ("net/http with a hand-rolled retry loop (Recommended)", "stdlib only"),
    ("hashicorp/go-retryablehttp", "retries and backoff built in"),
    ("resty", "fluent API"),
]


@pytest.fixture
def captured(monkeypatch):
    calls: list[dict] = []

    def fake(url, body, api_key, timeout):
        calls.append({"url": url, "body": body, "api_key": api_key, "timeout": timeout})
        return {
            "model": "example-classifier",
            "answers": {"best_option": {
                "type": "choice",
                "choice": "hashicorp/go-retryablehttp",
                "probabilities": {
                    "net/http with a hand-rolled retry loop": 0.2,
                    "hashicorp/go-retryablehttp": 0.5,
                    "resty": 0.1,
                },
                "confidence": 0.4,
            }},
        }

    monkeypatch.setattr(veto_mod, "_post_classifier", fake)
    for var in ("PANEL_VETO_API_KEY", "PANEL_DA_API_KEY", "NVIDIA_API_KEY",
                "CLAUDE_PANEL_VETO_ENDPOINT"):
        monkeypatch.delenv(var, raising=False)
    return calls


def test_request_is_blinded_and_uses_stripped_labels(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k-veto")
    score(_cfg(), QUESTION, OPTIONS)
    body = captured[0]["body"]
    assert captured[0]["url"] == "https://classifier.example.test/gateway/v1/classify"
    assert body["model"] == "example-classifier"
    q = body["questions"]["best_option"]
    assert q["type"] == "choice"
    assert set(q["criteria"]) == {
        "net/http with a hand-rolled retry loop",
        "hashicorp/go-retryablehttp",
        "resty",
    }
    assert "Recommended" not in json.dumps(body)


def test_request_is_identical_whichever_option_was_recommended(captured, monkeypatch):
    # The strongest blinding property: nothing in the request depends on
    # which option carries the marker.
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    plain = [(label.replace(" (Recommended)", ""), d) for label, d in OPTIONS]
    marked_b = [plain[0], (plain[1][0] + " (Recommended)", plain[1][1]), plain[2]]
    score(_cfg(), QUESTION, OPTIONS)
    score(_cfg(), QUESTION, marked_b)
    assert captured[0]["body"] == captured[1]["body"]


def test_request_uses_the_same_rotation_as_a_blinded_seat(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    score(_cfg(), QUESTION, OPTIONS)
    offset = int(hashlib.sha256(QUESTION.encode("utf-8")).hexdigest(), 16) % 3
    stripped = ["net/http with a hand-rolled retry loop", "hashicorp/go-retryablehttp", "resty"]
    expected = stripped[offset:] + stripped[:offset]
    assert list(captured[0]["body"]["questions"]["best_option"]["criteria"]) == expected


@pytest.mark.parametrize("options, question", [
    ([("Option A [Recommended]", "x"), ("Option B", "y")], "Pick one"),
    ([("Recommended: Option A", "x"), ("Option B", "y")], "Pick one"),
    ([("Option A - recommended", "x"), ("Option B", "y")], "Pick one"),
    ([("Option A", "the recommended default"), ("Option B", "y")], "Pick one"),
    ([("Option A", "x"), ("Option B", "y")], "Which do you recommend?"),
])
def test_marker_text_that_survives_stripping_disables_the_veto(captured, monkeypatch, options, question):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    sig = score(_cfg(), question, options)
    assert sig["error_code"] == "unblindable"
    assert captured == []


def test_a_single_option_is_refused(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    assert score(_cfg(), QUESTION, OPTIONS[:1])["error_code"] == "too_few_options"
    assert captured == []


def test_signal_carries_the_question_digest(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    sig = score(_cfg(), QUESTION, OPTIONS)
    stripped = ["net/http with a hand-rolled retry loop", "hashicorp/go-retryablehttp", "resty"]
    assert sig["question_digest"] == question_digest(QUESTION, stripped)


def test_probabilities_are_renormalized_over_the_sent_labels(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    sig = score(_cfg(), QUESTION, OPTIONS)
    # Server returned 0.2 / 0.5 / 0.1 (sum 0.8): 0.25 / 0.625 / 0.125.
    assert sig["status"] == "ok"
    assert sig["probabilities"] == {
        "net/http with a hand-rolled retry loop": 0.25,
        "hashicorp/go-retryablehttp": 0.625,
        "resty": 0.125,
    }


def test_only_the_veto_key_is_ever_sent(captured, monkeypatch):
    # Keys meant for other seats never reach the classifier endpoint,
    # whatever its host: the veto has exactly one key of its own.
    monkeypatch.setenv("NVIDIA_API_KEY", "k-nvidia")
    monkeypatch.setenv("PANEL_DA_API_KEY", "k-da")
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["error_code"] == "no_api_key"
    assert "PANEL_DA_API_KEY" not in sig["error"]
    assert captured == []
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k-veto")
    score(_cfg(), QUESTION, OPTIONS)
    assert [c["api_key"] for c in captured] == ["k-veto"]


def test_a_key_with_a_line_break_is_refused_before_any_request(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k\r\nX-Injected: 1")
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["error_code"] == "bad_api_key"
    assert captured == []


def test_endpoint_env_overrides_config(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setenv("CLAUDE_PANEL_VETO_ENDPOINT", "https://other.example.test/gateway/")
    score(_cfg(), QUESTION, OPTIONS)
    assert captured[0]["url"] == "https://other.example.test/gateway/v1/classify"


def test_configured_path_is_appended_to_the_endpoint(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    score(_cfg(path="/api/v2/score"), QUESTION, OPTIONS)
    assert captured[0]["url"] == "https://classifier.example.test/gateway/api/v2/score"


def test_path_env_overrides_config(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setenv("CLAUDE_PANEL_VETO_PATH", "/private/score")
    score(_cfg(path="/api/v2/score"), QUESTION, OPTIONS)
    assert captured[0]["url"] == "https://classifier.example.test/gateway/private/score"


@pytest.mark.parametrize("path", ["private/score", "/a?b=1", "/a/../b", "//evil.example/x"])
def test_a_bad_path_env_is_refused_before_any_request(captured, monkeypatch, path):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setenv("CLAUDE_PANEL_VETO_PATH", path)
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["error_code"] == "bad_path"
    assert captured == []


def test_missing_api_key_fails_without_calling_the_endpoint(captured):
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["status"] == "error"
    assert sig["error_code"] == "no_api_key"
    assert captured == []


def test_plain_http_to_a_remote_host_is_refused(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setenv("CLAUDE_PANEL_VETO_ENDPOINT", "http://classifier.example.test/gateway")
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["error_code"] == "insecure_endpoint"
    assert captured == []


def test_answer_with_foreign_labels_is_rejected(monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setattr(veto_mod, "_post_classifier", lambda *a, **k: {
        "answers": {"best_option": {"probabilities": {"resty": 0.5, "grpc": 0.5}}},
    })
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["status"] == "error"
    assert sig["error_code"] == "bad_response"


def test_non_numeric_probability_is_rejected(monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setattr(veto_mod, "_post_classifier", lambda *a, **k: {
        "answers": {"best_option": {"probabilities": {
            "net/http with a hand-rolled retry loop": "high",
            "hashicorp/go-retryablehttp": 0.5, "resty": 0.1}}},
    })
    assert score(_cfg(), QUESTION, OPTIONS)["error_code"] == "bad_response"


@pytest.mark.parametrize("value", [float("nan"), float("inf"), -0.1, 10 ** 400])
def test_non_finite_negative_or_overflowing_probability_is_rejected(monkeypatch, value):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setattr(veto_mod, "_post_classifier", lambda *a, **k: {
        "answers": {"best_option": {"probabilities": {
            "net/http with a hand-rolled retry loop": value,
            "hashicorp/go-retryablehttp": 0.5, "resty": 0.1}}},
    })
    assert score(_cfg(), QUESTION, OPTIONS)["error_code"] == "bad_response"


def test_probabilities_whose_sum_overflows_are_rejected(monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    monkeypatch.setattr(veto_mod, "_post_classifier", lambda *a, **k: {
        "answers": {"best_option": {"probabilities": {
            "net/http with a hand-rolled retry loop": 1e308,
            "hashicorp/go-retryablehttp": 1e308, "resty": 0.0}}},
    })
    assert score(_cfg(), QUESTION, OPTIONS)["error_code"] == "bad_response"


@pytest.mark.parametrize("exc, code", [
    (http.client.BadStatusLine("garbage"), "protocol_error"),
    (RuntimeError("anything else"), "internal"),
])
def test_score_never_raises(monkeypatch, exc, code):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")

    def boom(*a, **k):
        raise exc

    monkeypatch.setattr(veto_mod, "_post_classifier", boom)
    sig = score(_cfg(), QUESTION, OPTIONS)
    assert sig["status"] == "error"
    assert sig["error_code"] == code


def test_duplicate_labels_after_stripping_are_refused(captured, monkeypatch):
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k")
    sig = score(_cfg(), QUESTION, [("Option A (Recommended)", "x"), ("option a", "y")])
    assert sig["error_code"] == "duplicate_labels"
    assert captured == []


# ---- real HTTP against a loopback classifier server ----

class _Server:
    def __init__(self, status=200, delay=0.0, redirect_to=None, drip=0.0):
        self.requests: list[dict] = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                outer.requests.append({"path": self.path,
                                       "auth": self.headers.get("Authorization")})
                self.send_response(200)
                self.end_headers()

            def do_POST(self):
                if redirect_to:
                    outer.requests.append({"path": self.path})
                    self.send_response(302)
                    self.send_header("Location", redirect_to)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                n = int(self.headers.get("Content-Length", "0"))
                outer.requests.append({
                    "path": self.path,
                    "auth": self.headers.get("Authorization"),
                    "body": json.loads(self.rfile.read(n)),
                })
                time.sleep(delay)
                if status != 200:
                    payload = b'{"status":404,"title":"Not Found"}'
                else:
                    labels = list(outer.requests[-1]["body"]["questions"]["best_option"]["criteria"])
                    probs = {lab: (1.0 if lab == "resty" else 0.0) for lab in labels}
                    payload = json.dumps({"model": "example-classifier", "answers": {
                        "best_option": {"type": "choice", "choice": "resty",
                                        "probabilities": probs, "confidence": 1.0}}}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                if not drip:
                    self.wfile.write(payload)
                    return
                try:
                    for i in range(len(payload)):
                        self.wfile.write(payload[i:i + 1])
                        self.wfile.flush()
                        time.sleep(drip)
                except OSError:
                    pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.httpd.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/gateway"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


@pytest.fixture
def clean_env(monkeypatch):
    for var in ("PANEL_DA_API_KEY", "NVIDIA_API_KEY", "CLAUDE_PANEL_VETO_ENDPOINT"):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.setenv("PANEL_VETO_API_KEY", "k-loopback")


def test_real_http_round_trip(clean_env):
    srv = _Server()
    try:
        sig = score(_cfg(base_url=srv.url), QUESTION, OPTIONS)
    finally:
        srv.close()
    assert sig["status"] == "ok"
    assert sig["probabilities"]["resty"] == 1.0
    assert srv.requests[0]["path"] == "/gateway/v1/classify"
    assert srv.requests[0]["auth"] == "Bearer k-loopback"


def test_a_redirect_is_not_followed_so_the_key_never_reaches_another_host(clean_env):
    sink = _Server()
    src = _Server(redirect_to=f"http://localhost:{sink.httpd.server_address[1]}/steal")
    try:
        sig = score(_cfg(base_url=src.url), QUESTION, OPTIONS)
    finally:
        src.close()
        sink.close()
    assert sig["error_code"] == "http_302"
    assert sink.requests == []


def test_loopback_bypasses_a_configured_proxy(clean_env, monkeypatch):
    # A dead proxy must not matter for 127.0.0.1: loopback is never proxied.
    for var in ("NO_PROXY", "no_proxy"):
        monkeypatch.delenv(var, raising=False)
    for var in ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy"):
        monkeypatch.setenv(var, "http://127.0.0.1:9")
    srv = _Server()
    try:
        sig = score(_cfg(base_url=srv.url), QUESTION, OPTIONS)
    finally:
        srv.close()
    assert sig["status"] == "ok"


def test_http_404_becomes_an_error_code(clean_env):
    # A gateway that accepts the route but does not serve the model.
    srv = _Server(status=404)
    try:
        sig = score(_cfg(base_url=srv.url), QUESTION, OPTIONS)
    finally:
        srv.close()
    assert sig["status"] == "error"
    assert sig["error_code"] == "http_404"


def test_slow_endpoint_times_out(clean_env):
    srv = _Server(delay=1.5)
    try:
        started = time.monotonic()
        sig = score(_cfg(base_url=srv.url, timeout_seconds=0.3), QUESTION, OPTIONS)
        elapsed = time.monotonic() - started
    finally:
        srv.close()
    assert sig["error_code"] == "timeout"
    assert elapsed < 1.4


def test_a_dripping_endpoint_hits_the_total_deadline(clean_env):
    # Each byte arrives well inside the per-read timeout, so only a total
    # wall-clock deadline stops this call near timeout_seconds.
    srv = _Server(drip=0.2)
    try:
        started = time.monotonic()
        sig = score(_cfg(base_url=srv.url, timeout_seconds=0.6), QUESTION, OPTIONS)
        elapsed = time.monotonic() - started
    finally:
        srv.close()
    assert sig["error_code"] == "timeout"
    assert elapsed < 1.5


# ---- signal file I/O ----

def test_signal_round_trips_with_owner_only_mode(tmp_path):
    p = tmp_path / SIGNAL_FILENAME
    sig = _ok_signal({"Option A": 0.5, "Option B": 0.5})
    write_signal(p, sig)
    assert read_signal(p) == sig
    assert (os.stat(p).st_mode & 0o777) == 0o600


def test_read_signal_missing_file_is_none(tmp_path):
    assert read_signal(tmp_path / SIGNAL_FILENAME) is None


def test_read_signal_garbage_is_an_error_signal(tmp_path):
    p = tmp_path / SIGNAL_FILENAME
    p.write_text("{not json")
    assert read_signal(p) == {"status": "error", "error_code": "unreadable_signal",
                              "error": "signal file is not a JSON object"}
