#!/usr/bin/env bash
# scripts/health-check-specialist.sh — Health verification for specialist nodes.
# Runs on the Pi itself (via systemd timer every 5 minutes).
# No Slack/Telegram alerts — specialist is minimal; alerts go via the primary.
# Exit 0 = all checks passed. Exit 1 = one or more checks failed.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

FAILURES=()

pass()    { printf "  ${GREEN}✓${RESET} %s\n" "$*"; }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAILURES+=("$*"); }
warn()    { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# Load per-install config if present (may set PRIMARY_TAILSCALE_FQDN, etc.)
# NEVER source the file — the agent can write to ~/.opendeclawed/config via
# the bind-mount and sourcing would give it arbitrary code execution (Threat
# 2 in the threat model). Parse values with a grep helper instead.
CONFIG_FILE="${HOME}/.opendeclawed/config"

config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return; }
  grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'"
}

PRIMARY_TAILSCALE_FQDN="${PRIMARY_TAILSCALE_FQDN:-$(config_get PRIMARY_TAILSCALE_FQDN)}"
OLLAMA_HOST="${OLLAMA_HOST:-$(config_get OLLAMA_HOST)}"
OLLAMA_HOST="${OLLAMA_HOST:-127.0.0.1:11434}"

printf "\n${BOLD}=== OpenDeclawed Specialist Health Check — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"
printf "  Node: $(hostname)\n"

# ── 1. Local Ollama sidecar ───────────────────────────────────────────────────
section "Local Ollama"
if curl -sf --max-time 5 "http://${OLLAMA_HOST}/api/version" &>/dev/null; then
  pass "Ollama API responding at ${OLLAMA_HOST}"
else
  fail "Ollama API not responding at ${OLLAMA_HOST}"
fi

if curl -sf --max-time 5 "http://${OLLAMA_HOST}/api/tags" 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
names = [m['name'] for m in d.get('models', [])]
exit(0 if any('specialist' in n for n in names) else 1)
" 2>/dev/null; then
  pass "specialist model present"
else
  fail "specialist model not found (run: ollama create specialist -f /modelfiles/Modelfile.specialist)"
fi

# ── 2. Specialist container ───────────────────────────────────────────────────
section "Containers"
COMPOSE_FILE="${REPO_DIR}/docker-compose.specialist.yml"
if [[ ! -f "$COMPOSE_FILE" ]]; then
  fail "docker-compose.specialist.yml not found at ${REPO_DIR}"
else
  COMPOSE_JSON="$(docker compose -f "$COMPOSE_FILE" ps --format json 2>/dev/null || true)"
  if [[ -z "$COMPOSE_JSON" ]]; then
    fail "No containers found — specialist stack may not be running"
  else
    # Pass JSON via env var — the heredoc IS stdin (the python program),
    # so piping would be clobbered. See shellcheck SC2259.
    CONTAINER_RESULT="$(COMPOSE_JSON="$COMPOSE_JSON" python3 <<'PYEOF'
import os, sys, json

any_bad = False
for line in os.environ.get('COMPOSE_JSON', '').splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        c = json.loads(line)
    except Exception:
        continue
    name   = c.get('Name', c.get('Service', '?'))
    state  = c.get('State', '?')
    health = c.get('Health', '')
    if health == '':
        if state == 'running':
            print(f"  \033[0;32m✓\033[0m {name}: {state}")
        else:
            print(f"  \033[0;31m✗\033[0m {name}: {state}")
            any_bad = True
    elif health == 'healthy':
        print(f"  \033[0;32m✓\033[0m {name}: {state} ({health})")
    else:
        print(f"  \033[0;31m✗\033[0m {name}: {state} ({health})")
        any_bad = True

sys.exit(1 if any_bad else 0)
PYEOF
    )" && true
    CONTAINER_RC=$?
    printf "%s\n" "$CONTAINER_RESULT"
    if [[ $CONTAINER_RC -ne 0 ]]; then
      FAILURES+=("One or more containers unhealthy — run: docker compose -f docker-compose.specialist.yml ps")
    fi
  fi
fi

# ── 3. Tailscale ─────────────────────────────────────────────────────────────
section "Tailscale"
if command -v tailscale &>/dev/null; then
  TS_BACKEND="$(tailscale status --json 2>/dev/null \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState','unknown'))" \
    2>/dev/null || echo "unknown")"

  if [[ "$TS_BACKEND" == "Running" ]]; then
    pass "Tailscale connected (state: Running)"
  else
    fail "Tailscale state: ${TS_BACKEND}"
  fi
else
  fail "tailscale not on PATH"
fi

# ── 4. Connectivity to primary ────────────────────────────────────────────────
section "Primary Connectivity"
if [[ -z "$PRIMARY_TAILSCALE_FQDN" ]]; then
  warn "PRIMARY_TAILSCALE_FQDN not set in ${CONFIG_FILE} — skipping primary reachability check"
else
  if curl -sf --max-time 5 "https://${PRIMARY_TAILSCALE_FQDN}:18789/healthz" &>/dev/null; then
    pass "Primary reachable at ${PRIMARY_TAILSCALE_FQDN}:18789"
  else
    fail "Primary not reachable at ${PRIMARY_TAILSCALE_FQDN}:18789 — escalation unavailable"
  fi
fi

# ── 5. Disk ───────────────────────────────────────────────────────────────────
section "Disk"
DISK_PCT="$(df / | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
if [[ -n "$DISK_PCT" ]] && [[ "$DISK_PCT" -ge 80 ]]; then
  fail "Root filesystem disk usage at ${DISK_PCT}% — above 80% threshold"
elif [[ -n "$DISK_PCT" ]] && [[ "$DISK_PCT" -ge 70 ]]; then
  warn "Root filesystem disk usage at ${DISK_PCT}% — approaching 80% threshold"
else
  pass "Root filesystem disk usage: ${DISK_PCT:-?}%"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
NUM_FAIL="${#FAILURES[@]}"

if [[ $NUM_FAIL -eq 0 ]]; then
  printf "${GREEN}${BOLD}All checks passed.${RESET}\n\n"
  exit 0
else
  printf "${RED}${BOLD}${NUM_FAIL} check(s) failed:${RESET}\n"
  for f in "${FAILURES[@]}"; do
    printf "  ${RED}✗${RESET} %s\n" "$f"
  done
  printf "\n"
  exit 1
fi
