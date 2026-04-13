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
#     (c) the Telegram delivery path (--to ${TELEGRAM_USER_ID}) is
#         syntactically valid — bare numeric chat ID, no prefix (the
#         old `user:` prefix was a bug, fixed in v0.5.0; see
#         tests/verify-cron-execution.sh for the end-to-end regression)
#
# When to run:
#   - After `scripts/wizard.py` completes (post-install)
#   - After `scripts/update.sh` (post-upgrade, in case the CLI changed)
#   - Any time you suspect scheduled jobs have drifted
#
# Expected output on success (v0.7.9+):
#   [OK]    Email prioritize
#   [OK]    Calendar summary
#   [OK]    Container vuln scan
#   [OK]    Image update check
#   [OK]    Telegram delivery: PASS
#   All 4 cron jobs verified. Canary delivered.
#
# Note: News digest, Blog post, RSS summarize, and Wiki compile moved to
# launchd in v0.7.9 (com.yabby.news-digest, com.yabby.daily-blog, etc.).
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
YABBY_DIR="$(dirname "$SCRIPT_DIR")"
OPENCLAW_CONTAINER="yabby-openclaw-gateway-1"

# ── Dependencies ─────────────────────────────────────────────────────────────
command -v docker &>/dev/null || die "docker not on PATH"
command -v jq &>/dev/null     || die "jq not on PATH (brew install jq)"
command -v curl &>/dev/null   || die "curl not on PATH"

# ── Secrets ──────────────────────────────────────────────────────────────────
SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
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

printf "\n${BOLD}=== yabby — verify-schedule canary ===${RESET}\n\n"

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
# Cron jobs are stored as structured JSON by the openclaw CLI, NOT as
# literal command-line strings. Each job has:
#   .name                            — display name
#   .sessionTarget                   — "isolated" | "assistant" | ...
#   .payload.lightContext            — bool
#   .delivery.channel                — "telegram" | "email" | ...
# An earlier version of this script grep'd for "--session isolated" style
# flag substrings which never appear in the stored form. The current
# version extracts each field via jq and asserts the concrete values.
# v0.7.9+: News digest, Blog post, RSS summarize, Wiki compile moved to launchd
# (com.yabby.news-digest, com.yabby.daily-blog, etc.). Only these four are
# registered as native openclaw cron jobs now.
EXPECTED_JOBS=(
  "Email prioritize"
  "Calendar summary"
  "Container vuln scan"
  "Image update check"
)

FAILED_JOBS=()

for name in "${EXPECTED_JOBS[@]}"; do
  # Pull the whole job object for this name — empty string if not found.
  JOB_JSON="$(printf '%s' "$NORMALISED" \
    | jq -c --arg n "$name" '.[] | select(.name == $n)' 2>/dev/null || true)"
  if [[ -z "$JOB_JSON" ]]; then
    fail "${name} — not registered"
    FAILED_JOBS+=("${name}: missing")
    continue
  fi

  session_target="$(printf '%s' "$JOB_JSON" | jq -r '.sessionTarget // empty' 2>/dev/null || true)"
  light_context="$(printf '%s' "$JOB_JSON" | jq -r '.payload.lightContext // empty' 2>/dev/null || true)"
  delivery_channel="$(printf '%s' "$JOB_JSON" | jq -r '.delivery.channel // empty' 2>/dev/null || true)"

  missing_flags=()
  [[ "$session_target" == "isolated" ]] || missing_flags+=("sessionTarget=isolated (got '${session_target}')")
  [[ "$light_context" == "true" ]]     || missing_flags+=("payload.lightContext=true (got '${light_context}')")
  [[ "$delivery_channel" == "telegram" ]] || missing_flags+=("delivery.channel=telegram (got '${delivery_channel}')")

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
CANARY_TEXT="yabby verify-schedule canary at $(date -Iseconds)"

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
If error_code=400 with 'chat not found', the --to \${TELEGRAM_USER_ID} \
format in scripts/wizard.py CRON_JOBS is wrong and needs fixing.\n"
fi
exit 1
