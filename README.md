# OpenDeclawed

**One command turns a Mac Mini into a private, self-hosted AI agent.**

[![CI](https://github.com/gofastercloud/opendeclawed/actions/workflows/ci.yml/badge.svg)](https://github.com/gofastercloud/opendeclawed/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Status: Beta](https://img.shields.io/badge/status-beta-orange.svg)](CHANGELOG.md)
[![Platform: Apple Silicon](https://img.shields.io/badge/platform-Apple%20Silicon-black.svg)](#requirements)
[![Shell: bash 5+](https://img.shields.io/badge/shell-bash%205+-green.svg)](#requirements)

OpenDeclawed installs and configures [OpenClaw](https://github.com/openclaw/openclaw)
on an Apple Silicon Mac with an API-backed email pipeline (Resend), a local
CalDAV server (Radicale), private web search (SearXNG), a DNS firewall
(Blocky), Tailscale remote access, and encrypted hourly backups — all
driven by a guided wizard. **LLM inference runs entirely on your Mac**
(Ollama + Gemma 4, MLX-accelerated). Email, DNS, and backups stay on your
hardware. Calendar data lives in plain `.ics` files you own. No cloud LLM
providers. No hardcoded domain, IP, or identity anywhere.

```bash
# On the Mac Mini (keyboard attached), then SSH from your MacBook — see below.
curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/bootstrap.sh | bash
```

> **Status: early beta (v0.3.0).** The stack has been tested end-to-end on a
> fresh install — every component has an automated test and the full blog
> tunnel roundtrip is verified. A live send/receive email loop still needs a
> human-in-the-loop verification step on first install. Expect to file an
> issue or two. See the [changelog](CHANGELOG.md).

---

## Why this exists

You want a personal AI agent. You don't want your email, calendar, and
search history uploaded to a third party for training data. You have a
Mac Mini gathering dust, or one you can buy for the price of one year of
a ChatGPT Plus subscription, and it can run a 26B-parameter model at 60+
tokens/second locally.

OpenDeclawed is the glue: a single command that stands up the whole stack,
wires up DNS and email and calendar and search, hardens the network layer,
and hands you a Telegram bot that can read your mail, check your calendar,
search the web on your behalf, post to a blog, and run scheduled jobs —
entirely on your hardware, reachable from anywhere via Tailscale.

---

## What you get

| Component | What it does |
|-----------|-------------|
| **OpenClaw** (local agent) | AI assistant accessible via Telegram; reads email, checks calendar, searches the web, runs scheduled jobs, posts to your blog |
| **Ollama + Gemma 4 26B** | Local LLM inference on Apple Silicon — no API keys, no cloud, MLX-accelerated |
| **Resend** (email API) | Outbound + inbound email via HTTPS API — no local MTA, no port 25 exposed to the internet |
| **Radicale** (CalDAV) | Local CalDAV server; plain `.ics` files on disk, trivially backed up |
| **Blocky** (DNS firewall) | Threat/ad/crypto denylists, strict egress allowlist |
| **SearXNG** (private search) | Self-hosted metasearch (DuckDuckGo + Brave + Startpage + Mojeek; Google/Bing disabled) |
| **Tailscale** | Access the agent from anywhere; optional exit node through your home network |
| **restic** | Hourly encrypted backups to an external drive |
| **Prompt-injection guard** | ProtectAI DeBERTa-v3 pre-filter on all externally-sourced content |
| **Specialist nodes** *(optional)* | Satellite agents on Raspberry Pi 5/4 that delegate work to the primary |

All services run under a locked-down Docker Compose stack: `read_only`
rootfs, `no-new-privileges`, `cap_drop: ALL`, memory limits, network
segmentation (internal bridge with no internet + egress bridge with
filtered access), per-container egress rules enforced by an `iptables`
sidecar on the `DOCKER-USER` chain, SHA256-pinned images re-verified
on every `scripts/update.sh`.

---

## Requirements

### Hardware

- **Apple Silicon Mac** (M2 or later recommended, 16 GB+ RAM)
- **macOS 14 (Sonoma) or later**
- **External drive** for backups (optional but strongly recommended)
- **A MacBook** to run the installer from (drives the Mac Mini over SSH)

### Accounts & credentials (the "shopping list")

The wizard will prompt for each of these and open the right browser page
when needed. Create them before or during the wizard run.

| What | Cost | Where |
|------|------|-------|
| **A domain name** you control | ~$10/year | any registrar |
| **Cloudflare account** (recommended) | free | [cloudflare.com](https://cloudflare.com) — transfer/point the domain here |
| **Resend account** | free tier: 3k emails/month *(see note below)* | [resend.com](https://resend.com) |
| **Telegram bot token** | free | [@BotFather](https://t.me/BotFather) → `/newbot` |
| **Your Telegram user ID** | free | [@userinfobot](https://t.me/userinfobot) |
| **Tailscale account** | free (up to 3 users / 100 devices) | [tailscale.com](https://tailscale.com) |
| **iCloud / Google / M365 iCal URLs** | free | read-only calendar sharing — wizard has per-provider instructions |

> **Resend quota note:** the 3000/month free tier is shared between sent
> and received messages. At typical personal volume (50 outbound + 50-100
> inbound per day) this is comfortable — but if you forward a high-volume
> mailing list to your domain, keep an eye on the `x-resend-monthly-quota`
> response header. The next tier is ~$20/month. Both paths are documented
> in [CHANGELOG.md](CHANGELOG.md#020--2026-04-10).

---

## Quick Start

Setup is two phases: **bootstrap** (five minutes, keyboard at the Mini)
and **install** (twenty minutes plus model download, driven remotely
from your MacBook).

### Phase 1 — Bootstrap the Mac Mini

Boot the Mac Mini with a keyboard and monitor attached. Sign in as the
user who will own the install. Then paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/bootstrap.sh | bash
```

Bootstrap takes about two minutes. It:

- Installs Xcode Command Line Tools, Homebrew, and Tailscale.
- Signs the Mac Mini into your Tailscale network (you'll click a link).
- Configures macOS for headless server operation: power settings,
  firewall, telemetry off, App Nap disabled, fast keyboard repeat,
  FileVault enforced.
- Enables SSH with a temporary password so the MacBook can connect.

At the end it prints the Tailscale hostname of the Mini and the SSH
command your MacBook will use next.

### Phase 2 — Install from your MacBook

On your MacBook:

```bash
curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/install.sh | bash
```

This clones the repo, installs dependencies, deposits an SSH key on the
Mini, then launches the interactive wizard. The wizard asks questions in
your Mac Mini's voice but runs all the heavy lifting remotely over SSH.

Total wizard time: about fifteen minutes, plus the Gemma 4 model
download (~18 GB — factor in your internet speed).

The wizard handles:

- Domain + DNS (auto-configures via Cloudflare API if applicable)
- Resend domain verification (DKIM/SPF/DMARC records)
- Telegram bot registration + user allowlist
- Ollama model download + `opendeclawed` model creation
- OpenClaw config generation
- Docker stack deployment
- Tailscale exit-node setup (optional)
- restic backup repo initialisation
- launchd agents for all scheduled jobs
- SSH hardening (disables password auth, enforces key-only, upgrades
  the key exchange algorithms to include post-quantum hybrids such as
  `sntrup761x25519-sha512`; classical `curve25519-sha256` is retained
  for forward compatibility with older clients)

At the very end the wizard prints a summary with URLs, the Telegram bot
handle, and the commands to check health or view logs.

---

## Architecture

```text
Host (macOS, Apple Silicon)
├── Ollama ──────────── LLM inference (MLX, gemma4:26b, localhost:11434)
├── Tailscale ───────── WireGuard mesh VPN, optional exit node
├── restic ──────────── Hourly encrypted backups → external drive (or
│                       local path for dogfood / testing installs)
│
└── Docker (OrbStack)
    ├── openclaw-gateway ── AI agent (Telegram, email, calendar, search)
    ├── radicale ─────────── CalDAV server (127.0.0.1:5232, htpasswd/bcrypt)
    ├── blocky ───────────── DNS firewall (127.0.0.1:53)
    ├── searxng ──────────── Private metasearch (127.0.0.1:8888)
    ├── egress-firewall ──── iptables per-container egress rules
    └── dozzle ───────────── Log viewer (127.0.0.1:9999, reachable from
                             other devices via `tailscale serve`)

Networks:
  openclaw-internal (172.27.0.0/24)  — no internet access
  openclaw-egress   (172.28.0.0/24)  — filtered internet via blocky DNS
```

**Email flow:**

```text
Outbound:  agent  → Resend HTTPS API → recipient   (DKIM signed)
Inbound:   sender → Resend inbound   → poller      → ~/.opendeclawed/inbox/new/
           (your iCloud/Gmail → auto-forward → your@yourdomain.com)
```

**Calendar flow:**

```text
iCloud / Google / M365 iCal URL → vdirsyncer (read-only pull)
                                        ↓
                                   Radicale CalDAV
                                        ↑
                                     agent
```

**Blog flow** (optional):

```text
public internet → Cloudflare edge → Cloudflare tunnel → Ghost CMS
                                                          (internal-only)
```

The Ghost container has no internet access; the only thing it talks to
is cloudflared in the same internal network. cloudflared dials Cloudflare
outbound and accepts zero inbound connections.

---

## Tailscale Client Setup

After the installer finishes (with exit node enabled if you chose that):

### macOS (MacBook)

```bash
brew install --cask tailscale
# Sign in → menu bar icon → Exit Node → [your Mac Mini hostname]
```

### iOS / iPadOS

1. App Store → **Tailscale** → install
2. Sign in with the same Tailscale account
3. VPN toggle → **Exit Node** → select your Mac Mini

### iOS SSID auto-toggle

Automatically disable the exit node when you're home (your home router
probably already handles filtering):

1. Shortcuts app → **Automations** → + → **Personal Automation**
2. Trigger: **Wi-Fi** → connect to `[home SSID]`
3. Action: **Set Exit Node** (Tailscale) → **off**
4. Create the reverse automation: on disconnect → Set Exit Node → on

### Router port forward (for best performance)

If your router supports it (Eero, UniFi, OPNsense, etc.), forward UDP
port **41641** to the Mac Mini. Tailscale falls back to DERP relays
without this, but direct connections are faster.

---

## Security

Nine layers of defence-in-depth. Full details in [SECURITY.md](SECURITY.md),
but the headlines:

- **SHA256-pinned Docker images**, re-verified on every `scripts/update.sh`.
- **Ollama bound to `127.0.0.1` only** — never the Tailscale IP unless
  specialist nodes are enabled.
- **Every container `read_only`, `no-new-privileges`, `cap_drop: ALL`**,
  memory-limited.
- **Blocky DNS firewall** with threat/crypto/ad denylists and a strict
  egress allowlist per container.
- **No ClawHub skills** — deny-by-default tool policy after the 2026
  ClawHavoc supply chain incident.
- **Prompt-injection defences** in `openclaw/SOUL.md`: trust hierarchy,
  boundary markers on external content, confirmation gates on destructive
  actions, plus a ProtectAI DeBERTa classifier pre-filter.
- **Secrets in `~/.opendeclawed/secrets.env`** (mode 0600, FileVault
  encrypted at rest). No Keychain, no environment variables in logs.
- **Pre-commit secret-scanning** (trufflehog + custom patterns for
  Cloudflare / Resend / Tailscale / Telegram / HuggingFace / AWS / PEM).
- **Minimum safe OpenClaw version: v2026.2.26** (CVE-2026-32922).
- **Port 25 is not exposed to the internet.** Inbound mail goes via
  Resend's MX record, not your home IP.

---

## Common Commands

```bash
scripts/start.sh           # Start Ollama + the Docker stack
scripts/stop.sh            # Graceful shutdown
scripts/health-check.sh    # Full health verification (all services)
scripts/backup.sh          # Run a restic backup now
scripts/restore.sh         # Interactive restic restore
scripts/update.sh          # Weekly update (git pull + image re-pin + rolling restart)
scripts/reset.sh --hard    # Wipe state (for a clean re-install)

scripts/agent-exec.sh "summarise today's news"     # Ask the agent something
                                                   # (was trigger-task.sh; that
                                                   # script was removed in 0.3.0
                                                   # after OpenClaw 2026.4 dropped
                                                   # the /api/sessions endpoint)
```

Most of these are also run on a schedule via launchd. See
`scripts/install-launchd.sh` for the full list (start, health-check,
backup, update, advisory-check, news-digest, blog-post, wiki-compile,
calendar-summary, tailscale, resend-inbound).

---

## Specialist Nodes

OpenDeclawed supports a satellite-node architecture: a Raspberry Pi 5
(8 GB, running Pi OS) or Pi 4 acts as a secondary OpenClaw instance with
its own small Ollama sidecar (`gemma4:e2b` or `llama3.2:1b`). It handles
routine tasks locally and escalates anything heavy back to the primary
Mac Mini via Tailscale.

The specialist does **not** share the Mac Mini's Ollama — it runs its own.
It also does not run Radicale, Blocky, SearXNG, or the egress firewall.
It has one job: respond to sessions spawned by the primary.

Provision an SD card from your MacBook:

```bash
scripts/provision-specialist.sh --name research --target /Volumes/bootfs
```

Then put the SD card in the Pi, power it on, and the firstrun script
will join Tailscale, install OpenClaw, and register itself. Full spec:
[docs/specialist-nodes.md](docs/specialist-nodes.md).

---

## Testing

```bash
# Offline (no live credentials required)
scripts/test-ollama.sh              # Ollama + model sanity
scripts/test-guard.sh               # Prompt injection classifier
scripts/test-wiki.sh                # wiki-compile.sh end to end
scripts/test-stack.sh --teardown    # Full Docker stack up + probes + tear down

# Online (require live credentials for the service being tested)
CF_TOKEN=... CF_DOMAIN=... scripts/test-cf-tunnel.sh       # CF REST API
CF_TOKEN=... CF_DOMAIN=... scripts/test-cf-tunnel-live.sh  # Full tunnel e2e
RESEND_API_KEY=... RESEND_DOMAIN=... RESEND_FROM=... \
  scripts/test-resend-e2e.sh                               # Full mail loop
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full test matrix and
what's expected before opening a PR.

---

## Contributing

PRs welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). Short version:

- Read [SECURITY.md](SECURITY.md) before touching networking, credentials,
  or the prompt-injection defences.
- Run `pre-commit install` once after cloning so every commit is
  secret-scanned locally.
- No ClawHub skill PRs. No cloud LLM providers. No features that require
  opening new inbound ports.
- Conventional Commits (`feat:`, `fix:`, `refactor:`, etc.).

---

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for release history. Current version:
**0.3.0** (2026-04-10) — dogfood release: dropped the custom Modelfile in
favour of stock `gemma4:26b` with native tool calling, added agent skills
(send-email, post-blog, calendar, research) seeded from the workspace,
shipped the Resend inbound poller and email-prioritize / RSS-summarize
launchd jobs, added the Ghost + Cloudflare Tunnel blog stack, the
SearXNG MCP bridge for agent web search, and a stack of dogfood-driven
hardening fixes.

## License

[MIT](LICENSE).
