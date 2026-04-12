# Non-interactive install — env var manifest

`bootstrap.sh` and `install.sh` are designed for two audiences:

1. **First-time users** running them by hand. The default behaviour is a
   friendly Rich-style TUI that prompts for everything and explains why
   each input matters.
2. **Repeat / automated installs** (CI, dress-rehearsal rebuilds, fleet
   provisioning, scripted recovery). For this audience, every prompt
   has a corresponding `YABBY_*` env var that suppresses the prompt and
   uses the env value directly.

This document is the full manifest of those env vars. Set the ones you
want, run the script, and you'll get a fully hands-off install.

## Setting `YABBY_NONINTERACTIVE`

```bash
export YABBY_NONINTERACTIVE=1
```

When set:

- Every prompt that has a corresponding `YABBY_*` env var uses that
  env var directly.
- Every prompt that does **not** have an env var set, and does **not**
  have a sensible default, becomes a **hard error** (the script
  `die`s with a clear "X is required in non-interactive mode" message).
- Prompts that *do* have a default (e.g. hostname falls back to the
  current `scutil --get HostName`) silently use the default.

This is the right setting for any non-human-driven invocation. It
guarantees the script never blocks on stdin and never silently picks
a value you didn't approve.

If `YABBY_NONINTERACTIVE` is unset, missing env vars fall back to
their interactive prompts — the script behaves exactly as it always
has for first-time users.

## bootstrap.sh — Mini-side env vars

These are consumed by `bootstrap.sh` running on the Mac Mini itself.

| Env var | Required? | Default | What it controls |
|---|---|---|---|
| `YABBY_NONINTERACTIVE` | no | unset | Master flag — set to `1` to fail-fast on any missing required value instead of prompting. |
| `YABBY_HOSTNAME` | no | current `scutil --get HostName` | Hostname for the Mini. Becomes the Tailscale device name. |
| `YABBY_TZ` | no | current `systemsetup -gettimezone` | Timezone. Examples: `UTC`, `America/New_York`, `Australia/Sydney`, `Europe/London`. |
| `YABBY_FV` | no | `prompt` | FileVault behaviour. Values: `auto` / `yes` (enable now, no prompt), `skip` (continue without — INSECURE, testing only), `prompt` (ask interactively — the default). |
| `YABBY_TS_AUTHKEY` | yes (in non-interactive mode) | none | Tailscale auth key (`tskey-auth-...`). Create one at <https://login.tailscale.com/admin/settings/keys> with "Reusable: yes" and a 90-day expiry. |
| `YABBY_GPU_RESERVE_GB` | no | `4` | GB of unified memory to reserve for macOS + Docker containers. The remainder is given to the GPU via `iogpu.wired_limit_mb`. Must be >= 4. Example: on 24 GB hardware with reserve 4, wired limit = 20480 MB. |

## install.sh — MacBook-side env vars

These are consumed by `install.sh` running on the admin MacBook.

| Env var | Required? | Default | What it controls |
|---|---|---|---|
| `YABBY_NONINTERACTIVE` | no | unset | Master flag (see above). |
| `YABBY_MINI_HOST` | no | `claw` | Hostname of the Mini (must match what `bootstrap.sh` set). |
| `YABBY_MINI_USER` | no | `id -un` (current MacBook username) | Username on the Mini. |
| `YABBY_REPO_DIR` | no | `$HOME/Code/yabby` | Local clone path on the MacBook. |
| `YABBY_SSH_PASSPHRASE` | yes (in non-interactive mode) | none | Passphrase for the dedicated `~/.ssh/yabby` key. Set to a strong value. Setting to an empty string `''` is allowed but means anyone with read access to the key file has root on the Mini — only do this for ephemeral test installs. |

## What still needs human input even with all env vars set

Some steps cannot be eliminated by env vars alone — they're macOS
security gates that require physical interaction:

1. **macOS Setup Assistant** on first boot of a freshly-installed Mac.
   Create the local user, set the disk recovery key. Unavoidable
   without DEP/MDM enrollment.
2. **First console login** so the user has a valid
   `AuthenticationAuthority` record (FileVault needs this). Implicit
   in Setup Assistant.
3. **Enabling SSH for the very first time.** SSH must be on before
   you can SSH in. After Setup Assistant, run this one command at
   the keyboard:
   ```
   sudo systemsetup -setremotelogin on
   ```
   After that, every other step in `bootstrap.sh` and `install.sh`
   can be driven over SSH from the MacBook.
4. **Mini password input on the very first `ssh-copy-id`.** Chicken-
   and-egg of key auth. Reusable across runs (the key gets cached on
   the Mini after the first deposit).
5. **OrbStack first-run dialog** *might* still appear when
   `bootstrap.sh` calls `orb start` for the first time. If a System
   Settings dialog appears asking to allow the OrbStack privileged
   helper, **click DENY** — yabby uses OrbStack's canonical socket
   at `~/.orbstack/run/docker.sock` and does NOT need the
   `/var/run/docker.sock` symlink that the helper would install. Per
   <https://docs.orbstack.dev/faq>, all OrbStack features work with
   admin declined. Declining is the right answer.

## Worked example — fully automated install on a fresh Mini

```bash
# === On the Mini, after Setup Assistant + first login ===
# 1. Enable SSH (the only command that has to happen at the keyboard).
sudo systemsetup -setremotelogin on

# === On the MacBook, with the Mini reachable via Tailscale ===
# 2. Drive bootstrap.sh on the Mini over SSH, fully non-interactive.
ssh dave@claw.tailnet.ts.net 'bash -s' <<'BOOTSTRAP'
  export YABBY_NONINTERACTIVE=1
  export YABBY_HOSTNAME=claw
  export YABBY_TZ=Australia/Sydney
  export YABBY_FV=auto
  export YABBY_TS_AUTHKEY=tskey-auth-REPLACE_ME_REPLACE_ME
  curl -fsSL https://getyabby.com/bootstrap.sh | bash
BOOTSTRAP

# 3. Drive install.sh on the MacBook, fully non-interactive.
export YABBY_NONINTERACTIVE=1
export YABBY_MINI_HOST=claw
export YABBY_MINI_USER=dave
export YABBY_REPO_DIR=$HOME/Code/yabby
export YABBY_SSH_PASSPHRASE='your-strong-passphrase'
curl -fsSL https://getyabby.com/install.sh | bash

# 4. install.sh launches the wizard, which is driven by ~/.yabby/seed.json.
# See docs/seed-file.md for the seed file schema.
```

## Cross-references

- [`docs/seed-file.md`](seed-file.md) — schema for the wizard's
  `seed.json`, which carries the per-install secrets and config the
  wizard would otherwise prompt for.
- [`docs/dress-rehearsal.md`](dress-rehearsal.md) — runbook for the
  repeatable clean-install simulation that uses both this env var
  manifest and the seed file.
- [`SECURITY.md`](../SECURITY.md) — secrets handling policy. Don't
  commit env files containing `YABBY_TS_AUTHKEY` or
  `YABBY_SSH_PASSPHRASE` to git; treat them like `secrets.env`.
