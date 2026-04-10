#!/usr/bin/env bash
# tests/verify-schedule.sh — First-fire verification canary for native
# OpenClaw cron jobs.
#
# What this replaces:
#   Commit 807ebf5 ("18 post-audit issues") introduced H5, which retired
#   six launchd plists that used to call agent-exec.sh, and replaced them
#   with native `openclaw cron` jobs registered inside the gateway
#   container. Until those jobs fire naturally on their schedule, there
#   was no way to verify that:
#     (a) all six jobs were actually registered
#     (b) each has the expected flags (--session isolated, --light-context,
#         --channel telegram)
#     (c) the Telegram delivery path (--to user:${TELEGRAM_USER_ID}) is
#         actually valid — the `user:` prefix was flagged tentative
#         and could 404 on first fire
#
# When to run:
#   - After `scripts/wizard.py` completes (post-install)
#   - After `scripts/update.sh` (post-upgrade, in case the CLI changed)
#   - Any time you suspect scheduled jobs have drifted
#
# Expected output on success:
#   [OK]    News digest
#   [OK]    Blog post
#   [OK]    Email prioritize
#   [OK]    RSS summarize
#   [OK]    Calendar summary
#   [OK]    Wiki compile
#   [OK]    Telegram delivery: PASS
#   All 6 cron jobs verified. Canary delivered.
#
# On failure, per-job [FAIL] lines include a reason (missing job,
# missing flag), and the Telegram block prints Telegram's error_code +
# description verbatim so you can fix the --to format.
#
# This script does NOT trigger any scheduled job. It only inspects the
# registered job list and sends a single plain Telegram message using
# the same bot token the jobs themselves use.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
fail()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
OPENCLAW_CONTAINER="opendeclawed-openclaw-gateway-1"

# ── Dependencies ─────────────────────────────────────────────────────────────
command -v docker &>/dev/null || die "docker not on PATH"
command -v jq &>/dev/null     || die "jq not on PATH (brew install jq)"
command -v curl &>/dev/null   || die "curl not on PATH"

# ── Secrets ──────────────────────────────────────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "secrets.env not found at ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "secrets.env permissions ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

: "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN not set in secrets.env}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-${TELEGRAM_USER_ID:-}}"
[[ -n "$TELEGRAM_CHAT_ID" ]] || die "TELEGRAM_USER_ID / TELEGRAM_CHAT_ID not set in secrets.env"

# ── Gateway running? ─────────────────────────────────────────────────────────
if ! docker inspect -f '{{.State.Running}}' "$OPENCLAW_CONTAINER" 2>/dev/null | grep -q true; then
  die "${OPENCLAW_CONTAINER} is not running — start the stack first (scripts/start.sh)"
fi

printf "\n${BOLD}=== OpenDeclawed — verify-schedule canary ===${RESET}\n\n"

# ── 1. cron list ─────────────────────────────────────────────────────────────
# The wizard registers jobs via `node dist/index.js cron add`, and its cleanup
# path uses `cron list --json` which returns either a bare array or
# `{jobs: [...]}`. We normalise both shapes with jq.
info "Querying registered cron jobs via openclaw CLI..."

CRON_JSON="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
  'node dist/index.js cron list --json 2>/dev/null' || true)"

if [[ -z "$CRON_JSON" ]]; then
  die "empty output from 'node dist/index.js cron list --json' inside ${OPENCLAW_CONTAINER}. \
Run 'docker exec ${OPENCLAW_CONTAINER} node dist/index.js cron list --help' to inspect \
supported flags — this script assumes --json is supported."
fi

# Normalise to an array regardless of top-level shape. jq will error on
# non-JSON input; capture and report cleanly.
if ! NORMALISED="$(printf '%s' "$CRON_JSON" | jq -c 'if type == "array" then . else (.jobs // []) end' 2>&1)"; then
  die "cron list output is not valid JSON: ${NORMALISED}"
fi

# ── 2. Per-job assertions ────────────────────────────────────────────────────
# Each expected job name. The command field name may vary (command / cmd /
# message); we stringify the whole job object and grep for the flag tokens so
# we're resilient to cosmetic schema drift.
EXPECTED_JOBS=(
  "News digest"
  "Blog post"
  "Email prioritize"
  "RSS summarize"
  "Calendar summary"
  "Wiki compile"
)
REQUIRED_FLAGS=(
  "--session isolated"
  "--light-context"
  "--channel telegram"
)

FAILED_JOBS=()

for name in "${EXPECTED_JOBS[@]}"; do
  # Extract the job matching this name as a compact string containing every
  # scalar field — survives whatever key the CLI uses for the command line.
  JOB_BLOB="$(printf '%s' "$NORMALISED" \
    | jq -r --arg n "$name" '.[] | select(.name == $n) | tostring' 2>/dev/null || true)"
  if [[ -z "$JOB_BLOB" ]]; then
    fail "${name} — not registered"
    FAILED_JOBS+=("${name}: missing")
    continue
  fi

  missing_flags=()
  for flag in "${REQUIRED_FLAGS[@]}"; do
    if [[ "$JOB_BLOB" != *"$flag"* ]]; then
      missing_flags+=("$flag")
    fi
  done

  if (( ${#missing_flags[@]} > 0 )); then
    fail "${name} — missing flags: ${missing_flags[*]}"
    FAILED_JOBS+=("${name}: missing ${missing_flags[*]}")
  else
    ok "${name}"
  fi
done

# ── 3. Telegram canary ───────────────────────────────────────────────────────
printf "\n"
info "Sending Telegram canary..."
CANARY_TEXT="OpenDeclawed verify-schedule canary at $(date -Iseconds)"

TG_RESPONSE="$(curl -sS "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
  -d "chat_id=${TELEGRAM_CHAT_ID}" \
  -d "text=${CANARY_TEXT}" 2>&1 || true)"

TG_OK="$(printf '%s' "$TG_RESPONSE" | jq -r '.ok // false' 2>/dev/null || echo "false")"

TELEGRAM_FAILED=0
if [[ "$TG_OK" == "true" ]]; then
  ok "Telegram delivery: PASS"
else
  TG_ERR_CODE="$(printf '%s' "$TG_RESPONSE" | jq -r '.error_code // "unknown"' 2>/dev/null || echo "unknown")"
  TG_ERR_DESC="$(printf '%s' "$TG_RESPONSE" | jq -r '.description // "no description"' 2>/dev/null || echo "no description")"
  fail "Telegram delivery: error_code=${TG_ERR_CODE} description=${TG_ERR_DESC}"
  printf "        raw response: %s\n" "$TG_RESPONSE"
  TELEGRAM_FAILED=1
fi

# ── 4. Summary + exit ────────────────────────────────────────────────────────
printf "\n"
if (( ${#FAILED_JOBS[@]} == 0 )) && (( TELEGRAM_FAILED == 0 )); then
  printf "${GREEN}${BOLD}All %d cron jobs verified. Canary delivered.${RESET}\n\n" "${#EXPECTED_JOBS[@]}"
  exit 0
fi

printf "${RED}${BOLD}verify-schedule FAILED${RESET}\n"
if (( ${#FAILED_JOBS[@]} > 0 )); then
  printf "Cron job failures:\n"
  for f in "${FAILED_JOBS[@]}"; do
    printf "  - %s\n" "$f"
  done
fi
if (( TELEGRAM_FAILED == 1 )); then
  printf "Telegram canary failed — see error_code/description above. \
If error_code=400 with 'chat not found', the --to user:\${TELEGRAM_USER_ID} \
format in scripts/wizard.py CRON_JOBS is wrong and needs fixing.\n"
fi
exit 1
