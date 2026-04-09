#!/usr/bin/env bash
# scripts/test-resend-e2e.sh — Live end-to-end test of the Resend send/receive loop.
#
# REQUIRES LIVE CREDENTIALS. This test makes real API calls against Resend and
# consumes quota. Do not run in CI without a dedicated test token.
#
# What it does:
#   1. Sends a test email via POST /emails to <testuser>@<domain> where
#      <domain> is your verified receiving domain (RESEND_DOMAIN).
#   2. Waits up to 120 seconds for resend-inbound-poll.sh to pick it up.
#   3. Verifies the message appears in ~/.opendeclawed/inbox/new/ with a
#      matching subject line.
#
# Usage: scripts/test-resend-e2e.sh [timeout_seconds]
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SECRETS_FILE="${HOME}/.opendeclawed/secrets.env"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
# shellcheck disable=SC1090
set -a; source "$SECRETS_FILE"; set +a

RESEND_API_KEY="${RESEND_API_KEY:-}"
RESEND_DOMAIN="${RESEND_DOMAIN:-}"
RESEND_FROM="${RESEND_FROM:-}"
[[ -n "$RESEND_API_KEY" ]] || die "RESEND_API_KEY missing"
[[ -n "$RESEND_DOMAIN" ]]  || die "RESEND_DOMAIN missing (e.g. bordersquirrel.io)"
[[ -n "$RESEND_FROM" ]]    || die "RESEND_FROM missing (e.g. agent@bordersquirrel.io — must be on verified domain)"

TIMEOUT="${1:-120}"
NONCE="$(openssl rand -hex 8)"
SUBJECT="opendeclawed-e2e-${NONCE}"
TO="e2e-${NONCE}@${RESEND_DOMAIN}"
INBOX_NEW="${HOME}/.opendeclawed/inbox/new"

printf "\n${BOLD}=== Resend E2E test ===${RESET}\n"
info "Sending to ${TO} with subject ${SUBJECT}..."

RESP="$(curl -sS -X POST 'https://api.resend.com/emails' \
  -H "Authorization: Bearer ${RESEND_API_KEY}" \
  -H 'Content-Type: application/json' \
  -H 'User-Agent: opendeclawed-e2e-test/1.0' \
  -d @- <<JSON
{
  "from": "${RESEND_FROM}",
  "to": ["${TO}"],
  "subject": "${SUBJECT}",
  "text": "E2E test nonce=${NONCE} at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON
)"

SEND_ID="$(printf '%s' "$RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo '')"
[[ -n "$SEND_ID" ]] || die "Send failed: ${RESP}"
ok "Sent id=${SEND_ID}"

info "Waiting up to ${TIMEOUT}s for delivery + poll pickup..."
DEADLINE=$(( $(date +%s) + TIMEOUT ))
FOUND=""
while [[ "$(date +%s)" -lt "$DEADLINE" ]]; do
  # Run the poller opportunistically so we don't have to wait for the 5-min tick.
  "${SCRIPT_DIR}/resend-inbound-poll.sh" >/dev/null 2>&1 || true
  if grep -rql "$SUBJECT" "$INBOX_NEW" 2>/dev/null; then
    FOUND="$(grep -rl "$SUBJECT" "$INBOX_NEW" | head -n 1)"
    break
  fi
  sleep 5
done

if [[ -z "$FOUND" ]]; then
  die "Message with subject ${SUBJECT} did not appear in ${INBOX_NEW} within ${TIMEOUT}s"
fi

ok "Message delivered and ingested: ${FOUND}"
printf "\n${GREEN}${BOLD}E2E test passed.${RESET}\n\n"
