# OpenDeclawed

**One-command setup for a hardened, fully local AI agent on Apple Silicon.**

OpenDeclawed installs and configures [OpenClaw](https://github.com/openclaw/openclaw) on your Mac with self-hosted email, private web search, DNS firewall, Tailscale remote access, and encrypted backups — guided by an interactive wizard that handles everything from domain DNS to Telegram bot setup.

No cloud accounts required beyond what you choose. No data leaves your hardware. No hardcoded anything — works with any domain.

```bash
curl -fsSL https://raw.githubusercontent.com/your-username/opendeclawed/main/install.sh | bash
```

---

## What you get

| Component | What it does |
|-----------|-------------|
| **OpenClaw** (local agent) | AI assistant accessible via Telegram; reads email, checks calendar, searches the web, sends you proactive summaries |
| **Ollama + Gemma 4** | Local LLM inference via MLX on Apple Silicon — no API keys, no cloud |
| **Resend** (email API) | Outbound + inbound email via Resend's HTTPS API — no local MTA, no port 25 inbound |
| **Radicale** (CalDAV) | Local CalDAV server for the agent's calendar — plain `.ics` files on disk |
| **Blocky** (DNS firewall) | Blocks malware, ads, crypto, DoH bypass; strict egress allowlist |
| **SearXNG** (private search) | Self-hosted metasearch engine; agent searches Google/DDG/Brave privately |
| **Tailscale** | Access OpenClaw and logs from your MacBook/iPhone/iPad anywhere; optional exit node |
| **restic** | Hourly encrypted backups of all config and mail data to external drive |

---

## Requirements

- **Mac with Apple Silicon** (M2 or later recommended), 16GB+ RAM
- **macOS 14 (Sonoma) or later**
- **A domain name** you control (any DNS provider; Cloudflare auto-configured)
- **A Resend account** for inbound + outbound email (free tier is plenty)
- **Telegram account** (for talking to your agent)
- External drive for backups (optional but recommended)

See the [shopping list](#accounts--api-keys) below for everything you'll need before running the wizard.

---

## Quick Start

Setup is two phases: **bootstrap** (run at the keyboard) then **install** (run over SSH from your MacBook).

### Phase 1 — Bootstrap (Mac Mini, keyboard attached)

```bash
# On the Mac Mini (can be run before signing in to anything)
curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/bootstrap.sh | bash
```

Bootstrap takes ~2 minutes. It configures macOS for headless server operation (power, firewall, telemetry, performance) and enables SSH with temporary password authentication. At the end it prints your LAN IP and the SSH command to use.

### Phase 2 — Install (from your MacBook, over SSH)

```bash
# From your MacBook — paste the ssh command bootstrap printed, then:
curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/install.sh | bash
```

The full installer clones this repo, installs Homebrew and all dependencies, and launches the interactive wizard. The wizard takes ~15 minutes plus model download time (Gemma 4 26B is ~18GB).

At the end of the wizard, SSH is hardened: password auth is disabled and key-only authentication is required. Make sure your SSH public key is in `~/.ssh/authorized_keys` before that step (the wizard will prompt you and wait).

---

## Accounts & API Keys

The wizard will prompt for these and open the right browser pages at each step. Get them ready or create them as you go.

### Required
| What | Where | Notes |
|------|-------|-------|
| **Telegram bot token** | [@BotFather](https://t.me/BotFather) → `/newbot` | Free |
| **Your Telegram user ID** | [@userinfobot](https://t.me/userinfobot) | Numeric ID for allowlist |

### Required for email
| What | Where | Notes |
|------|-------|-------|
| **Domain name** | Any registrar | e.g. example.com |
| **Cloudflare API token** *(if on Cloudflare)* | [dash.cloudflare.com](https://dash.cloudflare.com/profile/api-tokens) → "Edit zone DNS" template | Auto-configures MX/SPF/DKIM/DMARC |
| **DNS records** *(if not on Cloudflare)* | Your DNS provider | Wizard prints them for copy-paste |
| **Resend API key** *(recommended)* | [resend.com](https://resend.com) | Free 3k/month; handles SMTP relay + DKIM |

### Optional
| What | Where | Notes |
|------|-------|-------|
| **Tailscale auth key** | [tailscale.com/admin/settings/keys](https://login.tailscale.com/admin/settings/keys) | Reusable, 90-day expiry |
| **iCloud calendar URL** | Calendar.app → right-click calendar → Share → Public Calendar | Read-only |
| **Google Calendar URL** | [calendar.google.com](https://calendar.google.com) → ⚙️ → Settings → Secret iCal address | Read-only |
| **Work/M365 calendar URL** | Outlook web → Calendar → Share → Get a link → ICS | IT policy permitting |

---

## Architecture

```
Host (macOS)
├── Ollama ──────────── LLM inference (MLX, gemma4:26b, localhost:11434)
├── Tailscale ───────── WireGuard mesh VPN, optional exit node
├── restic ──────────── Hourly encrypted backups → external drive
│
└── Docker (OrbStack)
    ├── openclaw-gateway ── AI agent (Telegram, email, calendar, search)
    ├── radicale ─────────── CalDAV server (127.0.0.1:5232, htpasswd/bcrypt, owner_only)
    ├── blocky ───────────── DNS firewall (127.0.0.1:53)
    ├── searxng ──────────── Private search (127.0.0.1:8888, single worker)
    ├── egress-firewall ──── iptables per-container egress rules
    └── dozzle ───────────── Log viewer (127.0.0.1:9999, Tailscale only)

Networks:
  openclaw-internal (172.27.0.0/24)  — agent ↔ services, no internet
  openclaw-egress   (172.28.0.0/24)  — filtered internet access
```

**Email flow:**
```
Outbound: agent → Resend HTTPS API → recipient (DKIM signed by Resend)
Inbound:  sender → Resend receive pipeline → agent polls (API)
iCloud/Gmail → auto-forward to your domain → Resend
```

**Calendar flow:**
```
iCloud/Google/Work iCal URL → vdirsyncer (read-only) → Radicale CalDAV ← agent
```

---

## Tailscale Client Setup

After running the installer with exit node enabled:

### macOS (MacBook)
```bash
brew install --cask tailscale
# Sign in → menu bar icon → Exit Node → [your Mac Mini hostname]
```

### iOS / iPadOS (iPhone, iPad)
1. App Store → **Tailscale** → install
2. Sign in with the same Tailscale account
3. Tap VPN toggle → **Exit Node** → select your Mac Mini

### SSID auto-toggle (iOS)
To automatically disable exit node when you're home (Eero handles filtering locally):
1. Shortcuts app → Automations → + → Personal Automation
2. Trigger: **Wi-Fi** → connect to [your home SSID]
3. Action: **Set Exit Node** (Tailscale) → off
4. Create reverse: on disconnect → Set Exit Node → on

### Eero port forward (for best performance)
Settings → Network Settings → Reservations & Port Forwarding:
- **Protocol:** UDP
- **External port:** 41641
- **Internal IP:** Mac Mini's LAN IP (give it a DHCP reservation)
- **Internal port:** 41641

---

## Security

See [SECURITY.md](SECURITY.md) for full details. Summary:

- All images pinned with SHA256 digests
- Ollama bound to `127.0.0.1` only — not accessible from the internet
- No ClawHub skills — deny-by-default tool policy
- Prompt injection defences in SOUL.md (email/calendar/web content treated as untrusted data)
- Secrets in macOS Keychain — nothing in `.env` files at rest
- Minimum safe OpenClaw version: **v2026.2.26**

---

## Commands

```bash
od-start    # Start Ollama + Docker stack
od-stop     # Graceful shutdown
od-health   # Full health check
od-logs     # Tail all container logs
od-backup   # Run restic backup now

# Or directly:
./scripts/start.sh
./scripts/health-check.sh
./scripts/backup.sh
```

---

## Specialist Nodes (Planned)

Connect a Raspberry Pi 5 or other low-power device as a satellite sub-agent. The primary agent delegates research, summarisation, and long-running tasks to it. The specialist uses the Mac Mini's Ollama for inference over Tailscale — no local GPU needed.

```bash
./install.sh --specialist --target pi@192.168.1.42 --name research
```

See [docs/specialist-nodes.md](docs/specialist-nodes.md) for the full design spec.

---

## Contributing

PRs welcome. Please read [SECURITY.md](SECURITY.md) before submitting anything that touches networking, credentials, or tool policy. No ClawHub skill PRs accepted.

---

## License

MIT
