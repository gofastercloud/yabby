#!/usr/bin/env bash
# Stop OpenDeclawed: shut down Docker sidecar stack and optionally Ollama.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$HOME/.openclaw}"

log() { echo "[opendeclawed] $(date '+%H:%M:%S') $*"; }

# 1. Stop Docker sidecar stack
log "Stopping Docker sidecar stack..."
cd "$PROJECT_DIR"
docker compose down 2>/dev/null || true

# 2. Optionally stop Ollama (only if we started it)
if [ -f "$OPENCLAW_CONFIG_DIR/ollama.pid" ]; then
    PID=$(cat "$OPENCLAW_CONFIG_DIR/ollama.pid")
    if kill -0 "$PID" 2>/dev/null && ps -p "$PID" -o comm= 2>/dev/null | grep -q ollama; then
        log "Stopping Ollama (PID $PID)..."
        kill "$PID" 2>/dev/null || true
    else
        log "PID $PID is not an Ollama process — skipping kill."
    fi
    rm -f "$OPENCLAW_CONFIG_DIR/ollama.pid"
else
    log "Ollama not managed by us — leaving it running."
fi

log "OpenDeclawed stopped."
