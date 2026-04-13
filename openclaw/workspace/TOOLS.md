# TOOLS.md - Local Setup

This file lists the scripts and services available in THIS specific
yabby install. Skills describe the generic patterns; this file
tells you what's actually wired up here.

## Your Skills (workspace-local)

Three of these are backed by bash scripts you invoke via `exec`. The
fourth (`research`) is a WORKFLOW — not a script — that chains the other
skills + tools together. **Do not look for a `research.sh` script. It
does not exist and never will.**

### Script-backed skills

- **send-email** — send plain-text email to the owner via Resend.
  Invoke: `bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh "<subject>"` (body on stdin).
  Recipient is hardcoded in the script.
- **post-blog** — publish a draft to the owner's Ghost blog.
  Invoke: `bash /home/node/.openclaw/workspace/skills/post-blog/scripts/post-blog.sh "<title>"` (body on stdin).
  Drafts by default; pass `--publish` only when explicitly approved.
- **calendar** — list upcoming events from the local Radicale CalDAV.
  Invoke: `bash /home/node/.openclaw/workspace/skills/calendar/scripts/list-calendar.sh [days]`.
  Defaults to next 7 days.

### Workflow-only skill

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

## Your Services

- **mlx-lm.server (tool model)** on the host at `http://host.docker.internal:11435` —
  serves `mlx-community/Qwen3-8B-4bit` (your tool model). You don't
  call this directly; the openclaw gateway routes your turns through it
  via the Prompt Shield container, which transparently screens for
  prompt injection. The egress firewall enforces that only the Prompt
  Shield can reach `host.docker.internal:11435` — the gateway physically
  cannot bypass it.
- **mlx-lm.server (reasoning model)** on the host at `http://host.docker.internal:11436` —
  serves `mlx-community/Qwen3.5-9B-4bit` (reasoning model for generation
  tasks: blog posts, wiki compilation, etc.). Used by host-side scripts,
  not by the gateway agent.
- **SearXNG** at `http://searxng:8080` — private meta-search, wired into
  OpenClaw via the native `searxng` plugin and exposed as `web_search`.
- **Radicale** at `http://radicale:5232/assistant/` — CalDAV server;
  iCloud/Google feeds sync via vdirsyncer every 15 min.
- **Resend** API — outbound email send; inbound polling via launchd
  drops messages into `~/.openclaw/inbox/new/` (maildir format).
- **Ghost** at `https://blog.<domain>/` — public blog; Admin API key
  in `~/.openclaw/secrets.env` as `GHOST_ADMIN_API_KEY`.

## Environment

- **Host:** Mac Mini, Apple Silicon, 24 GB RAM
- **Network:** Tailscale mesh (no public ports except the Ghost tunnel)
- **Owner:** see USER.md for identity + preferences
- **Channels:** Telegram is the primary chat channel

## Cheat Sheet

- Secrets: `~/.openclaw/secrets.env` (owner-only, source before running)
- Inbox maildir: `~/.openclaw/inbox/new/` (poller populates every 60 s)
- Backup repo: `restic` to external NVMe (see `backup.sh`)
- Logs: `~/Library/Logs/yabby/` on the host
