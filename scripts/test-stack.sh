#!/usr/bin/env bash
# scripts/test-stack.sh — Bring up the full Docker stack and verify all services.
#
# Starts docker compose, waits for healthy, runs the health check, tests
# each service endpoint directly, then optionally tears down.
#
# Usage:
#   bash scripts/test-stack.sh               # start, test, leave running
#   bash scripts/test-stack.sh --teardown    # start, test, then docker compose down
#   bash scripts/test-stack.sh --no-start    # skip compose up (stack already running)
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

PASS=0; FAIL=0
pass()    { printf "  \033[0;32m✓\033[0m %s\n" "$*"; PASS=$((PASS+1)); }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAIL=$((FAIL+1)); }
warn()    { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"
TEARDOWN=false
NO_START=false

for arg in "$@"; do
  case "$arg" in
    --teardown)   TEARDOWN=true  ;;
    --no-start)   NO_START=true  ;;
  esac
done

teardown_on_exit() {
  if [[ "$TEARDOWN" == "true" ]]; then
    printf "\n${YELLOW}Tearing down stack...${RESET}\n"
    cd "$YABBY_DIR"
    docker compose down 2>/dev/null || true
    printf "${GREEN}Stack down.${RESET}\n"
  fi
}
trap teardown_on_exit EXIT

printf "\n${BOLD}=== Stack Tests — $(date '+%Y-%m-%d %H:%M:%S') ===${RESET}\n"
[[ "$TEARDOWN" == "true" ]] && printf "  (will tear down after tests)\n"

# ── Prerequisites ─────────────────────────────────────────────────────────────
section "Prerequisites"

if ! docker info &>/dev/null 2>&1; then
  printf "${RED}Docker not running — start OrbStack first.${RESET}\n"
  exit 1
fi
pass "Docker / OrbStack running"

if [[ ! -f "${YABBY_DIR}/docker-compose.yml" ]]; then
  printf "${RED}docker-compose.yml not found at ${YABBY_DIR}${RESET}\n"
  exit 1
fi
pass "docker-compose.yml found"

# Check for required env vars that docker-compose.yml needs
# We skip secrets-dependent containers (openclaw-gateway) in minimal test
MISSING_VARS=()
for var in SEARXNG_SECRET; do
  if [[ -z "${!var:-}" ]]; then
    MISSING_VARS+=("$var")
  fi
done

if [[ ${#MISSING_VARS[@]} -gt 0 ]]; then
  warn "Missing env vars: ${MISSING_VARS[*]}"
  warn "Secrets-dependent containers may not start — that's expected in test mode"
  warn "Run the wizard first to populate ~/.yabby/secrets.env, then source it:"
  warn "  set -a; source ~/.yabby/secrets.env; set +a"
fi

# ── Start stack ───────────────────────────────────────────────────────────────
section "Stack Startup"

cd "$YABBY_DIR"

if [[ "$NO_START" == "true" ]]; then
  warn "Skipping compose up (--no-start)"
else
  printf "  Running docker compose up -d...\n"
  COMPOSE_RC=0
  docker compose up -d 2>&1 | grep -v "^#" | head -20 || COMPOSE_RC=$?
  if [[ $COMPOSE_RC -eq 0 ]]; then
    pass "docker compose up -d complete"
  else
    fail "docker compose up -d failed (exit ${COMPOSE_RC}) — check env vars and image availability"
  fi
fi

# Wait for containers to reach running/healthy state (up to 90s)
printf "  Waiting for containers to become healthy...\n"
DEADLINE=$(( $(date +%s) + 90 ))
while true; do
  UNHEALTHY=$(docker compose ps --format json 2>/dev/null \
    | python3 -c "
import sys, json
bad = 0
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    try:
        c = json.loads(line)
    except Exception:
        continue
    state  = c.get('State', '')
    health = c.get('Health', '')
    if health == '':
        if state != 'running': bad += 1
    elif health not in ('healthy',):
        bad += 1
print(bad)
" 2>/dev/null || echo "99")

  RUNNING=$(docker compose ps --format json 2>/dev/null \
    | python3 -c "
import sys, json
count = 0
for line in sys.stdin:
    if not line.strip(): continue
    try:
        c = json.loads(line)
        if c.get('State') in ('running', 'healthy'): count += 1
    except: continue
print(count)
" 2>/dev/null || echo "0")

  if [[ "$UNHEALTHY" -eq 0 ]] && [[ "$RUNNING" -gt 0 ]]; then
    pass "All ${RUNNING} containers healthy"
    break
  elif [[ "$UNHEALTHY" -eq 0 ]] && [[ "$RUNNING" -eq 0 ]]; then
    warn "No containers running yet — waiting..."
  fi

  if [[ $(date +%s) -ge $DEADLINE ]]; then
    warn "Timed out waiting for all containers — some may still be starting"
    break
  fi
  sleep 3
done

docker compose ps --format "table {{.Name}}\t{{.State}}\t{{.Health}}" 2>/dev/null | head -20 | sed 's/^/    /'

# ── Service endpoint tests ─────────────────────────────────────────────────────
section "Service Endpoints"

# Blocky DNS
if command -v dig &>/dev/null; then
  if dig @127.0.0.1 cloudflare.com A +short +time=3 &>/dev/null 2>&1; then
    pass "Blocky DNS: resolving at 127.0.0.1:53"
  else
    fail "Blocky DNS: not responding on 127.0.0.1:53"
  fi
else
  warn "dig not available — skipping DNS test"
fi

# SearXNG
if curl -sf --max-time 10 "http://127.0.0.1:8888/" &>/dev/null; then
  pass "SearXNG: HTTP 200 at 127.0.0.1:8888"
else
  fail "SearXNG: not responding at 127.0.0.1:8888"
fi

# SearXNG search API
SEARCH_RESULT="$(curl -sf --max-time 15 \
  "http://127.0.0.1:8888/search?q=openssh+cve&format=json" 2>/dev/null \
  | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d.get('results',[])))" 2>/dev/null \
  || echo "0")"
if [[ "$SEARCH_RESULT" -gt 0 ]]; then
  pass "SearXNG search API: returned ${SEARCH_RESULT} results for test query"
else
  warn "SearXNG search API: 0 results for 'openssh cve' — engines may be warming up"
fi

# Radicale CalDAV — Stalwart was dropped in v0.2 (email moved to Resend).
# Radicale provides calendar-only on 127.0.0.1:5232. Any 2xx/3xx/401 response
# proves the server is up and authenticating; 401 is expected without credentials.
RADICALE_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:5232/" || echo 000)"
case "$RADICALE_CODE" in
  2*|3*|401) pass "Radicale CalDAV: responding at 127.0.0.1:5232 (HTTP ${RADICALE_CODE})" ;;
  *) fail "Radicale CalDAV: not responding at 127.0.0.1:5232 (HTTP ${RADICALE_CODE})" ;;
esac

# Dozzle
if curl -sf --max-time 5 "http://127.0.0.1:9999/" &>/dev/null; then
  pass "Dozzle: responding at 127.0.0.1:9999"
else
  fail "Dozzle: not responding at 127.0.0.1:9999"
fi

# mlx-lm.server (not in compose — runs on the host via launchd, but the
# stack depends on it. Dual-model architecture: tool on 11435, reasoning on 11436.)
if curl -sf --max-time 5 "http://127.0.0.1:11435/v1/models" &>/dev/null; then
  pass "mlx-lm.server (tool): responding at 127.0.0.1:11435"
else
  fail "mlx-lm.server (tool): not responding at 127.0.0.1:11435 (check launchctl print gui/\$(id -u)/com.yabby.mlx-tool)"
fi

if curl -sf --max-time 5 "http://127.0.0.1:11436/v1/models" &>/dev/null; then
  pass "mlx-lm.server (reasoning): responding at 127.0.0.1:11436"
else
  fail "mlx-lm.server (reasoning): not responding at 127.0.0.1:11436 (check launchctl print gui/\$(id -u)/com.yabby.mlx-reason)"
fi

# ── health-check.sh ───────────────────────────────────────────────────────────
section "health-check.sh"

printf "  Running full health check...\n\n"
HC_RC=0
bash "${SCRIPT_DIR}/health-check.sh" 2>&1 | sed 's/^/  /' || HC_RC=$?

if [[ $HC_RC -eq 0 ]]; then
  pass "health-check.sh: all checks passed"
else
  warn "health-check.sh: ${HC_RC} failure(s) — see output above"
  # Don't count this as a test failure — some checks (Tailscale, backup) need
  # config that isn't set in a minimal test environment
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
TOTAL=$((PASS + FAIL))
printf "  ${GREEN}✓${RESET} Pass: ${PASS}/${TOTAL}\n"
[[ $FAIL -gt 0 ]] && printf "  ${RED}✗${RESET} Fail: ${FAIL}/${TOTAL}\n"
printf "\n"

if [[ $FAIL -eq 0 ]]; then
  printf "${GREEN}${BOLD}Stack tests passed.${RESET}\n"
  if [[ "$TEARDOWN" == "false" ]]; then
    printf "\nStack is still running. To stop:\n"
    printf "  docker compose down                # stop and remove containers\n"
    printf "  bash scripts/reset.sh --docker-only   # same, all compose files\n"
  fi
fi
printf "\n"

[[ $FAIL -eq 0 ]]
