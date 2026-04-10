#!/usr/bin/env bash
# scripts/update-specialist.sh — Update the specialist node in-place.
#
# 1. Pulls latest git (fast-forward only)
# 2. Pulls updated Docker images
# 3. Rolling restart via docker compose up -d
# 4. Updates the base model weights and recreates the specialist composite model
# 5. Runs health-check-specialist.sh
#
# Run manually:  bash scripts/update-specialist.sh
# Scheduled via systemd timer (weekly):  opendeclawed-specialist-update.timer
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# Allow override from a persistent config file (written by the setup wizard).
CONFIG_FILE="${HOME}/.opendeclawed/config"

# Read a single key=value pair from the config file. Never source the file.
# Sourcing would allow arbitrary code execution if the agent were manipulated
# into writing shell code into ~/.opendeclawed/config (Threat 2 in threat model).
config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return; }
  grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'"
}

_ollama_host_override="$(config_get OLLAMA_HOST)"
OLLAMA_HOST="${OLLAMA_HOST:-${_ollama_host_override:-127.0.0.1:11434}}"
COMPOSE_FILE="${REPO_DIR}/docker-compose.specialist.yml"

# Logs go to ~/Library/Logs/opendeclawed on macOS; fall back to ~/logs on Linux
if [[ "$(uname -s)" == "Darwin" ]]; then
  LOG_DIR="${HOME}/Library/Logs/opendeclawed"
else
  LOG_DIR="${HOME}/logs/opendeclawed"
fi
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/update-specialist-$(date '+%Y%m%d-%H%M%S').log"

# Tee all output to log file
exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== OpenDeclawed Specialist — Update ($(date '+%Y-%m-%d %H:%M:%S %Z')) ===${RESET}\n\n"

# ── 1. Git pull ────────────────────────────────────────────────────────────────
info "Pulling latest from git..."
cd "$REPO_DIR"

git -C "$REPO_DIR" fetch origin

LOCAL=$(git -C "$REPO_DIR" rev-parse HEAD)
REMOTE=$(git -C "$REPO_DIR" rev-parse @{u} 2>/dev/null || echo "")

if [[ -z "$REMOTE" ]]; then
  warn "No upstream tracking branch — skipping git pull"
elif [[ "$LOCAL" == "$REMOTE" ]]; then
  ok "Already up to date ($(git -C "$REPO_DIR" rev-parse --short HEAD))"
else
  git -C "$REPO_DIR" merge --ff-only origin/main \
    || die "git merge --ff-only failed — local commits present. Resolve manually."
  ok "Updated to $(git -C "$REPO_DIR" rev-parse --short HEAD)"
fi

# ── 2. Pull updated images ────────────────────────────────────────────────────
info "Pulling updated Docker images..."
[[ -f "$COMPOSE_FILE" ]] || die "docker-compose.specialist.yml not found at ${REPO_DIR}"

docker compose -f "$COMPOSE_FILE" pull \
  && ok "Images updated" \
  || warn "Some images failed to pull — continuing with existing images"

# ── 3. Rolling restart ────────────────────────────────────────────────────────
info "Applying update — rolling docker compose up -d..."
docker compose -f "$COMPOSE_FILE" up -d
ok "docker compose up -d complete"

sleep 5

# ── 4. Ollama model update ────────────────────────────────────────────────────
info "Checking Ollama model..."

if ! curl -sf --max-time 5 "http://${OLLAMA_HOST}/api/version" &>/dev/null; then
  warn "Ollama not responding — skipping model update"
else
  # Detect the specialist base model:
  # 1. Try Modelfile.specialist in the ollama container's /modelfiles dir (if accessible)
  # 2. Fall back to checking which llama3.2 variant is present via /api/tags
  MODELFILE_SPECIALIST="${REPO_DIR}/configs/Modelfile.specialist"
  BASE_MODEL=""

  if [[ -f "$MODELFILE_SPECIALIST" ]]; then
    BASE_MODEL=$(grep -m1 '^FROM ' "$MODELFILE_SPECIALIST" | awk '{print $2}')
    info "Detected base model from Modelfile.specialist: ${BASE_MODEL}"
  fi

  if [[ -z "$BASE_MODEL" ]]; then
    # Check which llama3.2 variant is present in the local Ollama
    BASE_MODEL=$(curl -sf --max-time 5 "http://${OLLAMA_HOST}/api/tags" 2>/dev/null \
      | python3 -c "
import sys, json
d = json.load(sys.stdin)
names = [m['name'] for m in d.get('models', [])]
for candidate in ('llama3.2:3b', 'llama3.2:1b'):
    if any(candidate in n for n in names):
        print(candidate)
        break
" 2>/dev/null || true)
    if [[ -n "$BASE_MODEL" ]]; then
      info "Detected base model from running Ollama: ${BASE_MODEL}"
    fi
  fi

  if [[ -z "$BASE_MODEL" ]]; then
    warn "Could not detect specialist base model — skipping model update"
  else
    info "Pulling latest weights for ${BASE_MODEL}..."
    # Run ollama pull inside the ollama container
    if docker compose -f "$COMPOSE_FILE" exec -T ollama \
        ollama pull "$BASE_MODEL" 2>&1; then
      ok "Base model ${BASE_MODEL} weights updated"
    else
      warn "ollama pull ${BASE_MODEL} failed — continuing with existing weights"
    fi

    info "Recreating specialist composite model..."
    if docker compose -f "$COMPOSE_FILE" exec -T ollama \
        ollama create specialist -f /modelfiles/Modelfile.specialist 2>&1; then
      ok "specialist model recreated"
    else
      warn "ollama create specialist failed — check Modelfile.specialist in the container"
    fi
  fi
fi

# ── 5. Health check ───────────────────────────────────────────────────────────
info "Running health check..."
if bash "${SCRIPT_DIR}/health-check-specialist.sh"; then
  ok "Health check passed"
else
  warn "Some health checks failed — check output above"
fi

printf "\n${GREEN}${BOLD}Specialist update complete.${RESET}\n"
printf "Log: ${LOG_FILE}\n\n"
