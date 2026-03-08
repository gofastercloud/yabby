# Sidecar Stack Design — OpenDeclawed

**Date:** 2026-03-08
**Status:** Approved

## Problem

OpenClaw runs as a single container with no LLM backend, no messaging tokens,
no outbound access, and no startup command. It needs a supporting sidecar stack
to function as an autonomous AI agent with Slack, Telegram, Gmail, and CalDAV
integration.

## Architecture

Five containers on EC2 t4g.small (2GB RAM, 2 vCPU), two Docker networks.

### Containers

| Service | Image | Internal IP | Egress IP | Outbound Ports |
|---------|-------|-------------|-----------|----------------|
| openclaw | ghcr.io/openclaw/openclaw:v0.25-stable | 172.27.0.10 | 172.28.0.10 | 443, 993 |
| litellm | ghcr.io/berriai/litellm:main-stable | 172.27.0.20 | 172.28.0.20 | 443 + IMDS |
| blocky | spx01/blocky:v0.24 | 172.27.0.53 | 172.28.0.53 | 443 |
| searxng | searxng/searxng:latest | 172.27.0.30 | 172.28.0.30 | 443 |
| egress-firewall | alpine:3.19 | — | host | NET_ADMIN |

### Networks

- `openclaw-internal` (172.27.0.0/24, `internal: true`) — inter-container only
- `openclaw-egress` (172.28.0.0/24) — filtered internet access

### Data Flow

```
User -> ALB (Cognito) -> 127.0.0.1:18789 -> OpenClaw
  OpenClaw -> litellm:4000 -> Bedrock (claude-sonnet via instance role)
  OpenClaw -> searxng:8080 -> search engines (via egress)
  OpenClaw -> api.slack.com (direct, filtered by Blocky)
  OpenClaw -> api.telegram.org (direct, filtered by Blocky)
  OpenClaw -> imap.gmail.com:993 (direct, filtered by Blocky)
```

## Iptables Rules (DOCKER-USER chain)

Rebuilt every 5s by egress-firewall sidecar. Order matters.

1. ACCEPT established/related
2. ACCEPT LiteLLM (172.28.0.20) -> IMDS (169.254.169.254)
3. DROP OpenClaw (172.28.0.10) -> link-local (169.254.0.0/16)
4. DROP OpenClaw -> RFC1918 (10.0.0.0/8, 192.168.0.0/16)
5. DROP OpenClaw -> port 53 UDP/TCP (force Blocky DNS)
6. DROP OpenClaw -> known DoH IPs (1.1.1.1, 8.8.8.8, 9.9.9.9, etc)
7. ACCEPT Blocky (172.28.0.53) -> port 443
8. ACCEPT LiteLLM (172.28.0.20) -> port 443
9. ACCEPT SearXNG (172.28.0.30) -> port 443
10. ACCEPT OpenClaw (172.28.0.10) -> port 443, 993
11. DROP all other egress from docker+
12. RETURN

## DNS (Blocky)

- Upstream: DoH via Cloudflare + Quad9
- Denylists: threats (StevenBlack, URLhaus, PhishingArmy), cryptomining, DoH-bypass
- DoH-bypass denylist: cloudflare-dns.com, dns.google, dns.quad9.net, etc
- All containers use dns: 172.27.0.53

## Secrets

- Fetched from Secrets Manager at boot by host userdata
- Written to /etc/openclaw/.env (0600, openclaw:openclaw)
- Injected into OpenClaw container via env_file
- Tokens: Slack, Telegram, Gmail IMAP, CalDAV, Google OAuth

## OpenClaw Tool Policy

- Removed: web_search, web_browse
- Added: SearXNG skill (http://searxng:8080/search?format=json)
- Kept: messages_send, messages_read, contacts_list, contacts_read,
  calendar_read, notes_read, notes_write
- Blocked: exec, shell, gateway, cron, sessions, skills_install, skills_remove

## Resource Budget

| Service | Memory | CPU |
|---------|--------|-----|
| openclaw | 1024MB | 1.0 |
| litellm | 256MB | 0.25 |
| blocky | 64MB | 0.1 |
| searxng | 256MB | 0.25 |
| egress-firewall | 32MB | 0.05 |
| **Total** | **1632MB** | **1.65** |

## Files Modified

- `scripts/userdata.sh` — major rewrite (sidecar compose, secrets fetch,
  iptables, Blocky config, LiteLLM config, SearXNG config, startup)
- No new CDK stacks required
