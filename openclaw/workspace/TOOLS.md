# TOOLS.md - Local Setup

This file lists the scripts and services available in THIS specific
OpenDeclawed install. Skills describe the generic patterns; this file
tells you what's actually wired up here.

## Your Skills

### Workspace skills (defined under `skills/` in this workspace)

Three of these are backed by bash scripts you invoke via `exec`. The
fourth (`research`) is a WORKFLOW — not a script — that chains the other
skills + tools together. **Do not look for a `research.sh` script. It
does not exist and never will.**

#### Script-backed skills

- **send-email** — send plain-text email to the owner via Resend.
  Invoke: `bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh "<subject>"` (body on stdin).
  Recipient is hardcoded in the script.
- **post-blog** — publish a draft to the owner's Ghost blog.
  Invoke: `bash /home/node/.openclaw/workspace/skills/post-blog/scripts/post-blog.sh "<title>"` (body on stdin).
  Drafts by default; pass `--publish` only when explicitly approved.
- **calendar** — list upcoming events from the local Radicale CalDAV.
  Invoke: `bash /home/node/.openclaw/workspace/skills/calendar/scripts/list-calendar.sh [days]`.
  Defaults to next 7 days.

#### Workflow-only skill

- **research** — WORKFLOW, NOT A SCRIPT. There is no `research.sh`.
  When the user asks you to research something, you do it yourself:
    1. Call the `web_search` tool (and `web_fetch` for full pages) to
       gather sources. Search is served by the native SearXNG plugin.
    2. Read and synthesise the findings into a summary in your own voice.
    3. Deliver the summary via the requested channel: reply directly in
       chat, OR pipe the summary into `send-email.sh` if the user asked
       for an email, OR pipe into `post-blog.sh` if they asked for a
       blog draft.
  See `skills/research/SKILL.md` for the full workflow recipe.

### Bundled skills (ship with OpenClaw itself, enabled on this install)

These live under `/app/skills/` inside the gateway container and are
discoverable via `openclaw skills list`. You invoke them exactly like
any other skill — via the `exec` tool with `curl` or similar — and they
are available **without** needing to be listed in the workspace skills
directory.

- **weather** — get current weather and forecasts via `wttr.in`. No
  API key needed. Network access to port 80 is allowed from this
  container to `wttr.in`.
  - Current one-line summary:
    `curl -sS "wttr.in/London?format=3"` →
    `london: ☀️ +12°C`
  - Multi-day forecast:
    `curl -sS "wttr.in/London?1"` (tomorrow only)
    `curl -sS "wttr.in/London?format=v2"` (week view)
  - **USE this skill** whenever the owner asks about weather,
    temperature, rain, or forecasts for any location — don't try to
    answer from training data, don't make up times or conditions,
    don't short-circuit to a generic reply. Run the `curl` yourself.
  - **DO NOT use this skill for:** historical weather archives,
    severe-weather alerts, or marine/aviation-specific data.

## Your Services

- **mlx-vlm** on the host at `http://host.docker.internal:11435` —
  serves `mlx-community/gemma-4-26b-a4b-it-4bit` (your inference
  backend, TurboQuant 3-bit KV cache). This is the OpenAI-compatible
  endpoint your gateway reads from `openclaw.json` as
  `models.providers.mlx-lm.baseUrl`. You don't call it directly —
  the gateway handles request routing.
- **SearXNG** at `http://172.27.0.30:8080` — private meta-search,
  wired into OpenClaw as the `web_search` tool provider via the native
  `tools.web.search.provider: searxng` config (NOT via a plugin entry;
  any reference to `plugins.entries.searxng` in older docs is stale).
- **Radicale** at `http://radicale:5232/assistant/` — CalDAV server;
  iCloud/Google feeds sync via vdirsyncer every 15 min.
- **Resend** API — outbound email send; inbound polling via launchd
  drops messages into `~/.openclaw/inbox/new/` (maildir format).
- **Ghost** at `https://blog.<domain>/` — public blog; Admin API key
  in `~/.openclaw/secrets.env` as `GHOST_ADMIN_API_KEY`.

## Environment

- **Host:** Mac Mini, Apple Silicon, 24 GB RAM
- **Inference:** mlx-vlm.server running natively on the host via
  launchd (`com.opendeclawed.mlx-vlm`), with Gemma 4 26B-A4B 4-bit MLX
  quant + TurboQuant 3-bit KV cache compression. Ollama has not been
  used as the inference backend since v0.4.0.
- **Network:** Tailscale mesh (no public ports except the Ghost tunnel)
- **Owner:** see USER.md for identity + preferences
- **Channels:** Telegram is the primary chat channel

## Cheat Sheet

- Secrets: `~/.openclaw/secrets.env` (owner-only, source before running)
- Inbox maildir: `~/.openclaw/inbox/new/` (poller populates every 60 s)
- Backup repo: `restic` to external NVMe (see `backup.sh`)
- Logs: `~/Library/Logs/opendeclawed/` on the host
