#!/usr/bin/env python3
"""Lint OpenClaw configuration for unsafe security overrides.

Run before deploy to catch dangerous settings:
    python3 scripts/lint_openclaw_config.py scripts/userdata.sh

Or lint a standalone JSON config:
    python3 scripts/lint_openclaw_config.py /etc/openclaw/config/openclaw.json
"""

import json
import re
import sys


CHECKS = [
    # (json_path, bad_values, description)
    (
        "gateway.controlUi.allowInsecureAuth",
        [True],
        "CRITICAL: allowInsecureAuth is enabled -- disables HTTPS auth requirement",
    ),
    (
        "gateway.controlUi.dangerouslyDisableDeviceAuth",
        [True],
        "CRITICAL: device auth is disabled -- anyone on the network can access Control UI",
    ),
    (
        "gateway.controlUi.dangerouslyAllowHostHeaderOriginFallback",
        [True],
        "HIGH: host header origin fallback enabled -- CSRF risk",
    ),
    (
        "tools.exec.security",
        ["allow", "prompt"],
        "CRITICAL: exec security is not 'deny' -- shell execution is possible",
    ),
    (
        "tools.elevated.enabled",
        [True],
        "CRITICAL: elevated tools are enabled -- agents can bypass restrictions",
    ),
    (
        "tools.profile",
        ["full", "all"],
        "HIGH: tools profile is too permissive -- use 'messaging' or a custom minimal profile",
    ),
    (
        "agents.defaults.sandbox.mode",
        ["off", "none"],
        "CRITICAL: sandbox is disabled -- agents can execute arbitrary code on host",
    ),
    (
        "agents.defaults.sandbox.docker.network",
        ["host", "bridge"],
        "HIGH: sandbox containers have network access -- use 'none'",
    ),
    (
        "agents.defaults.sandbox.docker.dangerouslyAllowReservedContainerTargets",
        [True],
        "CRITICAL: sandbox can target reserved containers",
    ),
    (
        "agents.defaults.sandbox.docker.dangerouslyAllowExternalBindSources",
        [True],
        "CRITICAL: sandbox can bind-mount external paths",
    ),
    (
        "agents.defaults.sandbox.docker.dangerouslyAllowContainerNamespaceJoin",
        [True],
        "CRITICAL: sandbox can join other container namespaces",
    ),
    (
        "browser.ssrfPolicy.dangerouslyAllowPrivateNetwork",
        [True],
        "CRITICAL: browser SSRF protection disabled -- agents can reach internal services",
    ),
    (
        "discovery.mdns.mode",
        ["on", "auto"],
        "MEDIUM: mDNS discovery is enabled -- instance is discoverable on network",
    ),
    (
        "channels.telegram.dmPolicy",
        ["open"],
        "HIGH: Telegram DM policy is open -- anyone can message the bot",
    ),
    (
        "channels.slack.dmPolicy",
        ["open"],
        "HIGH: Slack DM policy is open -- anyone can message the bot",
    ),
    (
        "gateway.auth.mode",
        ["none", "open"],
        "CRITICAL: gateway auth is disabled or open",
    ),
]


def resolve_path(obj: dict, path: str):
    """Resolve a dotted path in a nested dict. Returns (found, value)."""
    keys = path.split(".")
    current = obj
    for key in keys:
        if not isinstance(current, dict) or key not in current:
            return False, None
        current = current[key]
    return True, current


def lint_config(config: dict) -> list[str]:
    """Run all checks against a config dict. Returns list of findings."""
    findings = []
    for path, bad_values, description in CHECKS:
        found, value = resolve_path(config, path)
        if found and value in bad_values:
            findings.append(f"  FAIL: {description} (current: {value!r})")

    # Check for missing critical settings
    critical_missing = [
        ("gateway.auth.mode", "gateway auth mode not configured"),
        ("tools.exec.security", "exec security policy not set"),
        ("logging.redactSensitive", "sensitive data redaction not configured"),
    ]
    for path, desc in critical_missing:
        found, _ = resolve_path(config, path)
        if not found:
            findings.append(f"  WARN: {desc} -- add '{path}' to config")

    return findings


def extract_json_from_userdata(path: str) -> dict | None:
    """Extract the openclaw.json config from a userdata.sh heredoc."""
    with open(path) as f:
        content = f.read()
    # Find the openclaw.json heredoc
    match = re.search(
        r"cat\s*>\s*/etc/openclaw/config/openclaw\.json\s*<<\s*(\w+)\n(.*?)\n\1",
        content,
        re.DOTALL,
    )
    if not match:
        return None
    json_text = match.group(2)
    # Replace shell variable references with placeholder strings
    json_text = re.sub(r"\$\{[^}]+\}", "SHELL_VARIABLE", json_text)
    return json.loads(json_text)


def main() -> int:
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <config.json | userdata.sh>")
        return 1

    path = sys.argv[1]

    if path.endswith(".sh"):
        config = extract_json_from_userdata(path)
        if config is None:
            print(f"ERROR: Could not extract openclaw.json from {path}")
            return 1
        print(f"Extracted OpenClaw config from {path}")
    else:
        with open(path) as f:
            config = json.load(f)
        print(f"Loaded OpenClaw config from {path}")

    findings = lint_config(config)

    if findings:
        print(f"\n{len(findings)} finding(s):\n")
        for finding in findings:
            print(finding)
        print()
        # Only fail on CRITICAL or FAIL findings
        if any("CRITICAL" in f or "FAIL" in f for f in findings):
            print("BLOCKED: Critical security issues found. Fix before deploying.")
            return 1
        print("WARN: Non-critical issues found. Review before deploying.")
        return 0
    else:
        print("\nAll checks passed.")
        return 0


if __name__ == "__main__":
    sys.exit(main())
