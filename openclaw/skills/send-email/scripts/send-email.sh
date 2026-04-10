#!/usr/bin/env bash
# send-email.sh — Agent-facing safe email sender.
#
# This script is the SECURITY BOUNDARY between the agent and the outbound
# mail system. The recipient is HARDCODED here and cannot be overridden by
# command-line arguments or environment variables. To allow other recipients
# in the future, edit this file (audit + commit), do NOT thread the recipient
# through the CLI surface.
#
# Usage:
#   send-email.sh <subject> [body-file]
#   echo "body text" | send-email.sh <subject>
#
# The body is read from $2 (file path) if given, otherwise from stdin.
# Subject is mandatory.
#
# Exit codes:
#   0 success
#   1 missing subject
#   2 missing/empty body
#   3 missing RESEND_API_KEY in env
#   4 Resend API rejected the send
set -euo pipefail

# ── Pinned recipient ─────────────────────────────────────────────────────────
# This is the SECURITY BOUNDARY between the agent and the outbound mail
# system. The recipient is BAKED IN at install time (substituted from
# ${OWNER_EMAIL} by start.sh during skill seeding). It is deliberately NOT
# configurable from CLI args or env vars at runtime — that removes the
# attack vector "agent ingests an attacker-controlled email and is convinced
# to forward secrets to attacker.com". To change the destination, re-run the
# wizard (or edit secrets.env + restart) and the next start.sh cycle will
# re-render this file.
readonly ALLOWED_RECIPIENT="${OWNER_EMAIL}"

if [[ $# -lt 1 || -z "${1:-}" ]]; then
  echo "send-email: subject is required" >&2
  echo "usage: send-email.sh <subject> [body-file]" >&2
  exit 1
fi
SUBJECT="$1"

if [[ $# -ge 2 && -n "${2:-}" ]]; then
  if [[ ! -f "$2" ]]; then
    echo "send-email: body file not found: $2" >&2
    exit 2
  fi
  BODY="$(cat "$2")"
else
  BODY="$(cat)"
fi

if [[ -z "${BODY// /}" ]]; then
  echo "send-email: body is empty" >&2
  exit 2
fi

# ── Secrets ──────────────────────────────────────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$SECRETS_FILE"; set +a
fi

if [[ -z "${RESEND_API_KEY:-}" ]]; then
  echo "send-email: RESEND_API_KEY not set" >&2
  exit 3
fi

FROM="${AGENT_NAME:-assistant}@${DOMAIN:-bordersquirrel.io}"

# ── Send via Resend ──────────────────────────────────────────────────────────
# Body is JSON-escaped via python so newlines/quotes pass through cleanly.
PAYLOAD="$(SUBJECT="$SUBJECT" BODY="$BODY" FROM="$FROM" TO="$ALLOWED_RECIPIENT" \
  python3 -c '
import os, json, sys
sys.stdout.write(json.dumps({
  "from":    os.environ["FROM"],
  "to":      [os.environ["TO"]],
  "subject": os.environ["SUBJECT"],
  "text":    os.environ["BODY"],
}))')"

RESP="$(curl -sS -w '\n__HTTP__:%{http_code}' \
  -X POST 'https://api.resend.com/emails' \
  -H "Authorization: Bearer ${RESEND_API_KEY}" \
  -H 'Content-Type: application/json' \
  -d "$PAYLOAD")"

HTTP_CODE="${RESP##*__HTTP__:}"
BODY_RESP="${RESP%__HTTP__:*}"

if [[ "$HTTP_CODE" != "200" ]]; then
  echo "send-email: Resend rejected the send (HTTP ${HTTP_CODE})" >&2
  echo "$BODY_RESP" >&2
  exit 4
fi

ID="$(printf '%s' "$BODY_RESP" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("id",""))' 2>/dev/null || echo '')"
echo "ok id=${ID} to=${ALLOWED_RECIPIENT} subject=\"${SUBJECT}\""
