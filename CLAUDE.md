# CLAUDE.md — OpenDeclawed

## What This Is

OpenDeclawed is a **fully open-source, one-command installer** for a hardened local AI agent stack on Apple Silicon Macs. It deploys [OpenClaw](https://github.com/openclaw/openclaw) with Resend-backed email, a local CalDAV server (Radicale), private web search, DNS firewall, Tailscale remote access, and hourly encrypted backups — all configured via a guided wizard with zero hardcoded values.

Target hardware: Apple Silicon Mac Mini (M2+), 16GB+ RAM, macOS 14+.

## Architecture

```
Host (macOS)
├── mlx-vlm.server (native) — LLM inference on port 11435, Gemma 4 26B-A4B
│                              (MoE, 3.8B active), TurboQuant 3-bit KV cache.
│                              Installed via `uv tool install mlx-vlm`, managed
│                              by launchd (com.opendeclawed.mlx-vlm). See
│                              docs/performance.md for the measured baseline.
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

**Inference backend — mlx-vlm.server with TurboQuant:** We migrated off Ollama to `mlx_vlm.server` 0.4.4 in v0.4.0 (2026-04-10). Crucially, mlx-vlm (the multimodal sibling of mlx-lm) is the only mlx `.server` binary that exposes `--kv-bits` and `--kv-quant-scheme` flags on its server CLI — mlx-lm v0.31.2's server does not, and without TurboQuant KV cache compression Gemma 4 26B-A4B's fp16 KV OOMs Metal during prefill on our ~20k-token agent prompts. The production flags are `--kv-bits 3 --kv-quant-scheme turboquant` on `mlx-community/gemma-4-26b-a4b-it-4bit`. Measured on M4 Pro 24 GB: **peak wired RAM ~18.7 GB at 21k-token prompts; prompt prefill ~220 tok/s; decode ~76 tok/s warm; cold load ~8 s**. Compared to the pre-migration Ollama Metal baseline (~51 tok/s decode, ~140 s cold load) this is ~1.5× faster decode and ~17× faster cold start. Two upstream bugs required local patches applied by `scripts/apply-mlx-patches.sh`: (1) mlx-lm's Gemma 4 parser raising `ValueError` on empty matches instead of returning `[]`, (2) mlx-vlm's streaming path leaking raw `<|tool_call>…<tool_call|>` markup as content deltas. PR-ready drafts for both live in `docs/upstream-prs/`. Full measured baselines, memory math, and reproduction steps in `docs/performance.md`; the full migration story and bench results in `tests/skill-bench/RECOMMENDATION-2026-04-10.md`.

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
| `scripts/start.sh` | Idempotent: mlx-vlm.server + Docker stack startup |
| `scripts/stop.sh` | Graceful shutdown (mlx-vlm + compose down) |
| `scripts/health-check.sh` | Full service verification (mlx-vlm `/v1/models`, Docker, Tailscale, …) with Telegram alerts |
| `scripts/backup.sh` | restic backup to external NVMe |
| `scripts/restore.sh` | Interactive restic restore |
| `scripts/apply-mlx-patches.sh` | Idempotent patch applier for two local mlx-lm + mlx-vlm upstream bugs. Runs during `install.sh` after `uv tool install mlx-vlm`. See `docs/upstream-prs/` for PR-ready artefacts |
| `scripts/reset-local-state.sh` | Nukes all local OpenDeclawed state (Docker stack, launchd agents, mlx-vlm uv tool, `~/.opendeclawed/`, `~/Library/Logs/opendeclawed/`) for clean-rebuild dress rehearsals. Preserves Tailscale auth, Homebrew, and the HF gemma-4 cache by default. `--dry-run` by default; `--execute` requires `--i-know-what-im-doing`. Used to simulate a fresh Mini install without rotating external credentials |
| `scripts/detect-model.sh` | Legacy: Ollama model selector used by the specialist-nodes roadmap path (which still runs ollama in a container on separate RPi/Mac hardware). Not used by the main Mini path after the mlx migration |
| `scripts/install-launchd.sh` | Generates + installs personalised launchd plists, including `com.opendeclawed.mlx-vlm` (KeepAlive) and `com.opendeclawed.mlx-vlm-restart` (04:00 daily kickstart) |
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
| ~~`configs/Modelfile`~~ | **REMOVED in v0.3.0** (Ollama custom Modelfiles broke tool calls). Entire Ollama path gone in v0.4.0 |
| `configs/blocky-config.yml` | DNS firewall rules |
| `configs/searxng-settings.yml` | SearXNG search engine config |
| `configs/egress-firewall.sh` | iptables per-container egress rules |
| `configs/radicale-config` | Radicale CalDAV server config (copied to ~/.opendeclawed/radicale/config/) |
| `configs/radicale-users.example` | Documents the htpasswd file format Radicale expects |
| `dotfiles/` | Shell environment (.zshrc, .tmux.conf, nvim) |
| `macos/defaults.sh` | macOS system defaults for server use |
| ~~`launchd/*.plist.template`~~ | **REMOVED in v0.3.0.** `scripts/install-launchd.sh` writes all plists inline via its `write_plist` helper — the template directory was dead code drifting out of sync |
| `docs/specialist-nodes.md` | Roadmap: satellite sub-agent nodes (RPi5 etc.) — still on Ollama because they run on separate hardware, not on the Mini |
| `docs/performance.md` | Measured baselines for mlx-vlm + Gemma 4 + TurboQuant on M4 Pro 24 GB. Full memory math, skill-bench tables, reproduction steps |
| `docs/upstream-prs/` | PR-ready drafts for two upstream mlx-lm/mlx-vlm bugs we patch locally. Submit from here when the maintainers are receptive |
| `tests/skill-bench/RECOMMENDATION-2026-04-10.md` | The full v0.4.0 migration story: what was tested, what won, why, and the debugging that got us there. Canonical source for the mlx-vlm cutover |
| `tests/skill-bench/*.json` | Raw bench results (direct-to-mlx and gateway-routed) for Gemma 4, Qwen3-14B, and Qwen3-30B-A3B-2507. Reference data for future model re-evaluations |
| `.env.example` | Documents all env vars; no real values |

## Security Constraints

- **Minimum safe OpenClaw version:** v2026.2.26 (CVE-2026-32922, CVSS 9.9)
- **No ClawHub skills:** Deny in tool policy, document prominently
- **mlx-vlm.server binds `127.0.0.1:11435` only:** Never 0.0.0.0. Gateway container reaches it via `host.docker.internal:11435` through the egress-firewall allow rule
- **TurboQuant KV compression is a hard requirement for Gemma 4 on 24 GB:** Without `--kv-bits 3 --kv-quant-scheme turboquant`, fp16 KV OOMs Metal during prefill on our ~20k-token agent prompts. The mlx-vlm launchd plist bakes these flags into its `ProgramArguments`
- **Local mlx patches required:** `scripts/apply-mlx-patches.sh` fixes two upstream bugs (Gemma 4 parser, streaming tool-call leak). `install.sh` runs it idempotently after `uv tool install mlx-vlm`. PR drafts to upstream both: `docs/upstream-prs/`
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

- **Specialist nodes** (`--specialist` flag): satellite sub-agent on RPi5/Mac, delegates via OpenClaw sessions API, SSH bootstrap via LAN then reconnect via Tailscale. See `docs/specialist-nodes.md`. Still on Ollama in a docker container because it runs on separate hardware, not the Mini.
- **Upstream the mlx-lm + mlx-vlm patches:** Two local bugfixes in `scripts/apply-mlx-patches.sh`. PR-ready artefacts in `docs/upstream-prs/`. Ship upstream when the maintainers look receptive — the gemma4 parser fix in particular is a no-brainer.
- **Revisit Qwen3-30B-A3B-Instruct-2507** once `mlx_lm.server` gets `--kv-bits` on its argparse (currently only `mlx_lm.generate` has it). The A3B MoE has ~4× better GQA ratio than Gemma 4 so it would fit more comfortably if KV quant were available. Still ruled out today because its fp16 KV blew the wired-mem ceiling on this exact hardware.
- **Apple Containers:** Revisit when v1.0 ships Docker Compose support (~12-18 months).
- **email-oauth2-proxy sidecar:** If Google kills app passwords for personal Gmail, add as an optional container.
