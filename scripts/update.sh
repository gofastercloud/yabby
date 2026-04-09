#!/usr/bin/env bash
# scripts/update.sh — Update OpenDeclawed in-place.
#
# 1. Pulls latest git (fast-forward only — never rebases or force-pushes)
# 2. Re-pins all Docker image digests in docker-compose.yml
# 3. Pulls updated images and does a rolling restart via docker compose up -d
# 4. Optionally updates the Ollama model if a newer version is available
# 5. Runs the health check
#
# Run manually:  bash scripts/update.sh
# Scheduled via launchd (weekly):  install-launchd.sh creates the plist
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

CONFIG_FILE="${HOME}/.opendeclawed/config"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
OPENDECLAWED_DIR="${OPENDECLAWED_DIR:-$(dirname "$SCRIPT_DIR")}"

printf "\n${BOLD}=== OpenDeclawed — Update ===${RESET}\n\n"

# ── 1. Git pull ────────────────────────────────────────────────────────────────
info "Pulling latest from git..."
cd "$OPENDECLAWED_DIR"

git fetch origin

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse @{u} 2>/dev/null || echo "")

if [[ -z "$REMOTE" ]]; then
  warn "No upstream tracking branch — skipping git pull"
elif [[ "$LOCAL" == "$REMOTE" ]]; then
  ok "Already up to date ($(git rev-parse --short HEAD))"
else
  git merge --ff-only origin/main \
    || die "git merge --ff-only failed — local commits present. Resolve manually."
  ok "Updated to $(git rev-parse --short HEAD)"
fi

# ── 2. Re-pin Docker image digests ───────────────────────────────────────────
info "Re-pinning Docker image digests..."

COMPOSE_FILE="${OPENDECLAWED_DIR}/docker-compose.yml"
CHANGED=0

docker info &>/dev/null || die "Docker not running — start OrbStack first"

# Extract image references (base image without existing digest).
# Bash 3.2 compatible: while-read loop (no `mapfile`). Include "library/" prefix
# for Docker Hub official images like `alpine` that have no namespace.
grep -E '^\s+image:' "$COMPOSE_FILE" \
  | awk '{print $2}' \
  | sed 's/@sha256:[0-9a-f]*//' \
  | while read -r IMAGE; do
  [[ -z "$IMAGE" ]] && continue
  info "Updating ${IMAGE}..."

  # Pull latest
  if ! docker pull "$IMAGE" 2>&1; then
    warn "Failed to pull ${IMAGE} — keeping existing digest"
    continue
  fi

  # Get new digest
  DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "$IMAGE" 2>/dev/null || echo "")
  if [[ -z "$DIGEST" || "$DIGEST" != *"@sha256:"* ]]; then
    warn "No digest for ${IMAGE} — skipping pin"
    continue
  fi

  NEW_DIGEST="${DIGEST##*@}"
  # BASE_IMAGE comes from the compose file (short form), not from the
  # RepoDigests which may include "docker.io/library/" prefixes that don't
  # match what's in docker-compose.yml.
  BASE_IMAGE="${IMAGE}"

  # Update in docker-compose.yml
  # Replace existing pinned or unpinned reference with newly pinned one
  if grep -qF "${BASE_IMAGE}" "$COMPOSE_FILE"; then
    sed -i '' -E \
      "s|image: ${BASE_IMAGE}(@sha256:[0-9a-f]*)?|image: ${BASE_IMAGE}@${NEW_DIGEST}|g" \
      "$COMPOSE_FILE" 2>/dev/null || \
    sed -i -E \
      "s|image: ${BASE_IMAGE}(@sha256:[0-9a-f]*)?|image: ${BASE_IMAGE}@${NEW_DIGEST}|g" \
      "$COMPOSE_FILE"
    ok "  Pinned: ${BASE_IMAGE##*/} → ${NEW_DIGEST:0:20}..."
    CHANGED=1
  fi
done

if [[ $CHANGED -eq 1 ]]; then
  git diff --stat "$COMPOSE_FILE" 2>/dev/null || true
  ok "docker-compose.yml updated with new digests"
else
  ok "All image digests unchanged"
fi

# ── 3. Rolling restart ────────────────────────────────────────────────────────
info "Applying update — rolling docker compose up -d..."
cd "$OPENDECLAWED_DIR"
docker compose up -d
ok "docker compose up -d complete"

# Brief wait for containers to settle
sleep 5

# ── 4. Ollama model update (optional) ────────────────────────────────────────
info "Checking Ollama model..."

OLLAMA_HOST="${OLLAMA_HOST:-127.0.0.1:11434}"
if ! curl -sf "http://${OLLAMA_HOST}/api/version" &>/dev/null; then
  warn "Ollama not running — skipping model update"
else
  # Re-create the opendeclawed model in case the Modelfile changed
  MODELFILE="${OPENDECLAWED_DIR}/configs/Modelfile"
  if [[ -f "$MODELFILE" ]]; then
    # Extract the base model from Modelfile
    BASE_MODEL=$(grep -m1 '^FROM ' "$MODELFILE" | awk '{print $2}')
    if [[ -n "$BASE_MODEL" ]]; then
      info "Pulling latest weights for ${BASE_MODEL}..."
      ollama pull "$BASE_MODEL" && ok "Model weights updated" || warn "ollama pull failed — skipping"
      info "Recreating opendeclawed composite model..."
      ollama create opendeclawed -f "$MODELFILE" && ok "opendeclawed model updated" || warn "ollama create failed"
    fi
  else
    warn "Modelfile not found at ${MODELFILE} — skipping model update"
  fi
fi

# ── 5. Health check ───────────────────────────────────────────────────────────
info "Running health check..."
if bash "${SCRIPT_DIR}/health-check.sh"; then
  ok "Health check passed"
else
  warn "Some health checks failed — check output above"
fi

printf "\n${GREEN}${BOLD}Update complete.${RESET}\n\n"
