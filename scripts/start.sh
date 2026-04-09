#!/usr/bin/env bash
# scripts/start.sh — Idempotent startup for the OpenDeclawed stack.
# Starts OrbStack, Ollama, and all Docker sidecar containers.
# Designed to run headlessly (launchd, SSH, or manual).
set -euo pipefail

# Bash 5+ required. macOS system bash 3.2 has a known parser bug with
# heredocs inside $(...) command substitution and is missing modern features
# this script and its callees rely on.
if (( BASH_VERSINFO[0] < 5 )); then
  printf "ERROR: this script requires bash 5 or newer. You're running: %s\n" "$BASH_VERSION" >&2
  printf "Install it with: brew install bash\n" >&2
  printf "And ensure /opt/homebrew/bin is ahead of /bin in PATH.\n" >&2
  exit 1
fi

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

# Resolve project dir from the script's own location — no hardcoded paths.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

# Allow override from a persistent config file (written by the setup wizard).
CONFIG_FILE="${HOME}/.opendeclawed/config"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi
# OPENDECLAWED_DIR may now be overridden by config; fall back to script-relative
OPENDECLAWED_DIR="${OPENDECLAWED_DIR:-$(dirname "$SCRIPT_DIR")}"

printf "\n${BOLD}=== OpenDeclawed — Starting Stack ===${RESET}\n\n"

# ── 1. OrbStack ───────────────────────────────────────────────────────────────
info "Checking OrbStack..."
if ! pgrep -q "OrbStack"; then
  warn "OrbStack not running — launching..."
  open -a OrbStack
  # Wait up to 30s for the Docker socket to appear
  for i in $(seq 1 30); do
    if docker info &>/dev/null; then break; fi
    sleep 1
  done
fi
docker info &>/dev/null || die "OrbStack failed to start — Docker socket not available"
ok "OrbStack running"

# ── 2. Load secrets from macOS Keychain ───────────────────────────────────────
# Secrets are stored as generic passwords in Keychain.
# To add a secret: security add-generic-password -a opendeclawed -s opendeclawed -l KEY -w VALUE
info "Loading secrets from Keychain..."

keychain_get() {
  # Returns the password for the given label, or empty string on miss.
  security find-generic-password -a "opendeclawed" -l "$1" -w 2>/dev/null || true
}

SLACK_WEBHOOK="$(keychain_get SLACK_WEBHOOK)"
TELEGRAM_BOT_TOKEN="$(keychain_get TELEGRAM_BOT_TOKEN)"
TELEGRAM_CHAT_ID="$(keychain_get TELEGRAM_CHAT_ID)"
SEARXNG_SECRET="$(keychain_get SEARXNG_SECRET)"
RESTIC_PASSWORD="$(keychain_get RESTIC_PASSWORD)"

export SLACK_WEBHOOK TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID
export SEARXNG_SECRET
export RESTIC_PASSWORD

# Config file paths: Keychain overrides → config file fallback → hard default
OPENCLAW_ENV_FILE="${OPENCLAW_ENV_FILE:-$(keychain_get OPENCLAW_ENV_FILE)}"
LIFE_FIREWALL_ENV="${LIFE_FIREWALL_ENV:-$(keychain_get LIFE_FIREWALL_ENV)}"
export OPENCLAW_ENV_FILE="${OPENCLAW_ENV_FILE:-${HOME}/.openclaw/.env}"
export LIFE_FIREWALL_ENV="${LIFE_FIREWALL_ENV:-${HOME}/.openclaw/life-firewall.env}"

ok "Secrets loaded from Keychain"

# ── 3. Ollama ─────────────────────────────────────────────────────────────────
info "Checking Ollama..."
OLLAMA_HOST="${OLLAMA_HOST:-127.0.0.1:11434}"
export OLLAMA_HOST

if ! curl -sf "http://${OLLAMA_HOST}/api/version" &>/dev/null; then
  info "Ollama not running — starting..."
  OLLAMA_HOST=127.0.0.1:11434 \
  OLLAMA_FLASH_ATTENTION=1 \
  OLLAMA_KV_CACHE_TYPE=q8_0 \
  OLLAMA_KEEP_ALIVE=-1 \
  OLLAMA_NUM_PARALLEL=1 \
  OLLAMA_MAX_LOADED_MODELS=1 \
    ollama serve &>/dev/null &
  disown
fi

# ── 4. Wait for Ollama health ─────────────────────────────────────────────────
info "Waiting for Ollama API..."
for i in $(seq 1 30); do
  if curl -sf "http://${OLLAMA_HOST}/api/version" &>/dev/null; then
    break
  fi
  if [[ $i -eq 30 ]]; then
    die "Ollama failed to respond after 30s"
  fi
  sleep 1
done
ok "Ollama API healthy"

# ── 5. Ensure opendeclawed model exists ───────────────────────────────────────
info "Checking opendeclawed model..."
if ! ollama show opendeclawed &>/dev/null; then
  info "Model not found — creating from Modelfile..."
  ollama create opendeclawed -f "${OPENDECLAWED_DIR}/configs/Modelfile"
  ok "Model created"
else
  ok "opendeclawed model present"
fi

# ── 6. Grype scan (non-blocking background) ───────────────────────────────────
if command -v grype &>/dev/null; then
  info "Running Grype vulnerability scan in background..."
  LOG_DIR="${HOME}/Library/Logs/opendeclawed"
  mkdir -p "$LOG_DIR"
  (
    cd "$OPENDECLAWED_DIR"
    grep -E '^\s+image:' docker-compose.yml \
      | awk '{print $2}' \
      | while read -r img; do
          grype "$img" --fail-on critical \
            >> "${LOG_DIR}/grype.log" 2>&1 || \
            warn "Grype found critical CVEs in ${img} — check ${LOG_DIR}/grype.log"
        done
  ) &
  disown
else
  warn "grype not installed — skipping image scan (brew install grype)"
fi

# ── 7. Docker Compose up ──────────────────────────────────────────────────────
# openclaw-gateway has a nested-mount situation: ~/.opendeclawed is mounted
# read-only at /home/node/.opendeclawed, and the openclaw-data named volume is
# mounted on top at /home/node/.opendeclawed/state. Docker cannot create the
# state/ directory inside the read-only parent at runtime, so it must already
# exist on the host before `docker compose up`. Pre-create it here.
mkdir -p "${HOME}/.opendeclawed/state"

info "Starting Docker sidecar stack..."
cd "$OPENDECLAWED_DIR"
docker compose up -d
ok "docker compose up -d complete"

# ── 8. Wait for all containers healthy ───────────────────────────────────────
info "Waiting for containers to become healthy..."
DEADLINE=$(( $(date +%s) + 120 ))
while true; do
  UNHEALTHY=$(docker compose ps --format json 2>/dev/null \
    | python3 -c "
import sys, json
data = sys.stdin.read().strip()
lines = [l for l in data.splitlines() if l.strip()]
bad = 0
for line in lines:
    try:
        c = json.loads(line)
    except Exception:
        continue
    state  = c.get('State', '')
    health = c.get('Health', '')
    if health == '':
        # No healthcheck — just require running state
        if state != 'running':
            bad += 1
    elif health not in ('healthy',):
        bad += 1
print(bad)
" 2>/dev/null || echo "99")

  if [[ "$UNHEALTHY" -eq 0 ]]; then
    ok "All containers healthy"
    break
  fi

  if [[ $(date +%s) -ge $DEADLINE ]]; then
    warn "Timed out waiting for containers — check: docker compose ps"
    docker compose ps
    break
  fi
  sleep 3
done

# ── 9. Tailscale serve for Dozzle ─────────────────────────────────────────────
# Conditional on TAILSCALE_EXIT_NODE=true (set in ~/.opendeclawed/config or Keychain).
TAILSCALE_EXIT_NODE="${TAILSCALE_EXIT_NODE:-false}"
if [[ "${TAILSCALE_EXIT_NODE}" == "true" ]] && command -v tailscale &>/dev/null; then
  info "Configuring Tailscale serve for Dozzle..."
  # --bg is idempotent — safe to re-run
  tailscale serve --bg http://127.0.0.1:9999 2>/dev/null || \
    warn "tailscale serve failed — Dozzle may not be reachable on Tailscale"
  ok "Tailscale serve configured for Dozzle"
elif ! command -v tailscale &>/dev/null; then
  warn "tailscale not on PATH — skipping Dozzle expose"
else
  info "Tailscale exit node not enabled (TAILSCALE_EXIT_NODE != true) — skipping serve"
fi

# ── 10. Status summary ────────────────────────────────────────────────────────
TAILSCALE_IP="$(tailscale ip -4 2>/dev/null || echo 'unavailable')"

printf "\n${BOLD}=== Stack Status ===${RESET}\n"
docker compose ps --format "table {{.Name}}\t{{.State}}\t{{.Health}}\t{{.Ports}}" 2>/dev/null || \
  docker compose ps

printf "\n${BOLD}Service URLs:${RESET}\n"
printf "  Ollama API      http://127.0.0.1:11434\n"
printf "  OpenClaw        http://127.0.0.1:18789\n"
printf "  Dozzle (local)  http://127.0.0.1:9999\n"
if [[ "${TAILSCALE_EXIT_NODE}" == "true" ]]; then
  printf "  Dozzle (TS)     https://%s:9999  (via tailscale serve)\n" "$TAILSCALE_IP"
fi
printf "  SearXNG         http://127.0.0.1:8888\n"
printf "  Stalwart IMAP   127.0.0.1:143\n"
printf "  Stalwart CalDAV http://127.0.0.1:8080\n"
printf "\n${GREEN}${BOLD}OpenDeclawed started successfully.${RESET}\n\n"
