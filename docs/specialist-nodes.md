# Specialist Nodes — Design Spec

> **Status:** Planned — not yet implemented.
> Track at: [GitHub Issues](../../issues) · Roadmap item in README.

## Overview

A *specialist node* is a secondary OpenClaw instance, typically on a low-power device (Raspberry Pi 5, Mac mini, old MacBook), that the primary agent can delegate tasks to. The primary acts as an orchestrator; the specialist handles specific workloads (research, summarisation, long-running analysis, coding, etc.).

```
User → Telegram → Primary agent (Mac Mini)
                       │
                       └── sessions_spawn / HTTP → Specialist (RPi5)
                                                        │
                                                        └── Uses primary's Ollama
                                                            via Tailscale
```

The specialist does not run its own LLM — it uses the primary's Ollama endpoint over Tailscale. This keeps inference on the beefy Apple Silicon hardware and the specialist lightweight.

## Proposed CLI

```bash
# Target device by LAN IP (before Tailscale is set up)
./install.sh --specialist --target pi@192.168.1.42 --name research

# Or if specialist is already on the tailnet
./install.sh --specialist --target pi@100.x.x.x --name research
```

## Setup Flow

The wizard SSH's to the LAN IP first, sets up Tailscale on the specialist, then reconnects via the Tailscale IP for the rest of the configuration. This is the only correct order — you can't use Tailscale to set up Tailscale.

```
Primary wizard
  │
  ├─ 1. SSH to LAN IP (192.168.x.x)
  │       detect OS, install deps, install Tailscale
  │       prompt for Tailscale auth key
  │       `tailscale up` on specialist
  │
  ├─ 2. Detect new Tailscale IP (100.x.x.x)
  │       close LAN SSH session
  │       reconnect via Tailscale IP
  │
  └─ 3. Complete setup over Tailscale tunnel
          deploy OpenClaw (specialist profile)
          configure Ollama endpoint → primary
          provision a Resend sub-identity for the specialist
          create CalDAV user on primary Radicale
          install delegation skill on primary
```

Future: an OpenClaw skill on the primary that can SSH to a new device and run this flow autonomously — "add a specialist at 192.168.1.42" as a natural language command.

## What `--specialist` Does

### On the primary (orchestrator)

1. Provisions a Resend sub-identity for `{name}@{domain}` (e.g. `research@bordersquirrel.io`) and a CalDAV user on the primary's Radicale
2. Generates SSH keypair for primary → specialist communication (stored in Keychain)
3. Registers the specialist in the primary's OpenClaw config as a delegate endpoint
4. Installs a delegation skill in the primary's OpenClaw that knows how to call the specialist

### On the specialist (via SSH)

1. Detects hardware (ARM64/x86, RAM, OS — Raspberry Pi OS, Ubuntu, macOS)
2. Installs dependencies: Docker (or OrbStack on macOS), git, uv
3. Clones opendeclawed
4. Runs a minimal wizard (non-interactive, config passed from primary):
   - `OLLAMA_BASE_URL`: primary's Ollama endpoint on Tailscale
   - `RESEND_API_KEY`: scoped to the specialist's sub-identity
   - `RADICALE_USER`/`RADICALE_PASSWORD`: CalDAV creds against the primary's Radicale (over Tailscale)
   - `SPECIALIST_NAME`: the name for this agent's persona
   - `OPENCLAW_GATEWAY_AUTH`: shared secret for primary → specialist API calls
5. Starts OpenClaw container (specialist profile — no Radicale, no Blocky, no SearXNG, no egress-firewall)
6. Configures Tailscale on specialist (prompts for auth key if not already connected)
7. Installs health monitoring that reports back to primary

### Delegation skill on primary

A simple OpenClaw skill that:
- Knows the specialist's Tailscale IP and OpenClaw gateway port
- Can spawn a session on the specialist via the OpenClaw sessions API
- Returns the result to the primary agent
- Example: "Hey research assistant, summarise these 50 emails and give me the key themes"

## Requirements

- Specialist device must be on the same Tailscale network (no static IP needed)
- SSH access from primary to specialist (key-based, Tailscale IP)
- Specialist needs: Docker (Linux) or OrbStack (macOS), 2GB+ RAM
- Tailscale auth key for specialist (prompted during setup)

## Specialist Container Profile

A stripped-down `docker-compose.specialist.yml` with only:
- `openclaw-gateway` — the agent itself
- No Radicale (uses primary's CalDAV over Tailscale)
- No Blocky (uses primary's over Tailscale, or system DNS)
- No SearXNG (uses primary's over Tailscale)
- No egress-firewall (primary controls the network)

Ollama endpoint: `http://{primary-tailscale-ip}:11434/v1`

## Personas (Examples)

| Name | Role | Suggested prompt focus |
|------|------|----------------------|
| `research` | Research & summarisation | Long-form reading, web research, synthesis |
| `coder` | Code generation & review | Technical tasks, file editing, shell commands |
| `comms` | Comms & drafting | Email drafting, meeting notes, scheduling |

## Open Questions

- Should the specialist use a local small model (e.g. `gemma4:e4b`) for latency-sensitive tasks and fall back to primary for heavy inference? Or always use primary?
- How does the delegation skill handle specialist unavailability (offline RPi, etc.)?
- Should specialists be able to delegate to each other, or only the primary can orchestrate?
- Authentication model: shared secret, mTLS, or Tailscale ACL tags?

## Related

- Tailscale ACL tags for restricting which tailnet devices can reach which OpenClaw ports
- OpenClaw `sessions_spawn` and `sessions_send` tools (already allowlisted in primary config)
- Radicale per-user collections + Resend sub-identities (one per specialist)
