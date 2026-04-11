#!/usr/bin/env bash
# scripts/blog-admin-show.sh — Telegram the Ghost blog admin credentials
# to the owner's configured TELEGRAM_USER_ID.
#
# Reads the already-generated owner password + admin API key from
# ~/.opendeclawed/secrets.env (both are written during ghost-setup.sh).
# This script NEVER regenerates, rotates, or modifies anything — it is
# a pure read-and-deliver convenience for operators who need the login
# details and don't want to grep the secrets file by hand.
#
# Usage:
#   scripts/blog-admin-show.sh             # send to Telegram
#   scripts/blog-admin-show.sh --stdout    # print to stdout instead (no Telegram)
#   scripts/blog-admin-show.sh --both      # send to Telegram AND print to stdout
#
# Exit codes:
#   0  delivered (or printed) successfully
#   1  preconditions missing (secrets.env, creds)
#   2  Telegram delivery failed
#
# Security model:
#   - The credentials already live in ~/.opendeclawed/secrets.env (mode 0600)
#     on a FileVault-encrypted host. Telegraming them to the owner's bot
#     DM does not change their exposure materially: the bot is allow-listed
#     to a single numeric user id, and the message travels over TLS to
#     Telegram's servers. Do NOT use this on shared / group chats.
#   - The script deliberately does NOT log the password or API key to
#     stderr / any file. The only log output is the delivery status.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="${HOME}/.opendeclawed"
SECRETS_FILE="${CONF_DIR}/secrets.env"
ENV_FILE="${CONF_DIR}/.env"

MODE="telegram"
case "${1:-}" in
  --stdout) MODE="stdout" ;;
  --both)   MODE="both" ;;
  "")       ;;
  *) echo "usage: $0 [--stdout|--both]" >&2; exit 1 ;;
esac

[[ -f "$SECRETS_FILE" ]] || { echo "FATAL: ${SECRETS_FILE} not found — run wizard first." >&2; exit 1; }
[[ -f "$ENV_FILE"     ]] || { echo "FATAL: ${ENV_FILE} not found — run wizard first." >&2; exit 1; }

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
# shellcheck disable=SC1090
source "$SECRETS_FILE"
set +a

: "${AGENT_NAME:?AGENT_NAME not set in .env}"
: "${DOMAIN:?DOMAIN not set in .env}"
: "${GHOST_URL:?GHOST_URL not set in secrets.env — blog is not configured}"
: "${GHOST_OWNER_PASSWORD:?GHOST_OWNER_PASSWORD not set — ghost-setup.sh has not run successfully}"

OWNER_EMAIL="${AGENT_NAME}@${DOMAIN}"
ADMIN_URL="${GHOST_URL%/}/ghost"

# Heredoc — the only place this content is materialised. No tee, no logging.
MESSAGE=$(cat <<EOF
🔐 Ghost blog admin credentials

URL:      ${ADMIN_URL}
Username: ${OWNER_EMAIL}
Password: ${GHOST_OWNER_PASSWORD}

These are stored in ~/.opendeclawed/secrets.env (mode 0600) and can be
re-sent with scripts/blog-admin-show.sh at any time.
EOF
)

if [[ "$MODE" == "stdout" || "$MODE" == "both" ]]; then
  printf '%s\n' "$MESSAGE"
fi

if [[ "$MODE" == "telegram" || "$MODE" == "both" ]]; then
  : "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN not set in secrets.env — cannot deliver via Telegram}"
  : "${TELEGRAM_USER_ID:?TELEGRAM_USER_ID not set in secrets.env — cannot deliver via Telegram}"
  if curl -sf -m 10 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
       -d "chat_id=${TELEGRAM_USER_ID}" \
       --data-urlencode "text=${MESSAGE}" \
       >/dev/null; then
    echo "Delivered to Telegram user ${TELEGRAM_USER_ID}."
  else
    echo "FATAL: Telegram send failed." >&2
    exit 2
  fi
fi
