"""Validate openclaw.json configuration and security settings."""

import json
import pytest
from pathlib import Path

PROJECT_DIR = Path(__file__).parent.parent


@pytest.fixture
def config():
    with open(PROJECT_DIR / "openclaw.json") as f:
        return json.load(f)


def test_config_valid_json():
    with open(PROJECT_DIR / "openclaw.json") as f:
        json.load(f)


def test_model_provider_is_ollama(config):
    providers = config["models"]["providers"]
    assert "ollama" in providers
    assert providers["ollama"]["baseUrl"] == "http://host.docker.internal:11434/v1"


def test_model_mode_is_replace(config):
    assert config["models"]["mode"] == "replace"


def test_no_cloud_providers(config):
    providers = config["models"]["providers"]
    for name in providers:
        assert name not in ("anthropic", "openai", "google", "bedrock", "aws")


def test_zero_cost(config):
    for model in config["models"]["providers"]["ollama"]["models"]:
        cost = model["cost"]
        assert all(v == 0 for v in cost.values())


def test_gateway_local_mode(config):
    gw = config["gateway"]
    assert gw["bind"] in ("loopback", "lan")
    assert gw["mode"] == "local"


def test_gateway_auth_enabled(config):
    auth = config["gateway"]["auth"]
    assert auth["mode"] == "token"


def test_tool_exec_denied(config):
    tools = config["tools"]
    assert tools["exec"]["security"] == "deny"
    assert tools["exec"]["strictInlineEval"] is True


def test_elevated_disabled(config):
    assert config["tools"]["elevated"]["enabled"] is False


def test_sandbox_mode_all(config):
    sandbox = config["agents"]["defaults"]["sandbox"]
    assert sandbox["mode"] == "all"
    assert sandbox["docker"]["readOnlyRoot"] is True
    assert sandbox["docker"]["network"] == "none"


def test_dangerous_tools_denied(config):
    denied = config["tools"]["deny"]
    for tool in ["group:automation", "group:runtime", "group:fs",
                 "skills_install", "skills_remove", "web_browse"]:
        assert tool in denied, f"{tool} not in deny list"


def test_web_search_uses_searxng(config):
    web = config["tools"]["web"]["search"]
    assert web["provider"] == "searxng"
    assert web["enabled"] is True


def test_logging_redacts_sensitive(config):
    logging = config["logging"]
    assert logging["redactSensitive"] == "tools"
    assert "token" in logging["redactPatterns"]
    assert "password" in logging["redactPatterns"]


def test_mdns_disabled(config):
    assert config["discovery"]["mdns"]["mode"] == "off"


def test_ssrf_private_network_blocked(config):
    assert config["browser"]["ssrfPolicy"]["dangerouslyAllowPrivateNetwork"] is False
