#!/usr/bin/env bash
# scripts/reset.sh — Reset OpenDeclawed state for iterative testing.
#
# Does NOT factory-reset the Mac or uninstall Ollama/OrbStack/Homebrew.
# Scoped to undo what the wizard and start.sh do, so you can re-run the
# full install cycle without a full OS reinstall.
#
# Modes:
#   --soft (default) — clear wizard state only (re-run from step 0)
#   --hard           — clear wizard state + config + secrets.env + Docker stack
#   --docker-only    — just tear down the Docker stack and containers
#
# Usage:
#   bash scripts/reset.sh              # soft reset
#   bash scripts/reset.sh --hard       # full wipe (prompts for confirmation)
#   bash scripts/reset.sh --docker-only
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

ok()   { printf "${GREEN}[ OK ]${RESET}  %s\n" "$*"; }
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

MODE="${1:---soft}"

# ── Docker teardown ───────────────────────────────────────────────────────────
teardown_docker() {
  if docker info &>/dev/null 2>&1; then
    info "Stopping Docker stack..."
    cd "$OPENDECLAWED_DIR"
    docker compose down 2>/dev/null || true
    docker compose -f docker-compose.blog.yml down 2>/dev/null || true
    docker compose -f docker-compose.specialist.yml down 2>/dev/null || true
    ok "Docker stack stopped"
  else
    warn "Docker not running — skipping stack teardown"
  fi
}

if [[ "$MODE" == "--docker-only" ]]; then
  teardown_docker
  exit 0
fi

# ── Soft reset: wizard state only ────────────────────────────────────────────
STATE_FILE="${HOME}/.opendeclawed/wizard-state.json"
if [[ -f "$STATE_FILE" ]]; then
  rm "$STATE_FILE"
  ok "Wizard state cleared (${STATE_FILE})"
else
  info "No wizard state found — already clean"
fi

if [[ "$MODE" == "--soft" ]]; then
  printf "\n${GREEN}${BOLD}Soft reset complete.${RESET}\n"
  printf "Re-run: bash scripts/wizard.py (or via install.sh)\n\n"
  exit 0
fi

# ── Hard reset ────────────────────────────────────────────────────────────────
[[ "$MODE" == "--hard" ]] || die "Unknown mode: $MODE. Use --soft, --hard, or --docker-only"

printf "\n${RED}${BOLD}HARD RESET${RESET}\n"
printf "This will:\n"
printf "  • Remove ~/.opendeclawed/config and wiki state\n"
printf "  • Delete ~/.opendeclawed/secrets.env\n"
printf "  • Stop and remove all Docker containers + volumes\n"
printf "  • Unload all opendeclawed launchd agents\n"
printf "\n${YELLOW}Ollama models, Homebrew packages, and OrbStack are NOT touched.${RESET}\n"
printf "\nType 'yes' to continue: "
read -r CONFIRM
[[ "$CONFIRM" == "yes" ]] || { info "Aborted."; exit 0; }

teardown_docker

# Unload launchd agents
info "Unloading launchd agents..."
AGENTS_DIR="${HOME}/Library/LaunchAgents"
for label in \
  com.opendeclawed.start \
  com.opendeclawed.health \
  com.opendeclawed.backup \
  com.opendeclawed.tailscale \
  com.opendeclawed.update \
  com.opendeclawed.advisory-check \
  com.opendeclawed.news-digest \
  com.opendeclawed.blog-post \
  com.opendeclawed.wiki-compile \
  com.opendeclawed.heartbeat; do
  plist="${AGENTS_DIR}/${label}.plist"
  if [[ -f "$plist" ]]; then
    launchctl unload "$plist" 2>/dev/null || true
    rm "$plist"
    info "  Removed ${label}"
  fi
done
ok "launchd agents removed"

# Remove secrets file
SECRETS_FILE="${HOME}/.opendeclawed/secrets.env"
if [[ -f "$SECRETS_FILE" ]]; then
  info "Removing secrets file..."
  # Best-effort overwrite before unlink — doesn't defeat SSD wear-levelling but
  # beats leaving plaintext in the filesystem journal.
  dd if=/dev/urandom of="$SECRETS_FILE" bs=1k count=1 conv=notrunc 2>/dev/null || true
  rm -f "$SECRETS_FILE"
  ok "Secrets file removed"
fi

# Remove config and state
info "Removing ~/.opendeclawed/..."
rm -f "${HOME}/.opendeclawed/config"
rm -f "${HOME}/.opendeclawed/wizard-state.json"
rm -f "${HOME}/.opendeclawed/wiki-processed-articles.txt"
ok "Config and wizard state removed"

# Note: we do NOT remove ~/.opendeclawed/wiki/ — that's the knowledge base.
# Use --wipe-wiki to also remove that.
if [[ "${2:-}" == "--wipe-wiki" ]]; then
  warn "Wiping wiki knowledge base..."
  rm -rf "${HOME}/.opendeclawed/wiki/"
  ok "Wiki wiped"
fi

printf "\n${GREEN}${BOLD}Hard reset complete.${RESET}\n"
printf "The stack is clean. Re-run bootstrap.sh + install.sh to start fresh.\n\n"
