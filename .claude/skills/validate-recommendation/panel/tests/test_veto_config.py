"""Tests for the optional `veto:` block in config.yml.

The block is opt-in: a config without it must load exactly as before,
with the veto disabled. When present it is validated at load time so a
typo surfaces in `lint-config`, not as a silent no-op at dispatch time.
"""
from __future__ import annotations

import textwrap

import pytest

from panel.config import ConfigError, load_config

PANEL = """
version: 1
panelists:
  - id: da
    role: DA
    enabled: true
    backend: nat-nim
    model: test-model
"""


def _write(tmp_path, veto_yaml: str = ""):
    p = tmp_path / "config.yml"
    p.write_text(textwrap.dedent(PANEL).strip() + "\n" + textwrap.dedent(veto_yaml))
    return p


def test_no_veto_block_means_disabled_shadow(tmp_path):
    cfg = load_config(_write(tmp_path))
    assert cfg.veto.enabled is False
    assert cfg.veto.mode == "shadow"


def test_full_block_is_parsed(tmp_path):
    cfg = load_config(_write(tmp_path, """
        veto:
          enabled: true
          mode: enforce
          backend: http-classifier
          base_url: https://classifier.example.test/gateway
          model: example-classifier
          timeout_seconds: 4
          p_max: 0.15
          margin: 0.4
    """))
    v = cfg.veto
    assert (v.enabled, v.mode, v.backend) == (True, "enforce", "http-classifier")
    assert v.base_url == "https://classifier.example.test/gateway"
    assert v.model == "example-classifier"
    assert (v.timeout_seconds, v.p_max, v.margin) == (4.0, 0.15, 0.4)


@pytest.mark.parametrize("snippet, message", [
    ("mode: always", r"veto\.mode"),
    ("backend: chat", r"veto\.backend"),
    ("p_max: 1.5", r"veto\.p_max"),
    ("margin: -0.1", r"veto\.margin"),
    ("timeout_seconds: 0", r"veto\.timeout_seconds"),
    ("timeout_seconds: 120", r"veto\.timeout_seconds"),
    ("base_url: http://classifier.example.test", r"https"),
    ("base_url: https://user:secret@classifier.example.test", r"credentials"),
    ('enabled: "false"', r"veto\.enabled"),
    ("mode: [enforce]", r"veto\.mode"),
    ("p_max: true", r"veto\.p_max"),
    ("model: 7", r"veto\.model"),
])
def test_invalid_values_are_rejected(tmp_path, snippet, message):
    path = _write(tmp_path, f"""
        veto:
          enabled: true
          model: example-classifier
          base_url: https://classifier.example.test
          {snippet}
    """)
    with pytest.raises(ConfigError, match=message):
        load_config(path)


def test_enabled_veto_requires_a_model(tmp_path):
    path = _write(tmp_path, """
        veto:
          enabled: true
          base_url: https://classifier.example.test
    """)
    with pytest.raises(ConfigError, match=r"veto\.model"):
        load_config(path)


def test_loopback_http_is_allowed_for_a_local_server(tmp_path):
    cfg = load_config(_write(tmp_path, """
        veto:
          enabled: true
          model: example-classifier
          base_url: http://127.0.0.1:8000
    """))
    assert cfg.veto.base_url == "http://127.0.0.1:8000"


def test_empty_base_url_loads_because_the_endpoint_can_come_from_env(tmp_path):
    cfg = load_config(_write(tmp_path, """
        veto:
          enabled: true
          model: example-classifier
    """))
    assert cfg.veto.base_url == ""


def test_veto_does_not_count_toward_the_odd_n_panel(tmp_path):
    # N=1 panel plus an enabled veto must still load: the veto never votes.
    cfg = load_config(_write(tmp_path, """
        veto:
          enabled: true
          model: example-classifier
          base_url: https://classifier.example.test
    """))
    assert [p.id for p in cfg.panelists if p.enabled] == ["da"]
    assert cfg.veto.enabled is True


@pytest.mark.parametrize("block", ["veto: true", "veto: [1]", "veto: off"])
def test_a_veto_block_that_is_not_a_mapping_is_a_config_error(tmp_path, block):
    p = tmp_path / "config.yml"
    p.write_text(textwrap.dedent(PANEL).strip() + "\n" + block + "\n")
    with pytest.raises(ConfigError, match=r"veto"):
        load_config(p)


def test_path_defaults_to_v1_classify(tmp_path):
    cfg = load_config(_write(tmp_path, """
        veto:
          enabled: false
    """))
    assert cfg.veto.path == "/v1/classify"


def test_path_is_configurable(tmp_path):
    cfg = load_config(_write(tmp_path, """
        veto:
          path: /api/v2/score
    """))
    assert cfg.veto.path == "/api/v2/score"


@pytest.mark.parametrize("path", [
    "v1/classify",           # no leading slash: would glue onto the host
    "/v1/classify?x=1",      # a query string is not a path
    "/v1/classify#frag",
    "/v1/../admin",          # no traversal out of the gateway prefix
    "/v1/clas sify",
    "//other.example/v1",    # a network-path reference names another host
    "",
])
def test_bad_path_is_rejected(tmp_path, path):
    with pytest.raises(ConfigError, match=r"veto\.path"):
        load_config(_write(tmp_path, f"""
            veto:
              path: "{path}"
        """))
