#!/usr/bin/env bash
# scripts/health-check.sh — Full health verification for the yabby stack.
# Used by launchd (5-minute monitor) and called manually.
# Exit 0 = all checks passed. Exit 1 = one or more checks failed.
set -euo pipefail

# Bash 5+ required. This script uses a python heredoc inside $(...) command
# substitution, which trips a parser bug in macOS system bash 3.2.
if (( BASH_VERSINFO[0] < 5 )); then
  printf "ERROR: this script requires bash 5 or newer. You're running: %s\n" "$BASH_VERSION" >&2
  printf "Install it with: brew install bash\n" >&2
  printf "And ensure /opt/homebrew/bin is ahead of /bin in PATH.\n" >&2
  exit 1
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

FAILURES=()

pass()    { printf "  ${GREEN}✓${RESET} %s\n" "$*"; }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAILURES+=("$*"); }
warn()    { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

# Load per-install config — key-by-key only, never source.
# Sourcing allows arbitrary code execution via config file manipulation (see threat model T2).
CONFIG_FILE="${HOME}/.yabby/config"

config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return 0; }
  # Under bash 5.3 + set -o pipefail, a "no match" from grep propagates
  # non-zero through the pipeline and kills the script at the call site.
  # Resolve to a captured variable first so we can normalise to empty
  # string + exit 0 on no-match. Same pattern as scripts/start.sh.
  local line
  line="$(grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null || true)"
  [[ -z "$line" ]] && { printf ""; return 0; }
  printf '%s' "${line#*=}" | tr -d "\"'"
}

# ── Secrets from ~/.yabby/secrets.env ──────────────────────────────────
SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
  [[ "$PERMS" == "600" ]] || { printf "secrets.env permissions %s, expected 600\n" "$PERMS" >&2; exit 1; }
  set -a; source "$SECRETS_FILE"; set +a
fi
# For Telegram DMs chat_id == user_id; accept either name so old installs keep working.
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-${TELEGRAM_USER_ID:-}}"
# Health check is tolerant of missing secrets — it just skips those checks.
# RESTIC_PASSWORD exported by `set -a` above if present. Default to empty so
# the `[[ -n "$RESTIC_PASSWORD" ]]` guard in section 9 does not trip `set -u`
# on installs that don't have a restic repo yet.
: "${RESTIC_PASSWORD:=}"

RESTIC_REPOSITORY="${BACKUP_DEST:-$(config_get BACKUP_DEST)}"
export RESTIC_REPOSITORY

MLX_HOST="${MLX_HOST:-$(config_get MLX_HOST)}"
MLX_HOST="${MLX_HOST:-127.0.0.1}"
MLX_TOOL_PORT="${MLX_TOOL_PORT:-$(config_get MLX_TOOL_PORT)}"
MLX_TOOL_PORT="${MLX_TOOL_PORT:-11435}"
MLX_REASON_PORT="${MLX_REASON_PORT:-$(config_get MLX_REASON_PORT)}"
MLX_REASON_PORT="${MLX_REASON_PORT:-11436}"
MLX_TOOL_MODEL="${MLX_TOOL_MODEL:-$(config_get MLX_TOOL_MODEL)}"
MLX_TOOL_MODEL="${MLX_TOOL_MODEL:-mlx-community/Qwen3-8B-4bit}"
MLX_REASON_MODEL="${MLX_REASON_MODEL:-$(config_get MLX_REASON_MODEL)}"
MLX_REASON_MODEL="${MLX_REASON_MODEL:-mlx-community/Qwen3.5-9B-4bit}"

# Optional config overrides — all have safe defaults if not set.
TAILSCALE_EXIT_NODE="$(config_get TAILSCALE_EXIT_NODE)"
BACKUP_WARN_HOURS="$(config_get BACKUP_WARN_HOURS)"
STALWART_IMAP_HOST="$(config_get STALWART_IMAP_HOST)"
STALWART_IMAP_PORT="$(config_get STALWART_IMAP_PORT)"
SEARXNG_HOST="$(config_get SEARXNG_HOST)"
SEARXNG_PORT="$(config_get SEARXNG_PORT)"
BLOCKY_DNS_HOST="$(config_get BLOCKY_DNS_HOST)"

printf "\n${BOLD}=== yabby Health Check — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── 1. mlx-lm.server (dual model) ─────────────────────────────────────────────
section "mlx-lm.server (tool model)"
if curl -sf "http://${MLX_HOST}:${MLX_TOOL_PORT}/v1/models" &>/dev/null; then
  pass "Tool model API responding at ${MLX_HOST}:${MLX_TOOL_PORT}"
else
  fail "mlx-lm.server (tool) not responding at ${MLX_HOST}:${MLX_TOOL_PORT}"
fi

if curl -sf "http://${MLX_HOST}:${MLX_TOOL_PORT}/v1/models" 2>/dev/null \
    | MLX_TOOL_MODEL="$MLX_TOOL_MODEL" uv run python -c "
import sys, json, os
d = json.load(sys.stdin)
wanted = os.environ.get('MLX_TOOL_MODEL', '')
ids = [m.get('id','') for m in d.get('data', [])]
exit(0 if any(wanted in i for i in ids) else 1)
" 2>/dev/null; then
  pass "${MLX_TOOL_MODEL} loaded"
else
  fail "${MLX_TOOL_MODEL} not in /v1/models (restart mlx-lm.server with --model ${MLX_TOOL_MODEL})"
fi

section "mlx-lm.server (reasoning model)"
if curl -sf "http://${MLX_HOST}:${MLX_REASON_PORT}/v1/models" &>/dev/null; then
  pass "Reasoning model API responding at ${MLX_HOST}:${MLX_REASON_PORT}"
else
  fail "mlx-lm.server (reasoning) not responding at ${MLX_HOST}:${MLX_REASON_PORT}"
fi

if curl -sf "http://${MLX_HOST}:${MLX_REASON_PORT}/v1/models" 2>/dev/null \
    | MLX_REASON_MODEL="$MLX_REASON_MODEL" uv run python -c "
import sys, json, os
d = json.load(sys.stdin)
wanted = os.environ.get('MLX_REASON_MODEL', '')
ids = [m.get('id','') for m in d.get('data', [])]
exit(0 if any(wanted in i for i in ids) else 1)
" 2>/dev/null; then
  pass "${MLX_REASON_MODEL} loaded"
else
  fail "${MLX_REASON_MODEL} not in /v1/models (restart mlx-lm.server with --model ${MLX_REASON_MODEL})"
fi

# ── 2. OrbStack / Docker ──────────────────────────────────────────────────────
section "OrbStack / Docker"
if docker info &>/dev/null; then
  pass "Docker (OrbStack) responding"
else
  fail "Docker not responding — is OrbStack running?"
fi

# ── 3. Container health ───────────────────────────────────────────────────────
section "Containers"
CONTAINER_FAIL=0
if docker info &>/dev/null; then
  cd "$YABBY_DIR"
  COMPOSE_JSON="$(docker compose ps --format json 2>/dev/null || true)"
  if [[ -z "$COMPOSE_JSON" ]]; then
    fail "No containers found — stack may not be running"
    CONTAINER_FAIL=1
  else
    # Parse one JSON object per line from compose ps.
    # NOTE: data is passed via env var, not stdin — the python program body
    # IS stdin (via the heredoc), so any pipe to python3 would be clobbered
    # by the heredoc. See shellcheck SC2259.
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
      FAILURES+=("One or more containers unhealthy — run: docker compose ps")
    fi
  fi
fi

# ── 4. Radicale CalDAV ────────────────────────────────────────────────────────
section "Radicale CalDAV"
RADICALE_HOST="${RADICALE_HOST:-127.0.0.1}"
RADICALE_PORT="${RADICALE_PORT:-5232}"
# Discovery root: any HTTP response (200/207/302/401) means Radicale is alive.
# 401 is the expected response without auth, and proves the server is up.
RADICALE_CODE="$(curl -s -o /dev/null -w '%{http_code}' \
  --max-time 5 "http://${RADICALE_HOST}:${RADICALE_PORT}/" 2>/dev/null || echo '000')"
case "$RADICALE_CODE" in
  200|207|301|302|401)
    pass "Radicale CalDAV responding at ${RADICALE_HOST}:${RADICALE_PORT} (HTTP ${RADICALE_CODE})"
    ;;
  *)
    fail "Radicale CalDAV not responding at ${RADICALE_HOST}:${RADICALE_PORT} (HTTP ${RADICALE_CODE})"
    ;;
esac

# ── 5. SearXNG ────────────────────────────────────────────────────────────────
section "SearXNG"
SEARXNG_HOST="${SEARXNG_HOST:-127.0.0.1}"
SEARXNG_PORT="${SEARXNG_PORT:-8888}"
if curl -sf "http://${SEARXNG_HOST}:${SEARXNG_PORT}/" &>/dev/null; then
  pass "SearXNG responding at ${SEARXNG_HOST}:${SEARXNG_PORT}"
else
  fail "SearXNG not responding at ${SEARXNG_HOST}:${SEARXNG_PORT}"
fi

# ── 6. Blocky DNS ─────────────────────────────────────────────────────────────
section "Blocky DNS"
BLOCKY_HOST="${BLOCKY_DNS_HOST:-127.0.0.1}"
# Use a well-known resolvable domain; avoid hardcoding a specific IP expectation
if dig @"${BLOCKY_HOST}" cloudflare.com A +short +time=3 &>/dev/null; then
  pass "Blocky DNS resolving at ${BLOCKY_HOST}:53"
else
  fail "Blocky DNS not responding at ${BLOCKY_HOST}:53"
fi

# ── 7. Tailscale ─────────────────────────────────────────────────────────────
section "Tailscale"
TAILSCALE_EXIT_NODE="${TAILSCALE_EXIT_NODE:-false}"
if command -v tailscale &>/dev/null; then
  TS_BACKEND="$(tailscale status --json 2>/dev/null \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState','unknown'))" \
    2>/dev/null || echo "unknown")"

  if [[ "$TS_BACKEND" == "Running" ]]; then
    pass "Tailscale connected (state: Running)"
  else
    fail "Tailscale state: ${TS_BACKEND}"
  fi

  if [[ "$TAILSCALE_EXIT_NODE" == "true" ]]; then
    if tailscale status --json 2>/dev/null \
        | python3 -c "
import sys, json
d = json.load(sys.stdin)
self = d.get('Self', {})
exit(0 if self.get('ExitNodeOption', False) else 1)
" 2>/dev/null; then
      pass "Exit node advertised"
    else
      fail "TAILSCALE_EXIT_NODE=true but node is not advertising as exit node"
    fi
  else
    warn "Tailscale exit node not configured (TAILSCALE_EXIT_NODE != true)"
  fi
else
  fail "tailscale not on PATH"
fi

# ── 8. External backup volume ────────────────────────────────────────────────
section "Backup Volume"
if [[ -z "$RESTIC_REPOSITORY" ]]; then
  warn "BACKUP_DEST not configured — skipping backup volume check"
elif [[ "$(echo "$RESTIC_REPOSITORY" | cut -d'/' -f1-3)" == /Volumes/* ]]; then
  BACKUP_VOLUME_ROOT="$(echo "$RESTIC_REPOSITORY" | cut -d'/' -f1-3)"
  if [[ -d "$BACKUP_VOLUME_ROOT" ]]; then
    pass "Backup volume mounted at ${BACKUP_VOLUME_ROOT}"

    USAGE_PCT="$(df "$BACKUP_VOLUME_ROOT" | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
    if [[ -n "$USAGE_PCT" ]] && [[ "$USAGE_PCT" -ge 80 ]]; then
      fail "Backup volume disk usage at ${USAGE_PCT}% — above 80% threshold"
    else
      pass "Backup volume disk usage: ${USAGE_PCT:-?}%"
    fi
  else
    fail "Backup volume not mounted at ${BACKUP_VOLUME_ROOT}"
  fi
else
  # Non-removable path — just check it exists
  if [[ -d "$RESTIC_REPOSITORY" ]]; then
    pass "Backup repository exists at ${RESTIC_REPOSITORY}"
  else
    warn "Backup repository not found at ${RESTIC_REPOSITORY} — backup may not have run yet"
  fi
fi

# ── 9. Restic backup age ──────────────────────────────────────────────────────
section "Restic Backups"
if [[ -d "$RESTIC_REPOSITORY" ]] && command -v restic &>/dev/null && [[ -n "$RESTIC_PASSWORD" ]]; then
  LAST_SNAP="$(restic snapshots --json --latest 1 2>/dev/null \
    | python3 -c "
import sys, json, datetime
snaps = json.load(sys.stdin)
if not snaps:
    print('none')
else:
    t = snaps[0]['time']
    dt = datetime.datetime.fromisoformat(t.replace('Z', '+00:00'))
    now = datetime.datetime.now(datetime.timezone.utc)
    age_hours = (now - dt).total_seconds() / 3600
    print(f'{age_hours:.1f}')
" 2>/dev/null || echo "error")"

  if [[ "$LAST_SNAP" == "none" ]]; then
    fail "No restic snapshots found — backup has never run"
  elif [[ "$LAST_SNAP" == "error" ]]; then
    warn "Could not read restic snapshots (repo may be locked or password wrong)"
  else
    MAX_AGE="${BACKUP_WARN_HOURS:-2}"
    TOO_OLD="$(python3 -c "print('yes' if float('${LAST_SNAP}') > float('${MAX_AGE}') else 'no')" 2>/dev/null || echo 'yes')"
    if [[ "$TOO_OLD" == "yes" ]]; then
      fail "Last backup was ${LAST_SNAP}h ago — expected ≤ ${MAX_AGE}h"
    else
      pass "Last backup: ${LAST_SNAP}h ago"
    fi
  fi
else
  warn "Restic check skipped (repo not mounted, restic not installed, or RESTIC_PASSWORD not set in secrets.env)"
fi

# ── 10. Wiki knowledge base ──────────────────────────────────────────────────
section "Wiki Knowledge Base"
WIKI_DIR="${HOME}/.yabby/wiki"
if [[ -d "$WIKI_DIR" ]]; then
  WIKI_PAGE_COUNT="$(find "$WIKI_DIR" -name '*.md' ! -name 'INDEX.md' ! -name 'LINT-*.md' 2>/dev/null | wc -l | tr -d ' ')"
  WIKI_LAST_COMPILE=""
  if [[ -f "${WIKI_DIR}/INDEX.md" ]]; then
    WIKI_LAST_COMPILE="$(grep 'Last compiled:' "${WIKI_DIR}/INDEX.md" 2>/dev/null | head -1 | sed 's/.*Last compiled: //' | cut -d'|' -f1 | tr -d '*' | xargs)"
  fi
  if [[ "$WIKI_PAGE_COUNT" -eq 0 ]]; then
    warn "Wiki exists but has no pages yet — runs Sunday 04:00"
  else
    pass "Wiki: ${WIKI_PAGE_COUNT} page(s)${WIKI_LAST_COMPILE:+ | last compiled: ${WIKI_LAST_COMPILE}}"
  fi
else
  warn "Wiki directory not found — will be created at next start"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
NUM_FAIL="${#FAILURES[@]}"

if [[ $NUM_FAIL -eq 0 ]]; then
  printf "${GREEN}${BOLD}All checks passed.${RESET}\n\n"
  EXIT_CODE=0
else
  printf "${RED}${BOLD}${NUM_FAIL} check(s) failed:${RESET}\n"
  for f in "${FAILURES[@]}"; do
    printf "  ${RED}✗${RESET} %s\n" "$f"
  done
  printf "\n"
  EXIT_CODE=1
fi

# ── Alert on state transitions (fail→pass and pass→fail) ────────────────────
# Persist last-known status in ~/.yabby/state/health-last-status.
# On transition pass→fail we emit an alert; on fail→pass we emit a
# "service restored" message. Same-state runs stay silent so the user
# isn't spammed with an "all good" every 5 minutes.
STATE_DIR="${HOME}/.yabby/state"
STATE_FILE="${STATE_DIR}/health-last-status"
mkdir -p "$STATE_DIR" 2>/dev/null || true

LAST_STATUS="unknown"
LAST_FAILURES=""
if [[ -f "$STATE_FILE" ]]; then
  # Format: status\tfailures
  LAST_STATUS="$(head -n1 "$STATE_FILE" 2>/dev/null | cut -f1 || echo unknown)"
  LAST_FAILURES="$(head -n1 "$STATE_FILE" 2>/dev/null | cut -f2- || echo '')"
fi

CURRENT_STATUS="pass"
(( EXIT_CODE != 0 )) && CURRENT_STATUS="fail"
CURRENT_FAILURES="$(IFS='; '; echo "${FAILURES[*]}")"

# Default every optional alerting var to empty so `set -u` doesn't abort
# the script before we reach the Telegram fallback. SLACK_WEBHOOK is never
# written to secrets.env by the wizard, so under `set -euo pipefail` the
# first `[[ -n "$SLACK_WEBHOOK" ]]` below would kill the script and every
# real health failure would be silent. Keep fail-fast for the main checks
# above; relax only inside this alert block.
: "${SLACK_WEBHOOK:=}"
: "${TELEGRAM_BOT_TOKEN:=}"
: "${TELEGRAM_CHAT_ID:=}"

send_alert() {
  local msg="$1"
  if [[ -n "$SLACK_WEBHOOK" ]]; then
    curl -sf -X POST "$SLACK_WEBHOOK" \
      -H 'Content-Type: application/json' \
      -d "{\"text\": \"${msg}\"}" &>/dev/null || true
  fi
  if [[ -n "$TELEGRAM_BOT_TOKEN" ]] && [[ -n "$TELEGRAM_CHAT_ID" ]]; then
    curl -sf "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
      -d "chat_id=${TELEGRAM_CHAT_ID}" \
      --data-urlencode "text=${msg}" &>/dev/null || true
  fi
}

if [[ "$CURRENT_STATUS" == "fail" && "$LAST_STATUS" != "fail" ]]; then
  # pass → fail (or first run with failures): fire the existing alert.
  send_alert "[yabby] ${NUM_FAIL} health check(s) failed on $(hostname) at $(date '+%H:%M %Z'): ${CURRENT_FAILURES}"
elif [[ "$CURRENT_STATUS" == "pass" && "$LAST_STATUS" == "fail" ]]; then
  # fail → pass: emit the "service restored" line, including which checks
  # recovered so the operator can correlate with any mitigation they ran.
  send_alert "[yabby] ✅ service restored on $(hostname) at $(date '+%H:%M %Z') — all health checks now passing. Previous failures: ${LAST_FAILURES:-unknown}"
fi

# Persist current state for the next run. Tab-separated so cut -f1 / -f2-
# can parse it back out without worrying about spaces in the failure list.
printf '%s\t%s\n' "$CURRENT_STATUS" "$CURRENT_FAILURES" > "$STATE_FILE" 2>/dev/null || true

exit $EXIT_CODE
