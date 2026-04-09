#!/usr/bin/env bash
# scripts/provision-specialist.sh — Write an RPi5 SD card for zero-touch first boot.
#
# Run this on the MacBook BEFORE inserting the SD card into the Raspberry Pi 5.
# It writes firstrun.sh, config, and SSH keys to the boot partition so the Pi
# configures itself on first boot without any manual intervention.
#
# Prerequisites:
#   - Raspberry Pi Imager used to flash Raspberry Pi OS Lite (64-bit) to SD card
#   - SD card inserted and mounted (boot partition appears as /Volumes/bootfs)
#   - ~/.ssh/opendeclawed.pub must exist (created by install.sh)
#
# Usage: bash scripts/provision-specialist.sh
set -euo pipefail

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
prompt()     { printf "${BOLD}%s${RESET}: " "$*"; }
prompt_masked() {
  # Read a value without echoing (password-style).
  printf "${BOLD}%s${RESET}: " "$*"
  local val
  IFS= read -rs val
  printf '\n'
  printf '%s' "$val"
}

# ── Resolve project dir ───────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

# ── Header ────────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== OpenDeclawed — Specialist Node Provisioner ===${RESET}\n"
printf "Writes a Raspberry Pi 5 SD card for zero-touch first boot.\n\n"

# ── 1. Verify SSH public key exists ───────────────────────────────────────────
SSH_PUB_KEY_PATH="${HOME}/.ssh/opendeclawed.pub"
if [[ ! -f "$SSH_PUB_KEY_PATH" ]]; then
  die "SSH public key not found at ${SSH_PUB_KEY_PATH}. Run install.sh first."
fi
SSH_PUB_KEY="$(cat "$SSH_PUB_KEY_PATH")"
ok "SSH public key found: ${SSH_PUB_KEY_PATH}"

# ── 2. Locate the boot partition ──────────────────────────────────────────────
info "Detecting Raspberry Pi OS boot partition..."

BOOT_VOLUME=""

if [[ -d "/Volumes/bootfs" ]]; then
  BOOT_VOLUME="/Volumes/bootfs"
  ok "Found boot partition at ${BOOT_VOLUME}"
else
  # Enumerate FAT32 volumes under /Volumes and let user pick.
  info "'/Volumes/bootfs' not found. Scanning for FAT32 volumes..."
  mapfile -t FAT_VOLUMES < <(
    diskutil list \
      | grep -E 'FAT_32|DOS_FAT' \
      | awk '{print $NF}' \
      | while read -r disk; do
          vol="$(diskutil info "$disk" 2>/dev/null | grep 'Mount Point' | awk -F': ' '{print $2}' | xargs)"
          [[ -n "$vol" && -d "$vol" ]] && printf '%s\n' "$vol"
        done
  )
  if [[ ${#FAT_VOLUMES[@]} -eq 0 ]]; then
    die "No mounted FAT32 volumes found. Insert the SD card and try again."
  elif [[ ${#FAT_VOLUMES[@]} -eq 1 ]]; then
    BOOT_VOLUME="${FAT_VOLUMES[0]}"
    ok "Found single FAT32 volume: ${BOOT_VOLUME}"
  else
    printf "\nMultiple FAT32 volumes found:\n"
    for i in "${!FAT_VOLUMES[@]}"; do
      printf "  [%d] %s\n" "$((i+1))" "${FAT_VOLUMES[$i]}"
    done
    printf "\n"
    prompt "Select boot partition number [1-${#FAT_VOLUMES[@]}]"
    read -r SELECTION
    idx=$(( SELECTION - 1 ))
    if [[ $idx -lt 0 || $idx -ge ${#FAT_VOLUMES[@]} ]]; then
      die "Invalid selection: ${SELECTION}"
    fi
    BOOT_VOLUME="${FAT_VOLUMES[$idx]}"
    ok "Using: ${BOOT_VOLUME}"
  fi
fi

# Sanity check: cmdline.txt must exist for this to be a Pi boot partition.
if [[ ! -f "${BOOT_VOLUME}/cmdline.txt" ]]; then
  die "${BOOT_VOLUME}/cmdline.txt not found — this may not be a Raspberry Pi OS boot partition."
fi

# ── 3. Collect configuration ──────────────────────────────────────────────────
printf "\n${BOLD}--- Configuration ---${RESET}\n\n"

# Specialist name
while true; do
  prompt "Specialist name (e.g. 'research', 'ops') — used as hostname and agent persona"
  read -r SPECIALIST_NAME
  if [[ "$SPECIALIST_NAME" =~ ^[a-z][a-z0-9-]{0,30}$ ]]; then
    break
  fi
  warn "Name must be lowercase alphanumeric with hyphens, starting with a letter, max 31 chars."
done

# Tailscale auth key
TAILSCALE_AUTH_KEY="$(prompt_masked "Tailscale auth key (tskey-auth-...) — treat as sensitive")"
if [[ -z "$TAILSCALE_AUTH_KEY" ]]; then
  die "Tailscale auth key cannot be empty."
fi
if [[ ! "$TAILSCALE_AUTH_KEY" =~ ^tskey- ]]; then
  warn "Auth key doesn't start with 'tskey-' — double-check this is a valid Tailscale auth key."
fi

# Primary Tailscale FQDN
while true; do
  prompt "Primary Mac Mini Tailscale FQDN (e.g. 'claw.tailnet.ts.net')"
  read -r PRIMARY_TAILSCALE_FQDN
  if [[ "$PRIMARY_TAILSCALE_FQDN" =~ \. ]]; then
    break
  fi
  warn "FQDN must contain at least one dot (e.g. claw.tailnet.ts.net)."
done

# Derive MagicDNS suffix from FQDN (everything after the first label).
DERIVED_SUFFIX="${PRIMARY_TAILSCALE_FQDN#*.}"
prompt "Tailscale MagicDNS suffix [${DERIVED_SUFFIX}]"
read -r TAILSCALE_DNS_SUFFIX
TAILSCALE_DNS_SUFFIX="${TAILSCALE_DNS_SUFFIX:-$DERIVED_SUFFIX}"

# Primary SSH user
DEFAULT_PRIMARY_USER="${USER:-pi}"
prompt "SSH username on primary Mac Mini [${DEFAULT_PRIMARY_USER}]"
read -r PRIMARY_USER
PRIMARY_USER="${PRIMARY_USER:-$DEFAULT_PRIMARY_USER}"

# Timezone
DEFAULT_TZ="${TZ:-UTC}"
prompt "Timezone for specialist node [${DEFAULT_TZ}]"
read -r SPECIALIST_TZ
SPECIALIST_TZ="${SPECIALIST_TZ:-$DEFAULT_TZ}"

# ── 4. Generate credentials ───────────────────────────────────────────────────
printf "\n${BOLD}--- Generating credentials ---${RESET}\n\n"

LF_AGENT_PASSWORD="$(openssl rand -hex 24)"
OPENCLAW_GATEWAY_TOKEN="$(openssl rand -hex 32)"
ok "Generated LF_AGENT_PASSWORD (Stalwart mailbox password)"
ok "Generated OPENCLAW_GATEWAY_TOKEN"

# ── 5. Write /Volumes/bootfs/ssh (enables SSH on first boot) ─────────────────
info "Enabling SSH on first boot..."
touch "${BOOT_VOLUME}/ssh"
ok "Wrote ${BOOT_VOLUME}/ssh"

# ── 6. Write specialist-config.env ───────────────────────────────────────────
info "Writing specialist-config.env..."
CONFIG_ENV_PATH="${BOOT_VOLUME}/specialist-config.env"

cat > "$CONFIG_ENV_PATH" <<EOF
# OpenDeclawed specialist node configuration.
# Sourced by firstrun.sh on first boot.
# SENSITIVE — contains auth key. firstrun.sh deletes this file after joining Tailscale.
SPECIALIST_NAME=${SPECIALIST_NAME}
TAILSCALE_AUTH_KEY=${TAILSCALE_AUTH_KEY}
PRIMARY_TAILSCALE_FQDN=${PRIMARY_TAILSCALE_FQDN}
TAILSCALE_DNS_SUFFIX=${TAILSCALE_DNS_SUFFIX}
PRIMARY_USER=${PRIMARY_USER}
LF_AGENT_USER=${SPECIALIST_NAME}@${PRIMARY_TAILSCALE_FQDN}
LF_AGENT_PASSWORD=${LF_AGENT_PASSWORD}
OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN}
TZ=${SPECIALIST_TZ}
EOF

chmod 600 "$CONFIG_ENV_PATH"
ok "Wrote ${CONFIG_ENV_PATH} (mode 600)"

# Unset auth key from this process's environment immediately after writing.
unset TAILSCALE_AUTH_KEY

# ── 7. Write authorized_keys ─────────────────────────────────────────────────
info "Writing authorized_keys..."
printf '%s\n' "$SSH_PUB_KEY" > "${BOOT_VOLUME}/authorized_keys"
ok "Wrote ${BOOT_VOLUME}/authorized_keys"

# ── 8. Substitute and write firstrun.sh ──────────────────────────────────────
info "Preparing firstrun.sh from template..."
TEMPLATE_PATH="${OPENDECLAWED_DIR}/scripts/specialist-firstrun.sh.template"
if [[ ! -f "$TEMPLATE_PATH" ]]; then
  die "Template not found: ${TEMPLATE_PATH}"
fi

FIRSTRUN_PATH="${BOOT_VOLUME}/firstrun.sh"

# The template sources specialist-config.env for runtime vars.
# We only substitute the repo URL here, which must be literal in the script.
OPENDECLAWED_REPO_URL="https://github.com/gofastercloud/opendeclawed.git"
sed "s|{{OPENDECLAWED_REPO_URL}}|${OPENDECLAWED_REPO_URL}|g" \
  "$TEMPLATE_PATH" > "$FIRSTRUN_PATH"

chmod +x "$FIRSTRUN_PATH"
ok "Wrote ${FIRSTRUN_PATH}"

# ── 9. Patch cmdline.txt to run firstrun.sh on first boot ────────────────────
info "Patching cmdline.txt..."
CMDLINE_PATH="${BOOT_VOLUME}/cmdline.txt"
CMDLINE="$(cat "$CMDLINE_PATH")"

FIRSTRUN_ARGS="systemd.run=/boot/firstrun.sh systemd.run_success_action=reboot systemd.run_failure_action=poweroff-force"

if printf '%s' "$CMDLINE" | grep -qF "firstrun.sh"; then
  warn "cmdline.txt already contains firstrun.sh — skipping patch (re-provision?)"
elif printf '%s' "$CMDLINE" | grep -qF "rootwait"; then
  # Insert firstrun args before rootwait.
  PATCHED_CMDLINE="${CMDLINE/rootwait/${FIRSTRUN_ARGS} rootwait}"
  printf '%s\n' "$PATCHED_CMDLINE" > "$CMDLINE_PATH"
  ok "Patched cmdline.txt (inserted before rootwait)"
else
  # rootwait not found — append.
  printf '%s %s\n' "$CMDLINE" "$FIRSTRUN_ARGS" > "$CMDLINE_PATH"
  warn "rootwait not found in cmdline.txt — appended firstrun args at end."
fi

# ── 10. Summary ───────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Provisioning Complete ===${RESET}\n\n"

printf "${YELLOW}${BOLD}SECURITY WARNING:${RESET}\n"
printf "  The SD card at ${BOOT_VOLUME} contains a Tailscale auth key.\n"
printf "  Treat it as sensitive until firstrun.sh runs and deletes it.\n"
printf "  Do not leave the SD card unattended or share images of it.\n\n"

printf "${BOLD}Generated credentials (save these now — not stored on Mac):${RESET}\n"
printf "  Specialist name:         %s\n" "$SPECIALIST_NAME"
printf "  Stalwart mailbox user:   %s@%s\n" "$SPECIALIST_NAME" "$PRIMARY_TAILSCALE_FQDN"
printf "  Stalwart mailbox pass:   %s\n" "$LF_AGENT_PASSWORD"
printf "  OpenClaw gateway token:  %s\n" "$OPENCLAW_GATEWAY_TOKEN"
printf "\n"

printf "${BOLD}Next steps:${RESET}\n"
printf "  1. On the primary Mac Mini, create the Stalwart mailbox for this specialist:\n"
printf "     mailbox user: %s@<your-domain>  password: %s\n" "$SPECIALIST_NAME" "$LF_AGENT_PASSWORD"
printf "  2. Eject the SD card:  diskutil eject %s\n" "$BOOT_VOLUME"
printf "  3. Insert the SD card into the Raspberry Pi 5 and power it on.\n"
printf "  4. Watch the Tailscale admin console for '%s' to appear.\n" "$SPECIALIST_NAME"
printf "  5. SSH in after it appears:  ssh pi@%s.%s\n" "$SPECIALIST_NAME" "$TAILSCALE_DNS_SUFFIX"
printf "  6. Check firstrun log if anything looks wrong:  cat /boot/firstrun.log\n"
printf "\n"
