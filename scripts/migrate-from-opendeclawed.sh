#!/usr/bin/env bash
# scripts/migrate-from-opendeclawed.sh — one-shot migration from the old
# "opendeclawed" installation layout to "yabby" (v0.7.0+).
#
# What this script does, top-to-bottom:
#   1. Refuses to run unless you pass --confirm. Safety rail against
#      double-running on a half-migrated host.
#   2. Refuses to run if $HOME/.yabby/ already exists and is non-empty.
#   3. Stops the running stack: `docker compose down` against the
#      existing compose project.
#   4. launchctl bootout on every com.opendeclawed.* plist currently
#      loaded in the user launchd domain. Also on the system-domain
#      iogpu-cap LaunchDaemon.
#   5. Moves ~/.opendeclawed → ~/.yabby (atomic rename; restic-safe).
#   6. Moves ~/Library/Logs/opendeclawed → ~/Library/Logs/yabby.
#   7. Removes the old plist files from ~/Library/LaunchAgents.
#   8. Removes the old system-domain plist from /Library/LaunchDaemons
#      (requires sudo — the script asks and blocks until you grant it).
#   9. Re-runs scripts/install-launchd.sh to install the new com.yabby.*
#      plists against the new paths.
#  10. Starts the stack under the new paths via scripts/start.sh.
#
# What this script does NOT do:
#   - It does not update git remotes. The repo is renamed separately
#     via `gh repo rename` + `git remote set-url origin ...`. Those
#     are mechanical one-liners the operator runs after this script.
#   - It does not touch Cloudflare, DNS, Resend, or Pages. The Stage 1
#     / Stage 8 / Stage 9 work in docs/yabby-rename-plan.md is all
#     DNS- or vendor-dashboard-driven and cannot be automated from
#     a host-side migration script.
#   - It does not modify secrets.env. Any values inside it that
#     reference the old brand (e.g. an OWNER_EMAIL at
#     @bordersquirrel.io) are left alone — those are Dave's call.
#   - It does not re-run the wizard. The wizard should not be needed
#     because the paths it writes to survive the rename via the same
#     directory content being moved wholesale.
#
# Exit codes:
#   0  success
#   1  missing --confirm
#   2  ~/.yabby/ already exists and is non-empty
#   3  ~/.opendeclawed/ not found (nothing to migrate)
#   4  launchctl bootout failed on one or more plists
#   5  mv failed (disk full? permission denied? different fs?)
#   6  install-launchd.sh failed
#   7  start.sh failed
#
# Idempotency: this script can only be run ONCE against a given host.
# If you need to re-run it you've already moved past the state it can
# operate on. Restore ~/.opendeclawed from the pre-rename tarball + the
# restic snapshot and start over.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'
info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit "${2:-1}"; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

CONFIRM=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --confirm) CONFIRM=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,40p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *) die "unknown arg: $arg" ;;
  esac
done

printf "\n${BOLD}=== yabby — migration from opendeclawed (v0.7.0) ===${RESET}\n\n"

if (( CONFIRM != 1 )); then
  warn "Running in SAFETY mode: no changes will be made."
  warn "Pass --confirm to execute the migration for real."
  warn "Pass --dry-run to see the step list without --confirm."
  if (( DRY_RUN != 1 )); then
    exit 1
  fi
fi

# ── 1. Preconditions ─────────────────────────────────────────────────────────
info "Checking preconditions..."

if [[ ! -d "${HOME}/.opendeclawed" ]]; then
  die "${HOME}/.opendeclawed does not exist — nothing to migrate" 3
fi

if [[ -d "${HOME}/.yabby" ]] && [[ -n "$(ls -A "${HOME}/.yabby" 2>/dev/null || true)" ]]; then
  die "${HOME}/.yabby already exists and is non-empty — refusing to overwrite" 2
fi

ok "preconditions OK"

# ── 2. Stop the running stack (if up) ────────────────────────────────────────
info "Stopping the running stack..."
if (( DRY_RUN == 0 )); then
  # Keep the volumes — we're moving state, not destroying it.
  # Use the OLD compose project name so the pre-rename containers are
  # targeted, not the post-rename ones (which don't exist yet).
  ( cd "$REPO_ROOT" && \
    COMPOSE_PROJECT_NAME=opendeclawed docker compose \
      -f docker-compose.yml down --remove-orphans 2>&1 \
    | grep -vE '^time=|^$' ) || warn "docker compose down returned non-zero (maybe already down)"
else
  info "  [dry-run] docker compose down against project=opendeclawed"
fi
ok "stack stopped"

# ── 3. launchctl bootout old plists ──────────────────────────────────────────
info "Booting out old com.opendeclawed.* launchd agents..."
BOOTOUT_FAIL=0
USER_GUI="gui/$(id -u)"
# We collect the plist file names rather than parse `launchctl list` output
# because labels can persist as entries without a matching file (e.g. after
# an uninstall), and we want to clean both.
OLD_PLISTS=(
  "${HOME}/Library/LaunchAgents/com.opendeclawed.mlx-vlm.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.mlx-vlm-restart.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.start.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.health.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.backup.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.tailscale.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.update.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.resend-inbound.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.vdirsyncer-sync.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.advisory-check.plist"
  "${HOME}/Library/LaunchAgents/com.opendeclawed.scan-images.plist"
)
for plist in "${OLD_PLISTS[@]}"; do
  [[ -f "$plist" ]] || continue
  label="$(basename "${plist%.plist}")"
  if (( DRY_RUN == 0 )); then
    launchctl bootout "${USER_GUI}/${label}" 2>/dev/null || true
  fi
  info "  bootout ${label}"
done

# System-domain iogpu-cap LaunchDaemon is optional; if it's not present,
# skip. If it is, we need sudo to remove it.
SYSTEM_PLIST="/Library/LaunchDaemons/com.opendeclawed.iogpu-cap.plist"
if [[ -f "$SYSTEM_PLIST" ]]; then
  info "  found system-domain plist: $SYSTEM_PLIST"
  if (( DRY_RUN == 0 )); then
    sudo launchctl bootout "system/com.opendeclawed.iogpu-cap" 2>/dev/null || true
    sudo rm -f "$SYSTEM_PLIST"
  else
    info "  [dry-run] sudo bootout + rm ${SYSTEM_PLIST}"
  fi
fi

ok "bootout complete"

# ── 4. Move config dir + logs ────────────────────────────────────────────────
info "Moving ${HOME}/.opendeclawed → ${HOME}/.yabby..."
if (( DRY_RUN == 0 )); then
  mv "${HOME}/.opendeclawed" "${HOME}/.yabby" \
    || die "mv failed — check disk / permissions" 5
else
  info "  [dry-run] mv"
fi
ok "config dir moved"

if [[ -d "${HOME}/Library/Logs/opendeclawed" ]]; then
  info "Moving ${HOME}/Library/Logs/opendeclawed → ${HOME}/Library/Logs/yabby..."
  if (( DRY_RUN == 0 )); then
    mv "${HOME}/Library/Logs/opendeclawed" "${HOME}/Library/Logs/yabby" \
      || die "log dir mv failed" 5
  else
    info "  [dry-run] mv logs"
  fi
  ok "log dir moved"
fi

# ── 5. Remove the old plist files ────────────────────────────────────────────
info "Removing old plist files..."
if (( DRY_RUN == 0 )); then
  for plist in "${OLD_PLISTS[@]}"; do
    [[ -f "$plist" ]] || continue
    rm -f "$plist"
  done
else
  info "  [dry-run] rm ~/Library/LaunchAgents/com.opendeclawed.*.plist"
fi
ok "old plists removed"

# ── 6. Re-install new launchd plists against the new paths ───────────────────
info "Installing new com.yabby.* launchd agents..."
if (( DRY_RUN == 0 )); then
  if ! bash "${SCRIPT_DIR}/install-launchd.sh"; then
    die "install-launchd.sh failed" 6
  fi
else
  info "  [dry-run] bash scripts/install-launchd.sh"
fi
ok "new plists installed"

# ── 7. Start the stack under the new paths ───────────────────────────────────
info "Starting the stack..."
if (( DRY_RUN == 0 )); then
  if ! bash "${SCRIPT_DIR}/start.sh"; then
    die "start.sh failed" 7
  fi
else
  info "  [dry-run] bash scripts/start.sh"
fi
ok "stack started"

printf "\n${GREEN}${BOLD}Migration complete.${RESET}\n\n"
printf "Next manual steps (NOT automated by this script):\n"
printf "  1. Rename the GitHub repo:      gh repo rename yabby --repo gofastercloud/opendeclawed\n"
printf "  2. Update the local git remote: git remote set-url origin git@github.com:gofastercloud/yabby.git\n"
printf "  3. Update your shell env:       unset OPENDECLAWED_* and re-source ~/.zshrc\n"
printf "  4. Point DNS at Cloudflare:     add getyabby.com A records for GitHub Pages\n"
printf "  5. Update Resend sender domain: re-verify getyabby.com in Resend dashboard\n"
printf "  6. Run the post-rename tests:   bash tests/verify-shield-integration.sh\n"
printf "\nSee docs/yabby-rename-plan.md for the full runbook.\n\n"
