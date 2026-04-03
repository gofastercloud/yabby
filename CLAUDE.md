# CLAUDE.md — OpenDeclawed

## Overview

OpenDeclawed deploys and hardens [OpenClaw](https://github.com/openclaw/openclaw) as a local AI agent on Apple Silicon. Runs entirely on-device with no cloud dependencies.

- **LLM:** Gemma 4 26B MoE via Ollama (native MLX, q4_0 KV cache, flash attention)
- **Runtime:** OrbStack / Docker Compose sidecar stack
- **Security:** 8-layer hardening (containers, network, DNS, egress, tool policy, sandbox, supply chain, SOUL.md)
- **Monitoring:** Dozzle log viewer (localhost:9999), 5-minute health check cron with Slack alerts
- **Agent features:** Heartbeat (30min proactive check-ins), memory flush/compaction, SearXNG web search

## Quick Start

```bash
# First-time: configure secrets interactively
scripts/setup-secrets.sh

# Start everything (Ollama + Docker sidecar stack)
scripts/start.sh

# Verify all services healthy
scripts/health-check.sh

# Stop everything
scripts/stop.sh
```

## Prerequisites

- Mac with Apple Silicon (M1+), 24GB+ unified memory
- [OrbStack](https://orbstack.dev/) (Docker runtime)
- [Ollama](https://ollama.com/) (`brew install ollama`)
- Gemma 4 26B model (`ollama pull gemma4:26b`)
- Python 3.11+ with [uv](https://docs.astral.sh/uv/)

## Architecture

```
Host (macOS)
├── Ollama (localhost:11434) — Gemma 4 26B, MLX, q4_0 KV cache
│
└── Docker Compose
    ├── openclaw-gateway — AI agent (Slack, Telegram, Gmail, CalDAV)
    ├── blocky — DNS firewall (threat/crypto/DoH-bypass blocking)
    ├── searxng — private metasearch (JSON API for agent)
    └── egress-firewall — iptables rules (port 443/993 only)
```

OpenClaw connects to Ollama via `host.docker.internal:11434/v1` (OpenAI-compatible API).
OpenClaw reads email/calendar via `life-firewall:993` (IMAP) and `life-firewall:8080` (CalDAV) — personal credentials never leave life-firewall.

## Key Files

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Hardened sidecar stack (4 containers, 2 networks) |
| `openclaw.json` | OpenClaw config (LLM, tools, security, sandbox) |
| `SOUL.md` | Agent identity and security directives |
| `configs/blocky-config.yml` | DNS firewall rules and allowlist |
| `configs/searxng-settings.yml` | Search engine configuration |
| `configs/egress-firewall.sh` | iptables DOCKER-USER chain rules |
| `life-firewall/` | Air-gapped email/calendar bridge (Stalwart + fetchmail + vdirsyncer) |
| `scripts/start.sh` | Launch Ollama + Docker stack |
| `scripts/stop.sh` | Graceful shutdown |
| `scripts/setup-secrets.sh` | Interactive secret collection |
| `scripts/health-check.sh` | Full service verification |
| `scripts/install-cron.sh` | Install 5-minute health check with Slack alerts |
| `HEARTBEAT.md` | Agent proactive check-in schedule (30min, 08:00-22:00) |
| `.env.example` | Template for required secrets |

## Security Layers

1. **Container hardening** — read_only, no-new-privileges, cap_drop ALL, memory limits
2. **Network segmentation** — internal (no internet) + egress (filtered) networks
3. **DNS firewall (Blocky)** — threat/crypto/DoH denylists, strict allowlist
4. **Egress firewall** — iptables: only 443/993, force Blocky DNS, block RFC1918
5. **Tool policy** — deny-by-default, no exec/fs/automation/skill-install
6. **Sandbox** — all tool execution in isolated Docker containers
7. **Supply chain** — `exclude-newer` (14-day age gate), digest-pinned images
8. **SOUL.md** — prompt injection warnings, confirmation gates, ClawSec monitoring

## Testing

```bash
uv sync --extra dev
uv run pytest tests/ -v
```

## Constraints

- **100% local** — no cloud services, no API keys to external LLM providers
- **uv only** — never use pip directly
- **OrbStack only** — Docker runtime for macOS
- **Ollama only** — LLM serving (MLX backend on Apple Silicon)
- **Pin everything** — image digests, dep versions, 14-day age gate
- **No secrets in repo** — all secrets in ~/.openclaw/.env (gitignored)

## Ollama Configuration

Ollama runs on the host with these environment variables:

```bash
OLLAMA_FLASH_ATTENTION=1      # Enable flash attention
OLLAMA_KV_CACHE_TYPE=q4_0     # 4x KV cache compression
OLLAMA_KEEP_ALIVE=-1          # Keep model loaded forever
```

Start manually: `OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q4_0 OLLAMA_KEEP_ALIVE=-1 ollama serve`

Or use `scripts/start.sh` which handles this automatically.
