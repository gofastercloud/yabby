# Specialist Nodes

> **Status:** Implemented.

## Overview

A *specialist node* is a secondary OpenClaw instance running on a
Raspberry Pi (Pi5 8GB or Pi4 4-8GB). Specialist nodes are the **only**
place yabby uses Ollama — the primary Mac Mini moved to mlx-vlm in
v0.4.0 because mlx-vlm exposes the TurboQuant KV-cache flags that the
default model needs TurboQuant KV compression to fit in 24 GB of unified memory. The Pis
don't have enough RAM for that model anyway, so they run smaller
Llama-family models via Ollama and escalate hard tasks back to the
primary over the OpenClaw sessions API.

A specialist runs a **local Ollama sidecar** (llama3.2:3b on Pi5,
llama3.2:1b on Pi4) and handles routine tasks independently. Complex
tasks are escalated to the primary agent via the OpenClaw sessions API
over Tailscale.

The primary acts as orchestrator. The specialist is local-first — it only calls home when the task genuinely exceeds local model capability.

```
User → Telegram → Primary agent (Mac Mini, Qwen3.5 9B)
                       │
                       └── sessions API over Tailscale → Specialist (RPi)
                                                              │
                                                              └── Local Ollama
                                                                  (llama3.2:3b/1b)
```

## Hardware in Use

| Device | RAM | Model | Suggested role |
|--------|-----|-------|----------------|
| Pi5 8GB | 8GB | gemma4:e2b | Research & synthesis |
| Pi4 8GB | 8GB | llama3.2:1b | Comms monitoring & alerting |
| Pi4 4GB | 4GB | llama3.2:1b | Task runner & scheduler |

## Setup Flow

### 1. Provision the SD card (MacBook)

```bash
bash scripts/provision-specialist.sh \
  --name research \
  --device /dev/disk4 \
  --wifi-ssid "HomeNetwork" \
  --wifi-password "..."
```

This writes Raspberry Pi OS Lite, injects `firstrun.sh` (generated from `scripts/specialist-firstrun.sh.template`), and configures SSH keys. The Pi boots headless.

### 2. First boot (on the Pi)

`firstrun.sh` runs automatically on first boot:
- Sets hostname, locale, timezone
- Installs dependencies: Docker CE, git, uv, tailscale, python3
- Clones yabby
- Starts Tailscale and joins the tailnet (Tailscale auth key baked in at provision time)
- Pulls the Ollama sidecar image and the base model
- Triggers `wizard.py --specialist`

### 3. Non-interactive wizard (on the Pi)

```bash
uv run python3 scripts/wizard.py --specialist
```

The wizard:
- Reads config from `~/.yabby/config` (written by `firstrun.sh` from provision-time values)
- Starts `docker-compose.specialist.yml`
- Creates the composite `specialist` Ollama model: `ollama create specialist -f configs/Modelfile.specialist`
- Installs and enables the systemd timers

### 4. Register the specialist on the primary

```bash
bash scripts/register-specialist.sh --name research --tailscale-fqdn research.tailXXXX.ts.net
```

This generates a JSON block. Paste it into the `specialists` section of `openclaw/openclaw.json` and restart the primary gateway:

```bash
docker compose restart openclaw-gateway
```

## Specialist Container Stack

`docker-compose.specialist.yml` is a stripped-down single-container stack:

| Container | Purpose |
|-----------|---------|
| `openclaw-gateway` | The agent itself |
| `ollama` | Local LLM sidecar (llama3.2:3b or 1b) |

No Radicale, no Blocky, no SearXNG, no egress-firewall. The specialist has no local mail, calendar, DNS filter, or search engine — it uses the primary's services over Tailscale when it needs them (via escalation or direct Tailscale-routed HTTP). Outbound email still routes through the primary's Resend integration; the specialist never talks to Resend directly.

## How Delegation Works

### Primary → Specialist

The primary uses the `sessions_spawn` tool (or direct `bash+curl`) to create a task session on the specialist:

```bash
curl -X POST "https://${SPECIALIST_FQDN}:18789/api/sessions" \
  -H "Authorization: Bearer ${OPENCLAW_GATEWAY_AUTH}" \
  -H "Content-Type: application/json" \
  -d '{"task": "Summarise these 50 emails and return key themes", "context": "..."}'
```

Poll `GET /api/sessions/{id}` until `status == complete`. The primary returns the result to the user.

### Specialist → Primary (escalation)

When a task exceeds local capability, the specialist creates a session on the primary the same way, using `PRIMARY_OPENCLAW_URL` and `OPENCLAW_GATEWAY_AUTH` from its local config.

See `openclaw/SOUL.specialist.md` for the agent-level escalation protocol.

## Authentication

All inter-node API calls use `OPENCLAW_GATEWAY_AUTH` (a shared secret, stored in macOS Keychain on the primary and in `~/.yabby/config` on the Pi). The Tailscale ACL restricts which tailnet devices can reach port 18789 — only devices tagged `tag:yabby-node` can connect.

For new nodes: add the tag in the Tailscale admin console and add the node to the ACL policy before registration.

## Health Monitoring

Specialist nodes are monitored by systemd timers (not launchd — these are Linux devices):

| Unit | Schedule | Purpose |
|------|----------|---------|
| `yabby-specialist-health.timer` | Every 5 minutes | Health check (local Ollama, containers, Tailscale, primary reachability, disk) |
| `yabby-specialist-update.timer` | Sunday 03:00 | Pull latest git + images, update model, restart stack |

Enable on first boot:
```bash
sudo systemctl enable --now yabby-specialist-health.timer
sudo systemctl enable --now yabby-specialist-update.timer
```

Check recent health logs:
```bash
journalctl -u yabby-specialist-health.service -n 50
```

## Manual Operations

```bash
# Run health check manually
bash scripts/health-check-specialist.sh

# Run update manually
bash scripts/update-specialist.sh

# Check container status
docker compose -f docker-compose.specialist.yml ps

# Rebuild specialist model
docker compose -f docker-compose.specialist.yml exec ollama \
  ollama create specialist -f /modelfiles/Modelfile.specialist
```

## Tailscale ACL Setup

Add to your Tailscale ACL policy (`tailscale.com/admin/acls`):

```json
{
  "tagOwners": {
    "tag:yabby-node": ["autogroup:owner"]
  },
  "acls": [
    {
      "action": "accept",
      "src": ["tag:yabby-node"],
      "dst": ["tag:yabby-node:18789"]
    }
  ]
}
```

Tag each specialist device: Settings → Machine → Tags → `tag:yabby-node`.

## Open Questions

- **Specialist-to-specialist delegation:** Currently only the primary can orchestrate. Should specialists be able to delegate to each other? Avoided for now — circular escalation is a footgun.
- **Specialist unavailability handling:** If the primary tries to delegate and the specialist is offline, the primary falls back to handling the task locally. Retry logic is not yet implemented.
- **Model updates:** `update-specialist.sh` runs `ollama pull` on the base model weekly. Ollama does not currently have a stable API for checking whether an update is available without pulling — so every weekly update pulls regardless.
- **mTLS vs shared secret:** Current auth is a shared secret over Tailscale (encrypted transport). mTLS would be stronger. Not worth the operational complexity until there are more than 3 nodes.
