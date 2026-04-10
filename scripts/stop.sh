#!/usr/bin/env bash
# scripts/stop.sh — Graceful shutdown of the OpenDeclawed stack.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

printf "\n${BOLD}=== OpenDeclawed — Stopping Stack ===${RESET}\n\n"

# ── 1. Docker Compose down ────────────────────────────────────────────────────
info "Stopping Docker sidecar stack..."
if docker info &>/dev/null; then
  cd "$PROJECT_DIR"
  # Mirror start.sh: include the blog compose file if it was wired up.
  SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
  COMPOSE_ARGS=(-f docker-compose.yml)
  if [[ -f "$SECRETS_FILE" ]] && grep -q '^GHOST_URL=' "$SECRETS_FILE" \
     && [[ -f "${PROJECT_DIR}/docker-compose.blog.yml" ]]; then
    COMPOSE_ARGS+=(-f docker-compose.blog.yml)
  fi
  docker compose "${COMPOSE_ARGS[@]}" down
  ok "Docker stack stopped"
else
  warn "Docker not running — skipping docker compose down"
fi

# ── 2. mlx-vlm.server ─────────────────────────────────────────────────────────
info "Stopping mlx-vlm.server..."
MLX_PIDS="$(pgrep -f 'mlx_vlm.server' 2>/dev/null || true)"
if [[ -n "$MLX_PIDS" ]]; then
  # SIGTERM first — Python server handles it cleanly
  kill -TERM $MLX_PIDS 2>/dev/null || true
  for i in $(seq 1 10); do
    if ! pgrep -f 'mlx_vlm.server' &>/dev/null; then break; fi
    sleep 1
  done
  if pgrep -f 'mlx_vlm.server' &>/dev/null; then
    warn "mlx-vlm.server didn't exit cleanly — sending SIGKILL"
    pkill -KILL -f 'mlx_vlm.server' 2>/dev/null || true
  fi
  ok "mlx-vlm.server stopped"
else
  ok "mlx-vlm.server was not running"
fi

# ── 3. Remove Tailscale serve for Dozzle ──────────────────────────────────────
info "Removing Tailscale serve for Dozzle..."
if command -v tailscale &>/dev/null; then
  tailscale serve --bg --remove http://127.0.0.1:9999 2>/dev/null || \
    warn "tailscale serve --remove failed (may not have been active)"
  ok "Tailscale serve removed"
else
  warn "tailscale not on PATH — skipping"
fi

printf "\n${GREEN}${BOLD}OpenDeclawed stopped.${RESET}\n\n"
