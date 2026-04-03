# OpenDeclawed

A hardened, local-only deployment of [OpenClaw](https://github.com/openclaw/openclaw) on Apple Silicon. Runs entirely on-device -- no cloud dependencies, no API costs, no data leaving your machine.

## Why OpenDeclawed?

OpenClaw is a powerful open-source AI agent, but its default configuration is dangerously permissive. Out of the box, it exposes an unauthenticated gateway, allows arbitrary code execution, and installs unvetted third-party skills. Real-world incidents -- including [30,000+ exposed instances](SECURITY.md#real-world-incidents-why-this-hardening-matters), malicious skill registries, and WebSocket hijacking attacks -- demonstrate that running OpenClaw without hardening is reckless.

OpenDeclawed fixes this. It wraps OpenClaw in a 9-layer security model: container hardening, network segmentation, DNS-level threat filtering, iptables egress control, deny-by-default tool policy, sandboxed execution, supply chain age-gating, prompt injection defences, and credential isolation for personal accounts. All powered by a local LLM (Gemma 4 26B via Ollama) with zero cloud dependencies.

**Who is this for?** Anyone who wants a personal AI agent that handles messaging, email, calendar, and web research on their behalf -- without trusting a cloud provider with their credentials and conversations.

## Architecture

```
Host (macOS, Apple Silicon)
+---------------------------------------------------------------------------+
|  Ollama (localhost:11434)                                                 |
|  Gemma 4 26B MoE, native MLX, q4_0 KV cache, flash attention             |
+---------------------------------------------------------------------------+
           |
           | OpenAI-compatible API (host.docker.internal:11434/v1)
           |
+----------v----------------------------------------------------------------+
|  OrbStack / Docker Compose (7 containers, 2 networks)                     |
|                                                                           |
|  openclaw-internal (172.27.0.0/24, no internet)                           |
|  +----------------------------------------------------------------------+ |
|  |                                                                      | |
|  |  openclaw-gateway (172.27.0.10)                                      | |
|  |  AI agent: Slack, Telegram, email, calendar, web search              | |
|  |       |                                                              | |
|  |       +-------> searxng (172.27.0.30) -- private metasearch          | |
|  |       +-------> life-firewall (172.27.0.40) -- email/calendar bridge | |
|  |       +-------> blocky (172.27.0.53) -- DNS firewall                 | |
|  |                                                                      | |
|  |  dozzle -- log viewer (localhost:9999)                               | |
|  |                                                                      | |
|  +----------------------------------------------------------------------+ |
|                                                                           |
|  openclaw-egress (172.28.0.0/24, filtered internet)                       |
|  +----------------------------------------------------------------------+ |
|  |  openclaw-gateway (172.28.0.10) -- HTTPS/IMAPS only                  | |
|  |  searxng (172.28.0.30) -- HTTPS only (search queries)               | |
|  |  blocky (172.28.0.53) -- HTTPS only (DoH upstream)                  | |
|  |  life-firewall (172.28.0.40) -- IMAPS/SMTPS/HTTPS only              | |
|  +----------------------------------------------------------------------+ |
|                                                                           |
|  egress-firewall (host network) -- iptables DOCKER-USER chain            |
+---------------------------------------------------------------------------+
```

## Prerequisites

| Requirement | Minimum | Install |
|-------------|---------|---------|
| Mac with Apple Silicon | M1+, 24GB unified memory | -- |
| [OrbStack](https://orbstack.dev/) | Latest | Download from orbstack.dev |
| [Ollama](https://ollama.com/) | Latest | `brew install ollama` |
| Gemma 4 26B model | -- | `ollama pull gemma4:26b` |
| Python 3.11+ | 3.11 | Pre-installed on macOS |
| [uv](https://docs.astral.sh/uv/) | Latest | `brew install uv` |
| [Grype](https://github.com/anchore/grype) (optional) | Latest | `brew install grype` |

## Quick Start

```bash
# 1. Run the setup wizard (interactive, with AI-powered help)
uv run scripts/wizard.py

# 2. Start everything
scripts/start.sh

# 3. Verify
scripts/health-check.sh
```

The wizard handles prerequisites checking, secret collection, life-firewall configuration, deployment, and verification in one pass.

## Manual Setup

If you prefer to configure things step by step:

```bash
# 1. Install prerequisites
brew install ollama uv
# Install OrbStack from orbstack.dev

# 2. Pull and create the model
ollama pull gemma4:26b
ollama create opendeclawed -f configs/Modelfile

# 3. Configure OpenClaw secrets (Slack, Telegram, etc.)
scripts/setup-secrets.sh

# 4. Configure life-firewall secrets (Gmail, iCloud, Google Calendar)
# See the "Life-Firewall" section below, or use the wizard

# 5. Start everything
scripts/start.sh

# 6. Verify all services
scripts/health-check.sh

# 7. (Optional) Install 5-minute health monitoring with Slack alerts
scripts/install-cron.sh
```

## Stack Components

| Container | Image | Purpose | Resources |
|-----------|-------|---------|-----------|
| **openclaw-gateway** | `ghcr.io/openclaw/openclaw` | AI agent -- Slack, Telegram, email, calendar, web search | 1536MB, 1.5 CPU |
| **blocky** | `spx01/blocky` | DNS firewall -- malware/phishing/crypto/DoH-bypass blocking | 64MB, 0.25 CPU |
| **searxng** | `searxng/searxng` | Private metasearch engine -- JSON API for agent web search | 256MB, 0.5 CPU |
| **egress-firewall** | `alpine` | iptables DOCKER-USER chain -- port/IP/protocol filtering | 32MB, 0.1 CPU |
| **dozzle** | `amir20/dozzle` | Real-time Docker log viewer at localhost:9999 | 64MB, 0.25 CPU |
| **life-firewall** | Custom (Stalwart + fetchmail + vdirsyncer) | Air-gapped email/calendar bridge -- credential isolation | 384MB, 0.5 CPU |
| **Ollama** (host) | -- | LLM serving -- Gemma 4 26B, MLX backend, q4_0 KV cache | ~16GB VRAM |

All Docker images are pinned to SHA256 digests. All containers run read-only with `no-new-privileges`, `cap_drop: ALL`, memory limits, and health checks.

## Security

See [SECURITY.md](SECURITY.md) for the complete security model, threat analysis, accepted compromises, and audit history.

**Summary:** 9 security layers, 32 audit findings fixed across 3 rounds, read-only containers, deny-by-default tool policy, sandboxed execution, supply chain age-gating, DNS-level threat filtering, iptables egress control, and credential isolation for personal accounts.

## Life-Firewall (Email and Calendar Bridge)

The life-firewall is an air-gapped bridge between your personal accounts (Gmail, iCloud) and the OpenClaw agent. It solves a fundamental problem: the agent needs to read your email and calendar, but you do not want to hand your real credentials to an AI system.

### How It Works

```
Gmail/iCloud (internet)
    |
    | IMAPS (993) / SMTPS (465) / CalDAV (443)
    v
life-firewall container
    |-- fetchmail: syncs email from Gmail/iCloud into local Stalwart
    |-- vdirsyncer: syncs calendars from Google/iCloud into local Stalwart
    |-- Stalwart: local IMAP + CalDAV server
    |
    | IMAP (1143) / CalDAV (8080) -- internal network only
    v
openclaw-gateway
    (reads email/calendar with limited local credentials)
```

### Permissions Model

| What | life-firewall has | OpenClaw has |
|------|-------------------|--------------|
| Gmail password | Yes (app-specific) | No |
| iCloud password | Yes (app-specific) | No |
| Google OAuth credentials | Yes | No |
| Local Stalwart password | Yes (auto-generated) | Yes (read-only account) |
| Internet access | IMAPS/SMTPS/HTTPS only | HTTPS/IMAPS only |
| Network position | Internal + egress | Internal + egress |

Your real account credentials are confined to the life-firewall container. If OpenClaw is compromised via prompt injection, the attacker gets a read-only local IMAP account -- not your Gmail password.

### Configuration

Life-firewall secrets are stored in `~/.openclaw/life-firewall.env` (mode 600). The setup wizard handles this interactively, or configure manually:

```bash
# Required
LF_LOCAL_USER=odc
LF_LOCAL_PASSWORD=<auto-generated>

# Gmail (optional)
LF_GMAIL_ENABLED=true
LF_GMAIL_USER=you@gmail.com
LF_GMAIL_APP_PASSWORD=<gmail-app-specific-password>

# iCloud (optional)
LF_ICLOUD_ENABLED=true
LF_ICLOUD_USER=you@icloud.com
LF_ICLOUD_APP_PASSWORD=<icloud-app-specific-password>

# Google Calendar (optional)
LF_GOOGLE_CALDAV_ENABLED=true
LF_GOOGLE_CLIENT_ID=<oauth-client-id>
LF_GOOGLE_CLIENT_SECRET=<oauth-client-secret>

# SMTP relay (auto-configured from Gmail if enabled)
LF_SMTP_RELAY_HOST=smtp.gmail.com
LF_SMTP_RELAY_PORT=465
LF_SMTP_RELAY_USER=you@gmail.com
LF_SMTP_RELAY_PASSWORD=<gmail-app-specific-password>
```

## Configuration Reference

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Hardened sidecar stack -- 7 containers, 2 networks, SHA256-pinned images |
| `openclaw.json` | OpenClaw config -- LLM provider, tool policy, sandbox, gateway auth, heartbeat |
| `SOUL.md` | Agent identity, security directives, anti-injection rules |
| `HEARTBEAT.md` | Agent proactive check-in schedule (30min, 08:00-22:00 AEST) |
| `configs/Modelfile` | Ollama model config -- temperature, context window, system prompt |
| `configs/blocky-config.yml` | DNS firewall -- denylists, allowlist, DoH-bypass prevention |
| `configs/searxng-settings.yml` | SearXNG -- enabled engines, JSON API, secret key placeholder |
| `configs/egress-firewall.sh` | iptables rules -- per-container port/IP/protocol filtering |
| `life-firewall/Dockerfile` | Life-firewall image -- Stalwart + fetchmail + vdirsyncer |
| `life-firewall/entrypoint.sh` | Startup -- config generation, account creation, credential cleanup |
| `life-firewall/supervisord.conf` | Process supervisor -- fetchmail (2min poll), vdirsyncer (10min sync) |
| `life-firewall/configs/stalwart.toml.template` | Stalwart config template -- IMAP/SMTP/CalDAV, envsubst at startup |
| `scripts/wizard.py` | Interactive setup wizard with Gemma 4 AI help |
| `scripts/start.sh` | Launch Ollama + Docker stack, Grype scan, ClawSec install |
| `scripts/stop.sh` | Graceful shutdown of Docker stack and Ollama |
| `scripts/setup-secrets.sh` | Interactive OpenClaw secret collection (shell-based) |
| `scripts/health-check.sh` | Full service verification -- Ollama, Docker, connectivity, firewall |
| `scripts/install-cron.sh` | Install 5-minute launchd health monitoring with Slack alerts |
| `~/.openclaw/.env` | OpenClaw secrets -- Slack, Telegram, gateway token (not in repo) |
| `~/.openclaw/life-firewall.env` | Life-firewall secrets -- Gmail, iCloud, OAuth (not in repo) |
| `.env.example` | Template showing required secret variables |

## Ollama Configuration

Ollama runs on the host (not in Docker) with native MLX acceleration:

```bash
OLLAMA_FLASH_ATTENTION=1      # Enable flash attention
OLLAMA_KV_CACHE_TYPE=q4_0     # 4x KV cache compression (fits 40K context in ~16GB)
OLLAMA_KEEP_ALIVE=-1          # Keep model loaded in GPU memory forever
```

The `scripts/start.sh` script sets these automatically. To run Ollama manually:

```bash
OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q4_0 OLLAMA_KEEP_ALIVE=-1 ollama serve
```

## Use Cases

Once configured, OpenClaw can:

- **Morning briefing** -- weather, calendar, reminders, trending topics delivered via Telegram
- **Email triage** -- summarize unread Gmail/iCloud mail, draft replies, flag urgent items
- **Calendar management** -- check conflicts, suggest meeting times, send reminders
- **Web research** -- search via SearXNG, summarize findings, deliver via Slack/Telegram
- **Note-taking** -- capture ideas, meeting notes, action items from any messaging channel
- **Contact context** -- remember who people are and what you discussed
- **Daily digest** -- end-of-day summary of what happened, what is pending
- **Proactive heartbeat** -- checks for unread messages and upcoming events every 30 minutes

## Endpoints

| Service | URL | Access |
|---------|-----|--------|
| OpenClaw Gateway | http://localhost:18789 | Token auth, loopback only |
| Dozzle (log viewer) | http://localhost:9999 | No auth, loopback only |
| Ollama | http://localhost:11434 | No auth, loopback only |

## Troubleshooting

### Ollama not starting

```bash
# Check if Ollama is running
curl -sf http://localhost:11434/ && echo "OK" || echo "DOWN"

# Check logs
cat /tmp/ollama-serve.log

# Start manually with debug output
OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q4_0 OLLAMA_KEEP_ALIVE=-1 ollama serve
```

### Model not loading

```bash
# Check available models
ollama list

# Re-create the opendeclawed model
ollama create opendeclawed -f configs/Modelfile

# Check if model is loaded in GPU memory
ollama ps
```

### Docker containers unhealthy

```bash
# Check container status
docker compose ps

# Check individual container logs
docker compose logs openclaw-gateway
docker compose logs blocky
docker compose logs life-firewall

# View all logs in real-time via Dozzle
open http://localhost:9999
```

### Gateway not connecting to Ollama

```bash
# Test from inside the container
docker compose exec openclaw-gateway \
  node -e "fetch('http://host.docker.internal:11434/').then(r=>console.log(r.status))"

# If using OrbStack, host.docker.internal should resolve automatically
# Check extra_hosts in docker-compose.yml if it doesn't
```

### Life-firewall not syncing email

```bash
# Check life-firewall logs
docker compose logs life-firewall

# Verify secrets are set
ls -la ~/.openclaw/life-firewall.env

# Check fetchmail status (runs every 2 minutes)
docker compose exec life-firewall ps aux | grep fetchmail

# Check vdirsyncer status (runs every 10 minutes)
docker compose exec life-firewall ps aux | grep vdirsyncer
```

### Egress firewall rules not applying

```bash
# Check if iptables rules are active (requires host access)
sudo iptables -L DOCKER-USER -n

# Check egress-firewall container logs
docker compose logs egress-firewall
```

### SearXNG not returning results

```bash
# Test SearXNG from gateway container
docker compose exec openclaw-gateway \
  node -e "fetch('http://searxng:8080/search?q=test&format=json').then(r=>r.json()).then(console.log)"

# Check SearXNG logs
docker compose logs searxng

# Verify DNS resolution through Blocky
docker compose exec searxng nslookup www.google.com 172.27.0.53
```

### Full diagnostic

```bash
# Run the comprehensive health check
scripts/health-check.sh
```

## Testing

```bash
uv sync --extra dev
uv run pytest tests/ -v
```

## Contributing

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/your-feature`)
3. Write tests first, then implementation
4. Ensure `uv run pytest tests/ -v` passes
5. Pin any new dependency versions
6. Do not add secrets, credentials, or API keys to the repository
7. Open a pull request against `main`

See [SECURITY.md](SECURITY.md) for the security model -- any changes that weaken it need explicit justification.

## License

MIT
