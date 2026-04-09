# Security Policy

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Email: security@[your-domain] (replace with your contact before publishing)

We aim to respond within 48 hours and ship a fix within 7 days for critical issues.

## Security Architecture

OpenDeclawed is built with defence-in-depth across nine layers:

| Layer | Implementation |
|-------|---------------|
| Container hardening | `read_only`, `no-new-privileges`, `cap_drop: ALL`, memory limits |
| Network segmentation | Internal network (no internet) + egress network (filtered) |
| DNS firewall | Blocky with threat/crypto/ad denylists, strict allowlist |
| Egress firewall | iptables DOCKER-USER chain: per-container port/IP/protocol rules |
| Tool policy | OpenClaw deny-by-default: no exec, no browser, no skill install |
| Prompt injection mitigations | SOUL.md trust hierarchy, content boundary markers, confirmation gates |
| Supply chain | SHA256-pinned Docker images, 14-day dep age gate, Grype scanning |
| Credential isolation | Resend API key held by gateway only; CalDAV uses local htpasswd creds |
| Secrets management | macOS Keychain; nothing in .env files or env vars at rest |

## Known Threat Model

**In scope (mitigated):**
- Prompt injection via email/calendar content (SOUL.md directives + confirmation gates)
- Supply chain attacks on container images (SHA256 pinning)
- Ollama unauthenticated API access (localhost-only binding)
- Container escape → macOS (OrbStack VM layer + no-new-privileges)
- Credential exfiltration via malicious skills (no ClawHub, deny-by-default tool policy)

**Out of scope / accepted risk:**
- Physical access to the Mac Mini
- Compromise of the macOS host operating system
- Tailscale infrastructure compromise
- LLM model poisoning (use only official Ollama registry models)

## Hardening Checklist

Run after install and after major updates:

```bash
# Check Ollama is localhost-only
curl -s http://0.0.0.0:11434/api/version && echo "EXPOSED — fix OLLAMA_HOST" || echo "OK"

# Check no containers exposed to 0.0.0.0 — none should be, post Stalwart removal
docker ps --format '{{.Ports}}' | grep '0.0.0.0' && echo "EXPOSED — investigate" || echo "OK"

# Scan images for vulnerabilities
grype docker-compose.yml

# Check for secrets in repo
trufflehog git file://. --only-verified

# Verify OpenClaw version >= v2026.2.26 (CVE-2026-32922 fix)
docker exec openclaw-gateway openclaw --version
```

## CVE History (OpenClaw)

| CVE | CVSS | Fixed in | Notes |
|-----|------|----------|-------|
| CVE-2026-25253 "ClawBleed" | 8.8 | v2026.1.29 | RCE via WebSocket origin hijacking |
| CVE-2026-32922 | 9.9 | v2026.2.26 | Privilege escalation in token rotation |
| CVE-2026-32025 | High | v2026.2.0 | Auth bypass on loopback WebSocket |
| CVE-2026-30741 | — | v2026.1.15 | Prompt injection → code execution |

OpenDeclawed's architecture mitigates all of these: no internet exposure, no ClawHub skills, auth enabled, WebSocket origin validation configured.

Minimum safe OpenClaw version: **v2026.2.26**. Pin this in docker-compose.yml and update deliberately.
