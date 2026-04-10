#!/usr/bin/env bash
# scripts/notify-on-failure.sh — wrap a command and send a Telegram alert if it exits non-zero.
#
# Usage:
#   notify-on-failure.sh <job-name> -- <cmd> <args...>
#
# Example (in a launchd plist ProgramArguments):
#   <string>/opt/homebrew/bin/bash</string>
#   <string>${OPENDECLAWED_DIR}/scripts/notify-on-failure.sh</string>
#   <string>news-digest</string>
#   <string>--</string>
#   <string>${OPENDECLAWED_DIR}/scripts/news-digest.sh</string>
#
# Secrets are sourced from ~/.opendeclawed/secrets.env if present. If no
# TELEGRAM_BOT_TOKEN is available, the wrapper logs to stderr and exits
# with the wrapped command's exit code (so launchd still sees the
# failure).
set -uo pipefail

JOB_NAME="${1:?usage: notify-on-failure.sh <job-name> -- <cmd> <args...>}"
shift
if [[ "${1:-}" == "--" ]]; then shift; fi

SECRETS_FILE="${HOME}/.opendeclawed/secrets.env"
if [[ -f "$SECRETS_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$SECRETS_FILE"
  set +a
fi

: "${TELEGRAM_BOT_TOKEN:=}"
: "${TELEGRAM_USER_ID:=}"

START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
OUTPUT_FILE="$(mktemp -t "notify-${JOB_NAME}.XXXXXX")"
trap 'rm -f "$OUTPUT_FILE"' EXIT

"$@" > "$OUTPUT_FILE" 2>&1
RC=$?

if [[ "$RC" -eq 0 ]]; then
  # Pass through the captured output so launchd logs look normal.
  cat "$OUTPUT_FILE"
  exit 0
fi

# Non-zero — try to alert.
END_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TAIL_OUT="$(tail -c 1500 "$OUTPUT_FILE")"

MESSAGE="⚠️ OpenDeclawed job failed
job: ${JOB_NAME}
rc: ${RC}
started: ${START_TS}
ended: ${END_TS}

last output:
${TAIL_OUT}"

if [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_USER_ID" ]]; then
  curl -sf -m 10 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d "chat_id=${TELEGRAM_USER_ID}" \
    --data-urlencode "text=${MESSAGE}" \
    >/dev/null 2>&1 || true
fi

# Always print the captured output so launchd logs still have it.
cat "$OUTPUT_FILE"
exit "$RC"
