# CLAUDE.md — OpenDeclawed

## What This Is

OpenDeclawed is a **fully open-source, one-command installer** for a hardened local AI agent stack on Apple Silicon Macs. It deploys [OpenClaw](https://github.com/openclaw/openclaw) with Resend-backed email, a local CalDAV server (Radicale), private web search, DNS firewall, Tailscale remote access, and hourly encrypted backups — all configured via a guided wizard with zero hardcoded values.

Target hardware: Apple Silicon Mac Mini (M2+), 16GB+ RAM, macOS 14+.

## Architecture

```
Host (macOS)
├── Ollama (native)         — LLM inference, Metal backend (ollama-engine), gemma4:26b
├── Tailscale (native)      — WireGuard mesh VPN, optional exit node
├── restic (native)         — Hourly encrypted backups to external NVMe
│
└── OrbStack / Docker Compose (7 main containers + 2 optional blog)
    ├── openclaw-gateway    — AI agent: Telegram, email triage, calendar, search
    ├── radicale            — CalDAV server (htpasswd/bcrypt, owner_only rights)
    ├── blocky              — DNS firewall: threat/ad denylists, strict allowlist
    ├── searxng             — Private metasearch: JSON API (single worker)
    ├── egress-firewall     — iptables DOCKER-USER: per-container egress rules
    └── dozzle              — Log viewer (127.0.0.1:9999, Tailscale serve only)

Networks:
  openclaw-internal (172.27.0.0/24, internal:true) — no internet
  openclaw-egress   (172.28.0.0/24)                — filtered internet
```

## Key Design Decisions

**Inference backend — Metal, not MLX (despite the marketing):** Ollama 0.20.4 ships an MLX runner, but inspection of the 0.20.4 binary on 2026-04-10 confirmed it lives under `x/imagegen/mlx` and is gated by `use_imagegen_runner` / `--imagegen-engine`: the runner is advertised as "image generation only" and text-model routing through it is behind an experimental flag (not production-safe). All Gemma 4 text inference runs through the `--ollama-engine` runner with `library=Metal` (Apple's Metal/MPS), not MLX. Measured baseline on an M4 Pro 24GB with `gemma4:26b` Q4_K_M, `OLLAMA_FLASH_ATTENTION=1`, `OLLAMA_KV_CACHE_TYPE=q4_0`: **~51 tok/s decode, ~200-680 tok/s prefill (warm)**. Community MLX-native numbers of 85-134 tok/s on similar hardware remain aspirational until Ollama ships a general-purpose MLX runner for LLMs (or we switch to `mlx-lm.server` as a drop-in). Full repro steps and numbers in `docs/performance.md`.

**Email via Resend (no local MTA):** Outbound mail is sent through the Resend HTTPS API; inbound mail is also handled by Resend's receive pipeline. There is no Stalwart, no IMAP, no SMTP relay container. This eliminates ~400MB of MTA surface area and the need for an internet-reachable port 25.

**Radicale for CalDAV, not Stalwart:** Stalwart's MTA/IMAP roles are gone — Resend handles inbound+outbound. Radicale provides CalDAV only, backed by plain `.ics` files on disk under `~/.opendeclawed/radicale/data/` (trivial to `restic` backup). Auth is htpasswd/bcrypt with `rights = owner_only`.

**Resend for outbound AND inbound:** Most residential IPs are on Spamhaus PBL even with static IPs, so outbound goes through Resend's REST API (`POST /emails`, DKIM signed). Inbound also goes through Resend: MX on the user's domain points at Resend's ingestion endpoint, Resend parses the message, and `scripts/resend-inbound-poll.sh` polls `GET /emails/receiving` every 5 minutes via launchd. New messages are written as maildir `.eml` files to `~/.opendeclawed/inbox/new/`, which OpenClaw reads. No port 25, no self-hosted MTA, no webhooks, no public HTTPS endpoint required. The wizard enables receiving on the domain via `PATCH /domains/{id}` after domain verification.

**Resend free tier reality check:** Free plan is 3000/month, 100/day. Both sent **and received** emails count against the same quota (confirmed in Resend's pricing FAQ, April 2026). At ~50 outbound/day, headroom on the daily cap depends entirely on inbound volume (Gmail forwarding, newsletters, etc.). If total traffic pushes past 100/day or 3000/month, first paid tier is ~$20/month. Monitor `x-resend-monthly-quota` response headers and revisit if we cross the free ceiling.

**Read-only calendar via iCal URLs:** No CalDAV sync credentials for upstream providers. iCloud/Google/M365 each expose a private iCal URL; vdirsyncer polls them into Radicale. No OAuth. The wizard materializes `~/.config/vdirsyncer/config` from collected iCal URLs and creates target calendar collections on Radicale via MKCALENDAR at install time.

**Tailscale replaces Caddy:** Dozzle bound to 127.0.0.1, exposed via `tailscale serve`. No auth layer needed — Tailscale is the auth layer.

**No ClawHub skills ever:** ClawHavoc supply chain campaign (2026) contaminated ~12% of the ClawHub registry with macOS stealers. Tool policy is deny-by-default; no skill_install allowed.

**Secrets in `~/.opendeclawed/secrets.env` (mode 0600):** The wizard writes this file during setup with `umask 077`; scripts source it via `set -a; source; set +a`. Encryption at rest is provided by FileVault (hard-required by `install.sh`). Keychain was rejected because launchd jobs can't reliably unlock it in a headless session — see SECURITY.md.

**Generic by design:** No hardcoded domains, IPs, email addresses, or usernames anywhere. The wizard asks for everything. Works for any domain on any DNS provider (Cloudflare auto-configured or manual DNS records printed).

## File Map

| File/Dir | Purpose |
|----------|---------|
| `install.sh` | Entry point: installs deps via Brewfile, runs wizard |
| `scripts/wizard.py` | Rich TUI wizard: collects config, writes `~/.opendeclawed/secrets.env`, deploys |
| `scripts/start.sh` | Idempotent: Ollama + Docker stack startup |
| `scripts/stop.sh` | Graceful shutdown |
| `scripts/health-check.sh` | Full service verification with Telegram alerts |
| `scripts/backup.sh` | restic backup to external NVMe |
| `scripts/restore.sh` | Interactive restic restore |
| `scripts/detect-model.sh` | RAM → correct Ollama model tag |
| `scripts/install-launchd.sh` | Generates + installs personalised launchd plists |
| `scripts/agent-exec.sh` | Shell wrapper around `docker exec ... openclaw agent`. Used by every scheduled job that needs to run an LLM turn (news-digest, rss-summarize, email-prioritize, calendar-summary plist, blog-post plist). Supersedes the HTTP-API-based `trigger-task.sh` after OpenClaw 2026.4 removed `/api/sessions`. |
| `scripts/news-digest.sh` | Daily digest-tier RSS fetch + LLM summary, delivered to Telegram. |
| `scripts/check-advisories.sh` | Every 30 min: advisory-tier RSS poll + raw per-item Telegram alerts (no LLM). |
| `scripts/rss-summarize.sh` | Daily 07:45: LLM narrative summary of the last 24h of advisory feeds, emailed via `send-email`. Complements `check-advisories.sh`. |
| `scripts/email-prioritize.sh` | Every 15 min: reads `~/.opendeclawed/inbox/new/`, has the agent classify unread mail by urgency, sends a Telegram summary, moves processed messages to `inbox/cur/` with a Seen flag. |
| `scripts/test-skills.sh` | End-to-end smoke tests for the scheduled agent skills. Pass `--live-send` to exercise the LLM and real delivery paths. |
| `docker-compose.yml` | 7-container hardened main stack (gateway, radicale, blocky, searxng, mcp-searxng, egress-firewall, dozzle), all images SHA256-pinned |
| `docker-compose.blog.yml` | Optional 2-container blog stack (ghost + cloudflared) on isolated networks. Brought up by start.sh when `GHOST_URL` is in secrets.env |
| `Brewfile` | All system dependencies |
| `pyproject.toml` | Python deps for wizard (Rich, httpx, jinja2) + `[guard]` extra (transformers, torch, sentencepiece) |
| `openclaw/openclaw.json` | Agent config: LLM, tools, Telegram, email, calendar |
| `openclaw/SOUL.md` | Agent identity + prompt injection defences |
| `openclaw/HEARTBEAT.md` | Proactive check-in schedule |
| ~~`configs/Modelfile`~~ | **REMOVED in v0.3.0.** Custom Modelfiles silently break structured `tool_calls`. The agent now uses the stock Ollama tag (`gemma4:26b`) directly via `openclaw.json` `model: "ollama/${OLLAMA_MODEL_TAG}"` |
| `configs/blocky-config.yml` | DNS firewall rules |
| `configs/searxng-settings.yml` | SearXNG search engine config |
| `configs/egress-firewall.sh` | iptables per-container egress rules |
| `configs/radicale-config` | Radicale CalDAV server config (copied to ~/.opendeclawed/radicale/config/) |
| `configs/radicale-users.example` | Documents the htpasswd file format Radicale expects |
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
- **No externally exposed container ports:** Resend handles inbound mail; everything else is loopback or Tailscale-only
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
- **General-purpose MLX LLM runner in Ollama:** Currently the MLX runner in 0.20.4 is image-generation only (`x/imagegen/mlx`). Revisit when Ollama exposes a non-experimental MLX engine for text models — community MLX benchmarks on Gemma 4 26B show ~85-134 tok/s vs our ~51 tok/s on Metal, so the ceiling is real. Short-term alternative: run `mlx-lm.server` on port 11435 and repoint `openclaw.json` `api_base` at it (see `docs/performance.md`).
- **Apple Containers:** Revisit when v1.0 ships Docker Compose support (~12-18 months).
- **email-oauth2-proxy sidecar:** If Google kills app passwords for personal Gmail, add as an optional container.
