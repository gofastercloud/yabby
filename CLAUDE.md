# CLAUDE.md — OpenDeclawed

## What This Is

OpenDeclawed is a **fully open-source, one-command installer** for a hardened local AI agent stack on Apple Silicon Macs. It deploys [OpenClaw](https://github.com/openclaw/openclaw) with a self-hosted mail server, private web search, DNS firewall, Tailscale remote access, and hourly encrypted backups — all configured via a guided wizard with zero hardcoded values.

Target hardware: Apple Silicon Mac Mini (M2+), 16GB+ RAM, macOS 14+.

## Architecture

```
Host (macOS)
├── Ollama (native)         — LLM inference, MLX backend, gemma4:26b default
├── Tailscale (native)      — WireGuard mesh VPN, optional exit node
├── restic (native)         — Hourly encrypted backups to external NVMe
│
└── OrbStack / Docker Compose (6 containers)
    ├── openclaw-gateway    — AI agent: Telegram, email triage, calendar, search
    ├── stalwart            — Self-hosted MTA: SMTP/25 inbound, IMAP/143, CalDAV/8080
    ├── blocky              — DNS firewall: threat/ad denylists, strict allowlist
    ├── searxng             — Private metasearch: JSON API (single worker)
    ├── egress-firewall     — iptables DOCKER-USER: per-container egress rules
    └── dozzle              — Log viewer (127.0.0.1:9999, Tailscale serve only)

Networks:
  openclaw-internal (172.27.0.0/24, internal:true) — no internet
  openclaw-egress   (172.28.0.0/24)                — filtered internet
```

## Key Design Decisions

**Self-hosted email (not a bridge):** Stalwart is the actual MTA. Cloudflare MX → static IP → Stalwart. No fetchmail, no external IMAP credentials in the stack. iCloud/Gmail auto-forward to the domain.

**Resend for outbound AND inbound:** Most residential IPs are on Spamhaus PBL even with static IPs, so outbound goes through Resend's REST API (`POST /emails`, DKIM signed). Inbound also goes through Resend: MX on the user's domain points at Resend's ingestion endpoint, Resend parses the message, and `scripts/resend-inbound-poll.sh` polls `GET /emails/receiving` every 5 minutes via launchd. New messages are written as maildir `.eml` files to `~/.opendeclawed/inbox/new/`, which OpenClaw reads. No port 25, no self-hosted MTA, no webhooks, no public HTTPS endpoint required.

**Resend free tier reality check:** Free plan is 3000/month, 100/day. Both sent **and received** emails count against the same quota (confirmed in Resend's pricing FAQ, April 2026). At ~50 outbound/day, headroom on the daily cap depends entirely on inbound volume (Gmail forwarding, newsletters, etc.). If total traffic pushes past 100/day or 3000/month, first paid tier is ~$20/month. Monitor `x-resend-monthly-quota` response headers and revisit if we cross the free ceiling.

**Read-only calendar via iCal URLs:** No CalDAV sync credentials. iCloud/Google/M365 each expose a private iCal URL; vdirsyncer polls them into Stalwart CalDAV. No OAuth.

**Tailscale replaces Caddy:** Dozzle bound to 127.0.0.1, exposed via `tailscale serve`. No auth layer needed — Tailscale is the auth layer.

**No ClawHub skills ever:** ClawHavoc supply chain campaign (2026) contaminated ~12% of the ClawHub registry with macOS stealers. Tool policy is deny-by-default; no skill_install allowed.

**Secrets in Keychain:** Nothing in `.env` files at rest. The wizard stores all secrets via `security add-generic-password` during setup. `start.sh` reads from Keychain at runtime.

**Generic by design:** No hardcoded domains, IPs, email addresses, or usernames anywhere. The wizard asks for everything. Works for any domain on any DNS provider (Cloudflare auto-configured or manual DNS records printed).

## File Map

| File/Dir | Purpose |
|----------|---------|
| `install.sh` | Entry point: installs deps via Brewfile, runs wizard |
| `scripts/wizard.py` | Rich TUI wizard: collects config, stores to Keychain, deploys |
| `scripts/start.sh` | Idempotent: Ollama + Docker stack startup |
| `scripts/stop.sh` | Graceful shutdown |
| `scripts/health-check.sh` | Full service verification with Telegram alerts |
| `scripts/backup.sh` | restic backup to external NVMe |
| `scripts/restore.sh` | Interactive restic restore |
| `scripts/detect-model.sh` | RAM → correct Ollama model tag |
| `scripts/install-launchd.sh` | Generates + installs personalised launchd plists |
| `docker-compose.yml` | 6-container hardened stack, SHA256-pinned images |
| `Brewfile` | All system dependencies |
| `pyproject.toml` | Python deps for wizard (Rich, httpx, keyring, jinja2) |
| `openclaw/openclaw.json` | Agent config: LLM, tools, Telegram, email, calendar |
| `openclaw/SOUL.md` | Agent identity + prompt injection defences |
| `openclaw/HEARTBEAT.md` | Proactive check-in schedule |
| `configs/Modelfile` | Ollama model definition (MODEL_TAG substituted by wizard) |
| `configs/blocky-config.yml` | DNS firewall rules |
| `configs/searxng-settings.yml` | SearXNG search engine config |
| `configs/egress-firewall.sh` | iptables per-container egress rules |
| `life-firewall/` | Stalwart MTA container (Dockerfile, entrypoint, supervisord) |
| `dotfiles/` | Shell environment (.zshrc, .tmux.conf, nvim) |
| `macos/defaults.sh` | macOS system defaults for server use |
| `launchd/*.plist.template` | Service plist templates (personalised at install time) |
| `docs/specialist-nodes.md` | Roadmap: satellite sub-agent nodes (RPi5 etc.) |
| `.env.example` | Documents all env vars; no real values |

## Security Constraints

- **Minimum safe OpenClaw version:** v2026.2.26 (CVE-2026-32922, CVSS 9.9)
- **No ClawHub skills:** Deny in tool policy, document prominently
- **OLLAMA_HOST=127.0.0.1:11434:** Never 0.0.0.0
- **SHA256 image digests:** All images pinned; `scripts/install-launchd.sh` re-pins at deploy
- **Port 25 only externally exposed:** All other ports localhost-bound
- See SECURITY.md for full CVE history and hardening checklist

## Development Notes

- Python: `uv run` for everything — never raw `python3`
- No pip directly — `uv add` / `uv sync`
- No ClawHub skills in any PR
- Template variables use `${VAR}` syntax (envsubst-compatible)
- Keychain service name: `opendeclawed`, account = key name
- Config dir: `~/.opendeclawed/`
- All scripts: `set -euo pipefail`, OPENDECLAWED_DIR auto-detected

## Roadmap

- **Specialist nodes** (`--specialist` flag): satellite sub-agent on RPi5/Mac, delegates via OpenClaw sessions API, SSH bootstrap via LAN then reconnect via Tailscale. See `docs/specialist-nodes.md`.
- **Ollama v0.19 MLX stable:** Switch default when v0.19 exits preview (~Q2 2026). ~2x decode speedup.
- **Apple Containers:** Revisit when v1.0 ships Docker Compose support (~12-18 months).
- **email-oauth2-proxy sidecar:** If Google kills app passwords for personal Gmail, add as an optional container.
