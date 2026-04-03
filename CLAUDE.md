# CLAUDE.md -- OpenDeclawed

## Overview

OpenDeclawed deploys and hardens [OpenClaw](https://github.com/openclaw/openclaw) as a local AI agent on Apple Silicon. Runs entirely on-device with no cloud dependencies.

- **LLM:** Gemma 4 26B MoE via Ollama (native MLX, q4_0 KV cache, flash attention)
- **Runtime:** OrbStack / Docker Compose sidecar stack (7 containers, 2 networks)
- **Security:** 9-layer hardening (containers, network, DNS, egress, tool policy, sandbox, supply chain, SOUL.md, credential isolation)
- **Monitoring:** Dozzle log viewer (localhost:9999), 5-minute health check cron with Slack alerts
- **Agent features:** Heartbeat (30min proactive check-ins), memory flush/compaction, SearXNG web search
- **Life-firewall:** Air-gapped email/calendar bridge (Stalwart + fetchmail + vdirsyncer)

## Quick Start

```bash
# First-time: interactive setup wizard with AI help
uv run scripts/wizard.py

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
- Gemma 4 26B model (`ollama pull gemma4:26b && ollama create opendeclawed -f configs/Modelfile`)
- Python 3.11+ with [uv](https://docs.astral.sh/uv/)
- Grype (optional, `brew install grype`) for image vulnerability scanning

## Architecture

```
Host (macOS)
+-- Ollama (localhost:11434) -- Gemma 4 26B, MLX, q4_0 KV cache
|
+-- Docker Compose (7 containers)
    |
    |-- openclaw-gateway (172.27.0.10 / 172.28.0.10)
    |   AI agent: Slack, Telegram, email triage, calendar, web search
    |   Connects to: Ollama (host), SearXNG (search), life-firewall (email/cal), Blocky (DNS)
    |
    |-- blocky (172.27.0.53 / 172.28.0.53)
    |   DNS firewall: malware/phishing/crypto/DoH-bypass denylists, strict allowlist
    |   Upstream: DoH to Cloudflare + Quad9
    |
    |-- searxng (172.27.0.30 / 172.28.0.30)
    |   Private metasearch: JSON API for agent web_search tool
    |
    |-- life-firewall (172.27.0.40 / 172.28.0.40)
    |   Air-gapped email/calendar bridge: Stalwart + fetchmail + vdirsyncer
    |   Syncs Gmail/iCloud into local IMAP+CalDAV, exposes to agent with limited credentials
    |
    |-- egress-firewall (host network)
    |   iptables DOCKER-USER chain: per-container port/IP/protocol rules, rebuilt every 60s
    |
    |-- dozzle (localhost:9999)
    |   Real-time Docker log viewer
    |
    Networks:
      openclaw-internal (172.27.0.0/24, internal: true) -- no internet
      openclaw-egress (172.28.0.0/24) -- filtered internet via iptables
```

OpenClaw connects to Ollama via `host.docker.internal:11434/v1` (OpenAI-compatible API).
OpenClaw reads email/calendar via `life-firewall:1143` (IMAP) and `life-firewall:8080` (CalDAV) -- personal credentials never leave life-firewall.

## Key Files

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Hardened sidecar stack (7 containers, 2 networks, SHA256-pinned images) |
| `openclaw.json` | OpenClaw config (LLM provider, tool policy, sandbox, gateway auth, heartbeat, compaction) |
| `SOUL.md` | Agent identity, security directives, anti-injection rules |
| `HEARTBEAT.md` | Agent proactive check-in schedule (30min, 08:00-22:00 AEST) |
| `configs/Modelfile` | Ollama model config (temperature, context window, system prompt) |
| `configs/blocky-config.yml` | DNS firewall rules, denylists, allowlist |
| `configs/searxng-settings.yml` | SearXNG engine config, JSON API, secret key placeholder |
| `configs/egress-firewall.sh` | iptables egress rules (per-container filtering) |
| `life-firewall/Dockerfile` | Life-firewall image (Stalwart + fetchmail + vdirsyncer, non-root) |
| `life-firewall/entrypoint.sh` | Config generation, Stalwart account creation, credential cleanup |
| `life-firewall/supervisord.conf` | Process supervisor (fetchmail 2min daemon, vdirsyncer 10min cron) |
| `life-firewall/configs/stalwart.toml.template` | Stalwart config template (envsubst at startup) |
| `scripts/wizard.py` | Interactive setup wizard with Gemma 4 AI help (Rich TUI) |
| `scripts/start.sh` | Launch Ollama + Docker stack, Grype scan, ClawSec install, security audit |
| `scripts/stop.sh` | Graceful shutdown |
| `scripts/setup-secrets.sh` | Interactive OpenClaw secret collection (shell-based, legacy) |
| `scripts/health-check.sh` | Full service verification (Ollama, Docker, connectivity, firewall, ClawSec) |
| `scripts/install-cron.sh` | Install 5-minute launchd health monitoring with Slack alerts |
| `.env.example` | Template for required secrets |

## Life-Firewall Architecture

The life-firewall is a single container running three processes under supervisord:

1. **Stalwart** -- Local IMAP + SMTP + CalDAV server (RocksDB storage, high ports for non-root)
2. **fetchmail** -- Syncs email from Gmail/iCloud IMAP into Stalwart every 2 minutes
3. **vdirsyncer** -- Syncs calendars from Google/iCloud CalDAV into Stalwart every 10 minutes

### Startup sequence (entrypoint.sh)

1. Generate admin token (random, persisted to volume)
2. Generate owner password (random, persisted to volume)
3. Generate Stalwart config from template via envsubst
4. Start Stalwart, wait for health
5. Create accounts via Stalwart REST API (owner + agent)
6. Generate fetchmail config from env vars
7. Generate vdirsyncer config from env vars
8. **Unset all sensitive env vars** (credentials no longer in process environment)
9. Hand off to supervisord

### Secrets

- `~/.openclaw/life-firewall.env` -- upstream credentials (Gmail, iCloud, Google OAuth, SMTP relay)
- `life-firewall-data` Docker volume -- Stalwart DB, admin token, owner password
- Agent gets `LF_LOCAL_USER` / `LF_LOCAL_PASSWORD` -- auto-generated, local-only

### Adding a new data source to life-firewall

1. Add env vars to `life-firewall/entrypoint.sh` (conditional on `LF_NEWSERVICE_ENABLED`)
2. Add fetchmail poll block (for email) or vdirsyncer pair/storage (for calendar)
3. Add upstream domains to `configs/blocky-config.yml` allowlist
4. Add egress firewall rules for the new service's ports in `configs/egress-firewall.sh`
5. Add the new env vars to `scripts/wizard.py` step 3 (life-firewall secrets)
6. Document in `.env.example`
7. Unset new credentials in the cleanup section of `entrypoint.sh`

## Security Layers

1. **Container hardening** -- read_only, no-new-privileges, cap_drop ALL, memory limits
2. **Network segmentation** -- internal (no internet) + egress (filtered) networks
3. **DNS firewall (Blocky)** -- threat/crypto/DoH denylists, strict allowlist
4. **Egress firewall** -- iptables: per-container port/IP/protocol rules, rebuilt every 60s
5. **Tool policy** -- deny-by-default, no exec/fs/automation/skill-install
6. **Sandbox** -- all tool execution in isolated Docker containers
7. **Supply chain** -- `exclude-newer` (14-day age gate), SHA256-pinned images, Grype scanning
8. **SOUL.md** -- prompt injection warnings, confirmation gates, ClawSec monitoring
9. **Credential isolation** -- life-firewall keeps real passwords away from the agent

## Testing

```bash
uv sync --extra dev
uv run pytest tests/ -v
```

## Constraints

- **100% local** -- no cloud services, no API keys to external LLM providers
- **uv only** -- never use pip directly
- **OrbStack only** -- Docker runtime for macOS
- **Ollama only** -- LLM serving (MLX backend on Apple Silicon)
- **Pin everything** -- SHA256 image digests, dep versions, 14-day age gate
- **No secrets in repo** -- all secrets in `~/.openclaw/.env` and `~/.openclaw/life-firewall.env` (gitignored)
- **Non-root where possible** -- life-firewall runs as `lifefw` user, sandbox runs as 1000:1000
- **Credentials unset after use** -- life-firewall entrypoint clears env vars before supervisor handoff

## Ollama Configuration

Ollama runs on the host with these environment variables:

```bash
OLLAMA_FLASH_ATTENTION=1      # Enable flash attention
OLLAMA_KV_CACHE_TYPE=q4_0     # 4x KV cache compression
OLLAMA_KEEP_ALIVE=-1          # Keep model loaded forever
```

The custom model is created from `configs/Modelfile`:
```bash
ollama create opendeclawed -f configs/Modelfile
```

Start manually: `OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q4_0 OLLAMA_KEEP_ALIVE=-1 ollama serve`

Or use `scripts/start.sh` which handles this automatically.
