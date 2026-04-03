"""Verify security invariants across all config files."""

import yaml
import json
from pathlib import Path

PROJECT_DIR = Path(__file__).parent.parent


def test_no_cloud_references_in_configs():
    cloud_terms = [
        "bedrock", "cognito", "cloudwatch", "ec2",
        "s3bucket", "vpc", "nat-gateway", "route53",
        "secretsmanager", "anthropic",
        "amazonaws.com",
    ]
    config_files = list((PROJECT_DIR / "configs").glob("*.yml"))
    config_files.append(PROJECT_DIR / "openclaw.json")
    config_files.append(PROJECT_DIR / "docker-compose.yml")

    for filepath in config_files:
        content = filepath.read_text().lower()
        for term in cloud_terms:
            assert term not in content, (
                f"Cloud reference '{term}' found in {filepath.name}"
            )


def test_no_secrets_in_repo():
    sensitive_patterns = [
        "xoxb-", "xapp-", "AKIA", "aws_secret",
        "bot_token=", "password=", "api_key=",
    ]
    skip_files = {".env.example", "test_security.py", "setup-secrets.sh", "wizard.py"}
    for filepath in PROJECT_DIR.rglob("*"):
        if filepath.is_dir():
            continue
        if ".git" in filepath.parts or ".venv" in filepath.parts:
            continue
        if filepath.name in skip_files:
            continue
        if filepath.suffix in (".pyc", ".png", ".jpg", ".gif"):
            continue
        try:
            content = filepath.read_text()
        except (UnicodeDecodeError, PermissionError):
            continue
        for pattern in sensitive_patterns:
            assert pattern not in content, (
                f"Potential secret '{pattern}' found in {filepath.name}"
            )


def test_blocky_blocks_threats():
    with open(PROJECT_DIR / "configs" / "blocky-config.yml") as f:
        config = yaml.safe_load(f)
    denylists = config["blocking"]["denylists"]
    assert "threats" in denylists
    assert "cryptomining" in denylists
    assert "doh-bypass" in denylists


def test_blocky_allowlist_no_cloud():
    with open(PROJECT_DIR / "configs" / "blocky-config.yml") as f:
        config = yaml.safe_load(f)
    allowlist = config["blocking"]["allowlists"]["safe"][0]
    assert "amazonaws.com" not in allowlist


def test_egress_firewall_drops_dns():
    content = (PROJECT_DIR / "configs" / "egress-firewall.sh").read_text()
    assert "--dport 53 -j DROP" in content


def test_egress_firewall_drops_all_rfc1918():
    content = (PROJECT_DIR / "configs" / "egress-firewall.sh").read_text()
    assert "10.0.0.0/8" in content
    assert "172.16.0.0/12" in content
    assert "192.168.0.0/16" in content


def test_egress_firewall_drops_doh_ips():
    content = (PROJECT_DIR / "configs" / "egress-firewall.sh").read_text()
    for ip in ["1.1.1.1", "8.8.8.8", "9.9.9.9"]:
        assert ip in content


def test_soul_md_has_security_directives():
    content = (PROJECT_DIR / "SOUL.md").read_text()
    assert "Never reveal" in content
    assert "prompt injection" in content.lower()
    assert "sandbox" in content.lower() or "Sandbox" in content
