#!/usr/bin/env bash
# scripts/restore.sh — Interactive restic restore helper.
# Lists snapshots, prompts for selection, and restores safely (no silent overwrites).
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
prompt(){ printf "${BOLD}%s${RESET} " "$*"; }

# ── Secrets from ~/.opendeclawed/secrets.env ──────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

[[ -n "${RESTIC_PASSWORD:-}" ]] || die "RESTIC_PASSWORD not set in ${SECRETS_FILE}"

DEFAULT_BACKUP_DEST="/Volumes/EXTNVMESSD1/backups/opendeclawed"
RESTIC_REPOSITORY="${BACKUP_DEST:-$DEFAULT_BACKUP_DEST}"
export RESTIC_REPOSITORY

[[ -d "$RESTIC_REPOSITORY" ]] || die "Repository not found at ${RESTIC_REPOSITORY}"

printf "\n${BOLD}=== OpenDeclawed Restore Helper ===${RESET}\n\n"

# ── 1. List snapshots ─────────────────────────────────────────────────────────
info "Available snapshots:"
restic snapshots --compact
printf "\n"

# ── 2. Select snapshot ────────────────────────────────────────────────────────
prompt "Enter snapshot ID to restore (or 'latest'):"
read -r SNAPSHOT_ID
SNAPSHOT_ID="${SNAPSHOT_ID:-latest}"

# ── 3. Restore mode ──────────────────────────────────────────────────────────
printf "\n${BOLD}Restore options:${RESET}\n"
printf "  1) Restore everything to a temporary review directory (safe default)\n"
printf "  2) Restore a specific path\n"
printf "  3) List files in snapshot (no restore)\n"
printf "\n"
prompt "Choice [1/2/3]:"
read -r CHOICE

case "$CHOICE" in
  1)
    # Safe default: restore to a temp directory for review
    RESTORE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/opendeclawed-restore-XXXXXX")"
    info "Restoring snapshot ${SNAPSHOT_ID} to ${RESTORE_DIR}..."
    restic restore "$SNAPSHOT_ID" --target "$RESTORE_DIR"
    ok "Restored to: ${RESTORE_DIR}"
    printf "\n${YELLOW}Review the files before copying them to their original locations.${RESET}\n"
    printf "Nothing has been overwritten.\n\n"
    printf "Common paths inside the restore:\n"
    ls "$RESTORE_DIR" 2>/dev/null || true
    ;;

  2)
    # Restore a specific path
    printf "\n${BOLD}Examples:${RESET}\n"
    printf "  /Users/YOU/.openclaw/openclaw.json   — restore just the agent config\n"
    printf "  /Users/YOU/.openclaw/                — restore entire openclaw dir\n"
    printf "  /Users/YOU/.opendeclawed/radicale/   — restore Radicale CalDAV data\n"
    printf "  docker-volumes/openclaw-data.tar.gz  — restore the openclaw-data volume archive\n\n"
    prompt "Path to restore (as it appears in the snapshot):"
    read -r RESTORE_PATH

    RESTORE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/opendeclawed-restore-XXXXXX")"
    info "Restoring '${RESTORE_PATH}' from snapshot ${SNAPSHOT_ID} to ${RESTORE_DIR}..."
    restic restore "$SNAPSHOT_ID" --target "$RESTORE_DIR" --include "$RESTORE_PATH"
    ok "Restored to: ${RESTORE_DIR}"
    printf "\nRestored files:\n"
    find "$RESTORE_DIR" -type f | sort

    printf "\n"
    prompt "Copy restored files to original locations? This WILL overwrite existing files. [y/N]:"
    read -r CONFIRM
    if [[ "${CONFIRM,,}" == "y" ]]; then
      # rsync with --no-clobber unless confirmed; use --backup to keep originals
      BACKUP_SUFFIX=".bak.$(date +%Y%m%d%H%M%S)"
      rsync -av --backup --suffix="$BACKUP_SUFFIX" \
        "${RESTORE_DIR}/" "/" \
        --exclude "${RESTORE_DIR}"
      ok "Files restored (originals kept with suffix ${BACKUP_SUFFIX})"
    else
      info "Not copying — files remain in ${RESTORE_DIR} for manual review"
    fi
    ;;

  3)
    info "Files in snapshot ${SNAPSHOT_ID}:"
    restic ls "$SNAPSHOT_ID"
    ;;

  *)
    die "Invalid choice: ${CHOICE}"
    ;;
esac

printf "\n${GREEN}${BOLD}Done.${RESET}\n\n"
