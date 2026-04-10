#!/usr/bin/env bash
# scripts/trigger-task.sh — Post a task to the local OpenClaw gateway.
#
# Usage: trigger-task.sh "Your task description here"
#        trigger-task.sh --wait "Task that takes a while"
#
# Options:
#   --wait   Poll for completion and print result (default: fire-and-forget)
#   --json   Output raw JSON response instead of just the message
#
# Used by launchd plists (calendar-summary, news-digest) and manually.
# The gateway must be running at http://127.0.0.1:18789.
set -euo pipefail

GATEWAY_URL="http://127.0.0.1:18789"
WAIT=false
JSON_OUT=false
TASK=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wait) WAIT=true; shift ;;
    --json) JSON_OUT=true; shift ;;
    --) shift; TASK="$*"; break ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *)  TASK="$*"; break ;;
  esac
done

[[ -z "$TASK" ]] && { echo "Usage: trigger-task.sh [--wait] [--json] \"task description\"" >&2; exit 1; }

# Load token from ~/.opendeclawed/secrets.env
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ ! -f "$SECRETS_FILE" ]]; then
  echo "ERROR: Secrets file not found at ${SECRETS_FILE}. Run the wizard first." >&2
  exit 1
fi
set -a; source "$SECRETS_FILE"; set +a
TOKEN="${OPENCLAW_GATEWAY_TOKEN:-}"
if [[ -z "$TOKEN" ]]; then
  echo "ERROR: OPENCLAW_GATEWAY_TOKEN not set in ${SECRETS_FILE}. Is the stack running?" >&2
  exit 1
fi

# Check gateway is up (retry up to 3 times with 10s backoff for launchd resilience)
GATEWAY_UP=false
for attempt in 1 2 3; do
  if curl -sf --max-time 5 "${GATEWAY_URL}/healthz" &>/dev/null; then
    GATEWAY_UP=true
    break
  fi
  if [[ $attempt -lt 3 ]]; then
    echo "WARN: Gateway not responding (attempt ${attempt}/3) — retrying in 10s..." >&2
    sleep 10
  fi
done
if [[ "$GATEWAY_UP" != "true" ]]; then
  echo "ERROR: OpenClaw gateway not responding at ${GATEWAY_URL} after 3 attempts" >&2
  exit 1
fi

# Post the task
PAYLOAD="$(printf '{"task": %s, "channel": "telegram"}' "$(echo "$TASK" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().rstrip()))')")"

RESPONSE="$(curl -sf --max-time 30 \
  -X POST "${GATEWAY_URL}/api/sessions" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD")"

SESSION_ID="$(echo "$RESPONSE" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("id",""))' 2>/dev/null || true)"

if [[ -z "$SESSION_ID" ]]; then
  echo "ERROR: No session ID in response: $RESPONSE" >&2
  exit 1
fi

if [[ "$WAIT" == "false" ]]; then
  echo "Task posted. Session: ${SESSION_ID}"
  exit 0
fi

# Poll for completion (max 5 minutes)
DEADLINE=$(( $(date +%s) + 300 ))
while true; do
  STATUS_RESP="$(curl -sf --max-time 10 \
    "${GATEWAY_URL}/api/sessions/${SESSION_ID}" \
    -H "Authorization: Bearer ${TOKEN}" || echo '{}')"
  STATUS="$(echo "$STATUS_RESP" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("status",""))' 2>/dev/null || true)"

  case "$STATUS" in
    complete|done|finished)
      if [[ "$JSON_OUT" == "true" ]]; then
        echo "$STATUS_RESP"
      else
        echo "$STATUS_RESP" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("result") or d.get("message",""))'
      fi
      exit 0 ;;
    error|failed)
      echo "ERROR: Task failed. Response: $STATUS_RESP" >&2
      exit 1 ;;
  esac

  if [[ $(date +%s) -ge $DEADLINE ]]; then
    echo "TIMEOUT: Task still running after 5 minutes. Session: ${SESSION_ID}" >&2
    exit 1
  fi
  sleep 5
done
