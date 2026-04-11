#!/usr/bin/env bash
# tests/verify-cron-execution.sh — End-to-end regression test for the
# OpenClaw cron delivery pipeline.
#
# What this replaces / complements:
#   tests/verify-schedule.sh only asserts that cron jobs are REGISTERED
#   with the right shape (name, sessionTarget, lightContext,
#   delivery.channel). It never actually RUNS a job, so it cannot catch
#   delivery-time failures.
#
#   Task #34 (v0.5.0): every registered cron job silently failed with
#   `Error: Telegram recipient must be a numeric chat ID` because the
#   wizard passed `--to "user:${TELEGRAM_USER_ID}"`, and openclaw's
#   parseTelegramTarget regex /^(.+):(\d+)$/ split that into
#   chatId='user', threadId=<the real user id>. The registration step
#   did not reject this — the bomb only went off at delivery time.
#
#   This script exercises the WHOLE pipeline:
#     1. register a throwaway "execution-test-canary" cron job
#     2. trigger it immediately via `cron run <id>`
#     3. poll `cron runs --id <id>` until a `finished` entry appears
#     4. assert status == "ok" AND deliveryStatus != "error"
#     5. remove the canary job (cleanup always runs via trap)
#
#   It must FAIL against a broken stack (the v0.4.4 state) and PASS
#   after the wizard fix in PR #34.
#
# When to run:
#   - After `scripts/wizard.py` finishes (post-install)
#   - After any change to the wizard's _register_cron() code path
#   - After bumping the openclaw image (delivery provider regressions)
#
# What it does NOT do:
#   - It does not poll Telegram's getUpdates for the message body. That
#     path is inherently racy (another client may have long-polled the
#     update first, draining it). Asserting on openclaw's own
#     `deliveryStatus` is sufficient because the broken state manifests
#     there as `error` + a non-empty `error` field on the run.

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
# Auto-detect the gateway container by service suffix so this script works
# whether the compose project name is `yabby` (post filesystem rename) or
# `opendeclawed` (pre — the sidebar situation right after v0.7.0 merged).
OPENCLAW_CONTAINER="${OPENCLAW_CONTAINER:-$(docker ps --filter name=openclaw-gateway-1 --format '{{.Names}}' | head -1)}"
[[ -n "$OPENCLAW_CONTAINER" ]] || OPENCLAW_CONTAINER="yabby-openclaw-gateway-1"

# Poll budget for the canary run. The canary message is trivial — a
# single short reply with no tool calls — so a cold mlx-vlm load plus
# decode should comfortably fit in 180s on M4 Pro 24 GB. Bump if you
# see spurious timeouts; do not lower below 120s.
POLL_TIMEOUT_S="${POLL_TIMEOUT_S:-180}"
POLL_INTERVAL_S="${POLL_INTERVAL_S:-3}"

CANARY_NAME="execution-test-canary"
# Far-future cron expr so the job never fires on its own schedule while
# the test is running — we trigger it explicitly via `cron run`.
CANARY_CRON="0 0 1 1 *"
CANARY_MSG="Reply with CANARY_OK and nothing else. Keep it under 20 characters."

# ── Dependencies ─────────────────────────────────────────────────────────────
command -v docker &>/dev/null || die "docker not on PATH"
command -v jq &>/dev/null     || die "jq not on PATH (brew install jq)"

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

printf "\n${BOLD}=== yabby — verify-cron-execution canary ===${RESET}\n\n"

# ── Cleanup trap ─────────────────────────────────────────────────────────────
# Always try to remove any canary job by name on exit, even on failure.
# This also cleans up stragglers from prior interrupted runs.
CANARY_ID=""
cleanup() {
  local rc=$?
  # Prefer the id we captured; otherwise look up every job named CANARY_NAME.
  local ids=""
  if [[ -n "$CANARY_ID" ]]; then
    ids="$CANARY_ID"
  else
    ids="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
      'node dist/index.js cron list --json 2>/dev/null' 2>/dev/null \
      | jq -r --arg n "$CANARY_NAME" \
          'if type == "array" then . else (.jobs // []) end
           | .[] | select(.name == $n) | .id' 2>/dev/null || true)"
  fi
  if [[ -n "$ids" ]]; then
    for id in $ids; do
      docker exec "$OPENCLAW_CONTAINER" sh -lc \
        "node dist/index.js cron rm $id" >/dev/null 2>&1 || true
    done
    info "cleanup: removed canary job(s): $ids"
  fi
  exit $rc
}
trap cleanup EXIT INT TERM

# Best-effort: remove any stragglers from a previous run BEFORE we add
# a fresh one, so `cron list` doesn't accumulate duplicates.
STRAGGLERS="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
  'node dist/index.js cron list --json 2>/dev/null' 2>/dev/null \
  | jq -r --arg n "$CANARY_NAME" \
      'if type == "array" then . else (.jobs // []) end
       | .[] | select(.name == $n) | .id' 2>/dev/null || true)"
if [[ -n "$STRAGGLERS" ]]; then
  warn "found leftover canary job(s) from a previous run, removing: $STRAGGLERS"
  for id in $STRAGGLERS; do
    docker exec "$OPENCLAW_CONTAINER" sh -lc \
      "node dist/index.js cron rm $id" >/dev/null 2>&1 || true
  done
fi

# ── 1. Register the canary ───────────────────────────────────────────────────
info "Registering canary cron job (${CANARY_NAME})..."
ADD_OUTPUT="$(docker exec \
  -e TZ="${TZ:-UTC}" \
  -e TELEGRAM_USER_ID="${TELEGRAM_USER_ID}" \
  "$OPENCLAW_CONTAINER" sh -lc "node dist/index.js cron add \
    --name ${CANARY_NAME} \
    --cron '${CANARY_CRON}' \
    --tz UTC \
    --session isolated \
    --light-context \
    --message \"${CANARY_MSG}\" \
    --announce --channel telegram \
    --to \"\${TELEGRAM_USER_ID}\" \
    --json" 2>&1)" || die "cron add failed: $ADD_OUTPUT"

# `cron add --json` emits either {id: ...} or the full job object with .id.
CANARY_ID="$(printf '%s' "$ADD_OUTPUT" | jq -r '.id // .jobId // empty' 2>/dev/null || true)"
if [[ -z "$CANARY_ID" ]]; then
  # Fall back to looking up by name (older CLI versions may not return JSON).
  CANARY_ID="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
    'node dist/index.js cron list --json 2>/dev/null' \
    | jq -r --arg n "$CANARY_NAME" \
        'if type == "array" then . else (.jobs // []) end
         | map(select(.name == $n)) | last.id // empty')"
fi
[[ -n "$CANARY_ID" ]] || die "could not resolve canary job id after add (output: $ADD_OUTPUT)"
ok "registered: ${CANARY_ID}"

# Sanity: confirm the stored `to` field is a bare numeric chat id, not
# a prefixed form. This is the exact shape regression we're guarding.
STORED_TO="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
  'node dist/index.js cron list --json 2>/dev/null' \
  | jq -r --arg id "$CANARY_ID" \
      'if type == "array" then . else (.jobs // []) end
       | .[] | select(.id == $id) | .delivery.to // empty')"
if ! [[ "$STORED_TO" =~ ^-?[0-9]+$ ]]; then
  die "canary delivery.to is not a bare numeric chat id: '${STORED_TO}' — the wizard is re-introducing a prefix"
fi
ok "delivery.to stored as bare numeric chat id: ${STORED_TO}"

# ── 2. Trigger the canary immediately ────────────────────────────────────────
info "Triggering canary via 'cron run ${CANARY_ID}'..."
RUN_OUT="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
  "node dist/index.js cron run ${CANARY_ID}" 2>&1)" \
  || die "cron run failed: $RUN_OUT"
ok "cron run dispatched"

# ── 3. Poll cron runs until we see a finished entry ──────────────────────────
info "Polling cron runs (timeout ${POLL_TIMEOUT_S}s, every ${POLL_INTERVAL_S}s)..."
START_TS="$(date +%s)"
FINAL_RUN=""
while :; do
  NOW_TS="$(date +%s)"
  ELAPSED=$(( NOW_TS - START_TS ))
  if (( ELAPSED >= POLL_TIMEOUT_S )); then
    die "timed out after ${POLL_TIMEOUT_S}s waiting for canary to finish — last runs JSON: $(docker exec "$OPENCLAW_CONTAINER" sh -lc "node dist/index.js cron runs --id ${CANARY_ID} --limit 5" 2>&1 || true)"
  fi

  RUNS_JSON="$(docker exec "$OPENCLAW_CONTAINER" sh -lc \
    "node dist/index.js cron runs --id ${CANARY_ID} --limit 5" 2>/dev/null || true)"
  if [[ -z "$RUNS_JSON" ]]; then
    sleep "$POLL_INTERVAL_S"
    continue
  fi

  # Find the newest entry where action == "finished".
  FINAL_RUN="$(printf '%s' "$RUNS_JSON" | jq -c \
    '(.entries // []) | map(select(.action == "finished")) | sort_by(.ts) | last // empty' 2>/dev/null || true)"
  if [[ -n "$FINAL_RUN" && "$FINAL_RUN" != "null" ]]; then
    ok "canary finished after ${ELAPSED}s"
    break
  fi
  sleep "$POLL_INTERVAL_S"
done

# ── 4. Assert on the final run ───────────────────────────────────────────────
STATUS="$(printf '%s' "$FINAL_RUN" | jq -r '.status // empty')"
ERROR_MSG="$(printf '%s' "$FINAL_RUN" | jq -r '.error // empty')"
DELIVERY_STATUS="$(printf '%s' "$FINAL_RUN" | jq -r '.deliveryStatus // empty')"

printf "\n${BOLD}--- final run ---${RESET}\n"
printf "  status          = %s\n" "${STATUS:-<empty>}"
printf "  error           = %s\n" "${ERROR_MSG:-<none>}"
printf "  deliveryStatus  = %s\n" "${DELIVERY_STATUS:-<empty>}"
printf "\n"

ASSERT_FAILED=0
if [[ "$STATUS" != "ok" ]]; then
  fail "run status != ok (got '${STATUS}', error: '${ERROR_MSG}')"
  ASSERT_FAILED=1
fi

# deliveryStatus must not be an error. The openclaw CLI reports
# deliveryStatus as "unknown" for jobs where delivery is still in
# flight or where the channel failed — the bug under test manifests
# as status=error + lastError containing "numeric chat ID", so we
# guard on the error field as well.
if [[ "$DELIVERY_STATUS" == "error" ]]; then
  fail "deliveryStatus == error"
  ASSERT_FAILED=1
fi
if [[ "$ERROR_MSG" == *"numeric chat ID"* ]]; then
  fail "caught the exact task #34 regression: '${ERROR_MSG}'"
  ASSERT_FAILED=1
fi

if (( ASSERT_FAILED == 1 )); then
  printf "\n${RED}${BOLD}verify-cron-execution FAILED${RESET}\n"
  exit 1
fi

printf "${GREEN}${BOLD}verify-cron-execution PASSED — cron registration + execution + delivery all work.${RESET}\n\n"
exit 0
