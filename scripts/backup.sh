#!/usr/bin/env bash
# scripts/backup.sh — Restic backup of OpenDeclawed state to external NVMe (or custom path).
# Runs hourly via launchd. Logs to ~/Library/Logs/opendeclawed/backup.log.
# Exit non-zero on failure so launchd can track it.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

LOG_DIR="${HOME}/Library/Logs/opendeclawed"
mkdir -p "$LOG_DIR"

printf "\n${BOLD}=== OpenDeclawed Backup — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets from ~/.opendeclawed/secrets.env ──────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

[[ -n "${RESTIC_PASSWORD:-}" ]] || die "RESTIC_PASSWORD not set in ${SECRETS_FILE}"

# ── Repository path ───────────────────────────────────────────────────────────
# BACKUP_DEST env var or config file value is required. No hardcoded default —
# the wizard sets this during setup and writes it to ~/.opendeclawed/config.
CONFIG_FILE="${HOME}/.opendeclawed/config"

# Read a single key from config — never source. See threat model T2.
config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return; }
  grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'"
}

RESTIC_REPOSITORY="${BACKUP_DEST:-$(config_get BACKUP_DEST)}"
[[ -n "$RESTIC_REPOSITORY" ]] || die "BACKUP_DEST not set. Configure it in ~/.opendeclawed/config or set the env var."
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

# ── Alpine image (pinned digest) ─────────────────────────────────────────────
# ALPINE_BACKUP_IMAGE is written to config by the wizard at install time.
# To re-pin manually: docker pull alpine:3.21 && \
#   docker inspect --format '{{index .RepoDigests 0}}' alpine:3.21
# Paste the result as ALPINE_BACKUP_IMAGE in ~/.opendeclawed/config.
ALPINE_BACKUP_IMAGE="$(config_get ALPINE_BACKUP_IMAGE)"
if [[ -z "$ALPINE_BACKUP_IMAGE" ]]; then
  # Fall back to tag — warn so the user knows pinning is missing.
  warn "ALPINE_BACKUP_IMAGE not pinned in config — using alpine:3.21 tag (supply chain risk)"
  ALPINE_BACKUP_IMAGE="alpine:3.21"
fi

# ── Init repo if needed ───────────────────────────────────────────────────────
if ! restic snapshots &>/dev/null; then
  info "Initialising restic repository at ${RESTIC_REPOSITORY}..."
  restic init
  ok "Repository initialised"
fi

# ── Backup targets ────────────────────────────────────────────────────────────
info "Starting backup..."

# 1. OpenClaw config and memory
TARGETS=()
[[ -d "${HOME}/.openclaw" ]] && TARGETS+=("${HOME}/.openclaw")

# 2. Project directory (skip .git and any large model/cache blobs)
TARGETS+=("$OPENDECLAWED_DIR")

restic backup \
  "${TARGETS[@]}" \
  --exclude "${OPENDECLAWED_DIR}/.git" \
  --exclude "${OPENDECLAWED_DIR}/node_modules" \
  --exclude "*.gguf" \
  --exclude "*.bin" \
  --exclude "__pycache__" \
  --exclude ".venv" \
  --tag "opendeclawed" \
  --tag "files"

ok "File backup complete"

# 3. Docker volume: stalwart-data
info "Backing up stalwart-data Docker volume..."
if docker info &>/dev/null && docker volume inspect stalwart-data &>/dev/null 2>&1; then
  docker run --rm \
    -v stalwart-data:/data:ro \
    --entrypoint "" \
    "${ALPINE_BACKUP_IMAGE}" \
    tar -czC /data . \
  | restic backup \
      --stdin \
      --stdin-filename "docker-volumes/stalwart-data.tar.gz" \
      --tag "opendeclawed" \
      --tag "docker-volume"
  ok "stalwart-data volume backed up"
else
  warn "stalwart-data volume not found or Docker not running — skipping"
fi

# 4. Docker volume: openclaw-data
info "Backing up openclaw-data Docker volume..."
if docker info &>/dev/null && docker volume inspect openclaw-data &>/dev/null 2>&1; then
  docker run --rm \
    -v openclaw-data:/data:ro \
    --entrypoint "" \
    "${ALPINE_BACKUP_IMAGE}" \
    tar -czC /data . \
  | restic backup \
      --stdin \
      --stdin-filename "docker-volumes/openclaw-data.tar.gz" \
      --tag "opendeclawed" \
      --tag "docker-volume"
  ok "openclaw-data volume backed up"
else
  warn "openclaw-data volume not found or Docker not running — skipping"
fi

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
