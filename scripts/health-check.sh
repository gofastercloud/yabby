#!/usr/bin/env bash
# Health check for OpenDeclawed: verify all services are running and connected.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
OLLAMA_URL="http://localhost:11434"
OLLAMA_MODEL="opendeclawed"
PASS=0
FAIL=0

check() {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "  [PASS] $name"
        PASS=$((PASS + 1))
    else
        echo "  [FAIL] $name"
        FAIL=$((FAIL + 1))
    fi
}

echo "[health] OpenDeclawed Health Check"
echo ""

echo "Ollama:"
check "Server responding" curl -sf "$OLLAMA_URL/"
check "Model loaded" bash -c "ollama ps 2>/dev/null | grep -q '$OLLAMA_MODEL'"
check "API generates" curl -sf "$OLLAMA_URL/v1/chat/completions" -H "Content-Type: application/json" -d "{\"model\":\"$OLLAMA_MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":5}"

echo ""
echo "Docker stack:"
cd "$PROJECT_DIR"
check "Compose running" bash -c "docker compose ps --format json 2>/dev/null | grep -q running"
check "Gateway healthy" bash -c "docker compose ps --format json 2>/dev/null | grep openclaw-gateway | grep -q healthy"
check "Blocky healthy" bash -c "docker compose ps --format json 2>/dev/null | grep blocky | grep -q healthy"
check "SearXNG healthy" bash -c "docker compose ps --format json 2>/dev/null | grep searxng | grep -q healthy"
check "Egress firewall running" bash -c "docker compose ps --format json 2>/dev/null | grep egress-firewall | grep -q running"

echo ""
echo "Connectivity (from gateway container):"
check "Gateway -> Ollama" docker compose exec -T openclaw-gateway node -e "fetch('http://host.docker.internal:11434/').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
check "Gateway -> SearXNG" docker compose exec -T openclaw-gateway node -e "fetch('http://searxng:8080/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

echo ""
echo "Firewall:"
check "Egress rules active" bash -c "iptables -L DOCKER-USER -n 2>/dev/null | grep -q DROP"

echo ""
echo "Security audit:"
check "ClawSec installed" bash -c "docker compose exec -T openclaw-gateway node -e \"require('fs').existsSync('/home/node/.openclaw/skills/clawsec-suite')\" 2>/dev/null | grep -q true"
check "Deep security audit" docker compose exec -T openclaw-gateway node dist/index.js security audit --deep

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && echo "All checks passed." || echo "Some checks failed — review above."
exit "$FAIL"
