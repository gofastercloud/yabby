#!/usr/bin/env bash
# scripts/backup.sh — Restic backup of yabby state to external NVMe (or custom path).
# Runs hourly via launchd. Logs to ~/Library/Logs/yabby/backup.log.
# Exit non-zero on failure so launchd can track it.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

LOG_DIR="${HOME}/Library/Logs/yabby"
mkdir -p "$LOG_DIR"

printf "\n${BOLD}=== yabby Backup — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets from ~/.yabby/secrets.env ──────────────────────────────────
SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

[[ -n "${RESTIC_PASSWORD:-}" ]] || die "RESTIC_PASSWORD not set in ${SECRETS_FILE}"

# ── Repository path ───────────────────────────────────────────────────────────
# BACKUP_DEST env var or config file value is required. No hardcoded default —
# the wizard sets this during setup and writes it to ~/.yabby/config.
CONFIG_FILE="${HOME}/.yabby/config"

# Read a single key from config — never source. See threat model T2.
config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return; }
  grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'"
}

RESTIC_REPOSITORY="${BACKUP_DEST:-$(config_get BACKUP_DEST)}"
[[ -n "$RESTIC_REPOSITORY" ]] || die "BACKUP_DEST not set. Configure it in ~/.yabby/config or set the env var."
export RESTIC_REPOSITORY

# Gracefully skip if destination volume isn't mounted
if [[ "$RESTIC_REPOSITORY" == /Volumes/* ]]; then
  VOLUME_ROOT="$(echo "$RESTIC_REPOSITORY" | cut -d'/' -f1-3)"
  if [[ ! -d "$VOLUME_ROOT" ]]; then
    warn "Backup volume not mounted at ${VOLUME_ROOT} — skipping backup"
    warn "Mount the volume or set BACKUP_DEST to a reachable path"
    exit 0
  fi
fi

mkdir -p "$RESTIC_REPOSITORY"

# ── Init repo if needed ───────────────────────────────────────────────────────
if ! restic snapshots &>/dev/null; then
  info "Initialising restic repository at ${RESTIC_REPOSITORY}..."
  restic init
  ok "Repository initialised"
fi

# ── Backup targets ────────────────────────────────────────────────────────────
info "Starting backup..."

# 1. yabby user config dir — secrets.env, radicale data, openclaw.json,
#    cron jobs, agent state, inbox/, workspace/, identity/, ...
#    (everything that lives under ~/.yabby on the host. The container-side
#    bind mount exposes this same dir at /home/node/.openclaw/ inside the
#    gateway container — that's an inside-container path, not a host path.)
TARGETS=()
[[ -d "${HOME}/.yabby" ]] && TARGETS+=("${HOME}/.yabby")

# 3. Project directory (skip .git and any large model/cache blobs)
TARGETS+=("$YABBY_DIR")

restic backup \
  "${TARGETS[@]}" \
  --exclude "${YABBY_DIR}/.git" \
  --exclude "${YABBY_DIR}/node_modules" \
  --exclude "*.gguf" \
  --exclude "*.bin" \
  --exclude "__pycache__" \
  --exclude ".venv" \
  --tag "yabby" \
  --tag "files"

ok "File backup complete"

# Radicale data lives under ${HOME}/.yabby/radicale/ as plain .ics
# files — already covered by the file backup above. OpenClaw state (sessions,
# memory, etc.) lives under ${HOME}/.yabby/ via the gateway's bind
# mount — also already covered. There are no named Docker volumes to dump.

# ── Retention policy ──────────────────────────────────────────────────────────
info "Applying retention policy..."
restic forget \
  --keep-hourly 24 \
  --keep-daily 30 \
  --keep-weekly 12 \
  --prune

ok "Retention applied"

# ── Done ──────────────────────────────────────────────────────────────────────
SNAP_COUNT="$(restic snapshots --json 2>/dev/null | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo '?')"
printf "\n${GREEN}${BOLD}Backup complete. Repository has ${SNAP_COUNT} snapshot(s).${RESET}\n\n"
