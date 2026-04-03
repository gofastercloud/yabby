# OpenDeclawed

A hardened, local-only deployment of [OpenClaw](https://github.com/openclaw/openclaw) on Apple Silicon. Runs entirely on-device — no cloud dependencies, no API costs, no data leaving your machine.

## What is this?

OpenDeclawed turns a Mac mini into a personal AI agent that communicates via Slack, Telegram, Gmail, and CalDAV. It uses Gemma 4 26B (via Ollama with native MLX acceleration) as its local LLM, with a hardened Docker sidecar stack providing DNS-level threat filtering, private web search, and network egress control.

## Stack

| Component | Purpose |
|-----------|---------|
| **Ollama** | LLM serving — Gemma 4 26B MoE, native MLX, q4_0 KV cache, flash attention |
| **OpenClaw** | AI agent gateway — messaging, calendar, notes, web search |
| **Blocky** | DNS firewall — malware/phishing/cryptomining/DoH-bypass blocking |
| **SearXNG** | Private metasearch engine — JSON API for agent web search |
| **Egress firewall** | iptables rules — port 443/993 only, RFC1918 blocked, DNS forced through Blocky |
| **ClawSec** | Security monitoring — SOUL.md drift detection, integrity checks, CVE advisories |

## Requirements

- Mac with Apple Silicon (M1+), 24GB+ unified memory
- [OrbStack](https://orbstack.dev/) (Docker runtime)
- [Ollama](https://ollama.com/) — `brew install ollama`
- Python 3.11+ with [uv](https://docs.astral.sh/uv/)

## Quick start

```bash
# 1. Install Ollama and pull the model
brew install ollama
ollama pull gemma4:26b

# 2. Configure secrets (Slack, Telegram, Gmail, etc.)
scripts/setup-secrets.sh

# 3. Start everything
scripts/start.sh

# 4. Verify
scripts/health-check.sh

# 5. Stop
scripts/stop.sh
```

## Architecture

```
Host (macOS)
├── Ollama (localhost:11434) — Gemma 4 26B, MLX, q4_0 KV cache
│
└── OrbStack / Docker Compose
    ├── openclaw-gateway ──→ host.docker.internal:11434 (LLM)
    │   ├──→ searxng:8080 (web search, internal network)
    │   └──→ blocky:53 (DNS, internal network)
    ├── blocky (DNS firewall, DoH upstream)
    ├── searxng (private search, internal only)
    └── egress-firewall (iptables DOCKER-USER, host network)

Networks:
  openclaw-internal (172.27.0.0/24) — no internet access
  openclaw-egress (172.28.0.0/24)   — filtered internet
```

## Security

See [SECURITY.md](SECURITY.md) for the full security model, threat analysis, and hardening details.

**Highlights:** 8 security layers, 18 audit findings fixed across 2 rounds, read-only containers, deny-by-default tool policy, sandboxed execution, supply chain age-gating, ClawSec integrity monitoring.

## Configuration

| File | Purpose |
|------|---------|
| `openclaw.json` | LLM provider, tool policy, sandbox, gateway auth |
| `SOUL.md` | Agent identity and security directives |
| `docker-compose.yml` | Hardened sidecar stack |
| `configs/blocky-config.yml` | DNS firewall rules |
| `configs/searxng-settings.yml` | Search engine config |
| `configs/egress-firewall.sh` | iptables egress rules |
| `~/.openclaw/.env` | Secrets (not in repo) |

## Testing

```bash
uv sync --extra dev
uv run pytest tests/ -v
```

## Use Cases

Once configured with your messaging tokens, OpenClaw can:

- **Morning briefing** — weather, calendar, reminders, trending topics delivered via Telegram at 8am
- **Email triage** — summarize unread Gmail, draft replies, flag urgent items
- **Calendar management** — check conflicts, suggest meeting times, send reminders
- **Web research** — search via SearXNG, summarize findings, deliver via Slack/Telegram
- **Note-taking** — capture ideas, meeting notes, action items from any channel
- **Contact context** — remember who people are and what you discussed last
- **Daily digest** — end-of-day summary of what happened, what's pending

Community benchmarks report 10-20 hours/week saved on repetitive tasks.

## Next Steps (After First Deploy)

1. **Configure channels** — add Slack, Telegram, Gmail tokens via `scripts/setup-secrets.sh`
2. **Tune SOUL.md** — after a week of use, ask your agent to suggest improvements
3. **Set up memory** — create `~/.openclaw/workspace/MEMORY.md` for persistent context
4. **Install ClawSec** — runs automatically on `scripts/start.sh`, monitors for drift
5. **Enable health cron** — `scripts/install-cron.sh` for 5-minute monitoring with Slack alerts
6. **Add Grype scanning** — `brew install grype && grype <image>` before updating images
7. **Pin OpenClaw digest** — replace `:latest` with `@sha256:...` after first stable deploy
8. **Test Qwen3-Coder 32B** — `ollama pull qwen3-coder:32b` as alternative model with better tool calling

## License

MIT
