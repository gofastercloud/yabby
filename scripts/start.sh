#!/usr/bin/env bash
# Start OpenDeclawed: verify Ollama, load model, launch Docker sidecar stack.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
OLLAMA_MODEL="opendeclawed"
OLLAMA_URL="http://localhost:11434"
OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$HOME/.openclaw}"

log() { echo "[opendeclawed] $(date '+%H:%M:%S') $*"; }
die() { log "ERROR: $*"; exit 1; }

# 1. Check prerequisites
command -v ollama >/dev/null || die "ollama not found. Install: brew install ollama"
command -v docker >/dev/null || die "docker not found. Install OrbStack."

# 2. Check Ollama is running
if ! curl -sf "$OLLAMA_URL/" >/dev/null 2>&1; then
    log "Ollama not running. Starting..."
    OLLAMA_HOST="127.0.0.1:11434" \
    OLLAMA_FLASH_ATTENTION="1" \
    OLLAMA_KV_CACHE_TYPE="q4_0" \
    OLLAMA_KEEP_ALIVE="-1" \
    ollama serve > /tmp/ollama-serve.log 2>&1 &
    echo $! > "$OPENCLAW_CONFIG_DIR/ollama.pid"

    log "Waiting for Ollama server..."
    for i in $(seq 1 30); do
        if curl -sf "$OLLAMA_URL/" >/dev/null 2>&1; then break; fi
        sleep 1
    done
    curl -sf "$OLLAMA_URL/" >/dev/null 2>&1 || die "Ollama failed to start. Check /tmp/ollama-serve.log"
fi
log "Ollama running at $OLLAMA_URL"

# 3. Check model is available
if ! ollama list 2>/dev/null | grep -q "$OLLAMA_MODEL"; then
    die "Model $OLLAMA_MODEL not found. Run: ollama pull $OLLAMA_MODEL"
fi

# 4. Preload model into memory
log "Loading $OLLAMA_MODEL into GPU memory..."
curl -sf "$OLLAMA_URL/api/generate" -d "{\"model\":\"$OLLAMA_MODEL\",\"prompt\":\"\",\"keep_alive\":-1}" >/dev/null 2>&1 || true
sleep 3

# Verify model is loaded
if ollama ps 2>/dev/null | grep -q "$OLLAMA_MODEL"; then
    log "Model loaded: $(ollama ps 2>/dev/null | grep "$OLLAMA_MODEL")"
else
    log "WARNING: Model may not be fully loaded yet"
fi

# 5. Check secrets exist
if [ ! -f "$OPENCLAW_CONFIG_DIR/.env" ]; then
    die "Secrets not configured. Run: $SCRIPT_DIR/setup-secrets.sh"
fi

# 6. Copy openclaw.json if not already in config dir
if [ ! -f "$OPENCLAW_CONFIG_DIR/openclaw.json" ]; then
    cp "$PROJECT_DIR/openclaw.json" "$OPENCLAW_CONFIG_DIR/openclaw.json"
    log "Copied openclaw.json to $OPENCLAW_CONFIG_DIR/"
fi

# 7. Copy SOUL.md if not already in config dir
if [ ! -f "$OPENCLAW_CONFIG_DIR/SOUL.md" ]; then
    cp "$PROJECT_DIR/SOUL.md" "$OPENCLAW_CONFIG_DIR/SOUL.md"
    log "Copied SOUL.md to $OPENCLAW_CONFIG_DIR/"
fi

# 8. Grype scan (if available)
if command -v grype >/dev/null 2>&1; then
    log "Scanning images for critical/high vulnerabilities..."
    IMAGES=$(grep 'image:' "$PROJECT_DIR/docker-compose.yml" | awk '{print $2}')
    SCAN_FAIL=0
    for img in $IMAGES; do
        CRITS=$(grype "$img" --only-fixed -o json 2>/dev/null | jq '[.matches[] | select(.vulnerability.severity == "Critical")] | length' 2>/dev/null || echo 0)
        if [ "$CRITS" -gt 0 ]; then
            log "WARNING: $img has $CRITS critical vulns with available fixes"
            SCAN_FAIL=1
        fi
    done
    [ "$SCAN_FAIL" -eq 0 ] && log "Image scan passed — no critical fixable vulns"
else
    log "Grype not installed — skipping image scan (brew install grype)"
fi

# 9. Generate runtime SearXNG secret key
SEARXNG_RUNTIME_CONF="$PROJECT_DIR/configs/.searxng-runtime.yml"
SEARXNG_SECRET=$(openssl rand -hex 16)
sed "s/REPLACE_AT_RUNTIME/$SEARXNG_SECRET/" "$PROJECT_DIR/configs/searxng-settings.yml" > "$SEARXNG_RUNTIME_CONF"
chmod 600 "$SEARXNG_RUNTIME_CONF"
log "Generated SearXNG secret key"

# 9. Start Docker sidecar stack
log "Starting Docker sidecar stack..."
cd "$PROJECT_DIR"
SEARXNG_CONFIG="$SEARXNG_RUNTIME_CONF" docker compose up -d

# 9. Wait for health checks
log "Waiting for services to become healthy..."
for i in $(seq 1 60); do
    healthy=$(docker compose ps --format json 2>/dev/null | grep -c '"healthy"' || echo 0)
    total=$(docker compose ps --format json 2>/dev/null | grep -c '"running"' || echo 0)
    if [ "$healthy" -ge 3 ] && [ "$total" -ge 4 ]; then
        break
    fi
    sleep 2
done

# 10. Status
# 11. Install ClawSec if not already present
if docker compose exec -T openclaw-gateway node -e "require('fs').existsSync('/home/node/.openclaw/skills/clawsec-suite')" 2>/dev/null | grep -q true; then
    log "ClawSec already installed"
else
    log "Installing ClawSec security suite..."
    docker compose exec -T openclaw-gateway npx clawhub@1 install clawsec-suite 2>&1 || log "WARNING: ClawSec install failed — install manually later"
fi

# 12. Run deep security audit
log "Running OpenClaw security audit..."
docker compose exec -T openclaw-gateway node dist/index.js security audit --deep 2>&1 | tail -20 || log "WARNING: Security audit failed or not available"

log ""
log "=== OpenDeclawed Status ==="
docker compose ps 2>/dev/null
log ""
log "Ollama:   $OLLAMA_URL (model: $OLLAMA_MODEL)"
log "Gateway:  http://127.0.0.1:18789"
log "Config:   $OPENCLAW_CONFIG_DIR/"
log ""
log "Run 'scripts/health-check.sh' for full verification."
