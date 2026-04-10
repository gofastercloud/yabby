# TOOLS.md - Local Setup

This file lists the scripts and services available in THIS specific
OpenDeclawed install. Skills describe the generic patterns; this file
tells you what's actually wired up here.

## Your Skills (workspace-local)

These are the skills that live in this workspace and work RIGHT NOW.
They are your skills. Use them.

- **send-email** — send plain-text email to the owner via Resend.
  Invoke: `bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh "<subject>"` (body on stdin).
  Recipient is hardcoded in the script.
- **post-blog** — publish a draft to the owner's Ghost blog.
  Invoke: `bash /home/node/.openclaw/workspace/skills/post-blog/scripts/post-blog.sh "<title>"` (body on stdin).
  Drafts by default; pass `--publish` only when explicitly approved.
- **calendar** — list upcoming events from the local Radicale CalDAV.
  Invoke: `bash /home/node/.openclaw/workspace/skills/calendar/scripts/list-calendar.sh [days]`.
  Defaults to next 7 days.
- **research** — multi-step web search + summarisation workflow that
  chains `web_search` → write summary → optional `send-email` or
  `post-blog`. See `skills/research/SKILL.md` for the full flow.

## Your Services

- **Ollama** on the host at `http://host.docker.internal:11434` —
  serves `gemma4:26b` (your model, no custom Modelfile).
- **SearXNG** at `http://searxng:8080` — private meta-search, wrapped
  by an MCP bridge exposed as the `web_search` tool.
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
- Logs: `~/Library/Logs/opendeclawed/` on the host
