#!/usr/bin/env bash
# scripts/resend-inbound-poll.sh — Poll Resend's Receiving Emails API and
# deposit new messages into a maildir that OpenClaw reads.
#
# Design:
#   - Pulls from GET https://api.resend.com/emails/receiving (paginated, cursor = id).
#   - Tracks the most recently ingested email id in a state file.
#   - Fetches each new message via GET /emails/receiving/{id} which returns
#     html, text, headers, plus a signed CloudFront URL to download the raw .eml.
#   - Writes the raw .eml (from download_url) to maildir++ `new/` via atomic
#     rename from `tmp/`. Falls back to a synthesised RFC-822 message built from
#     html/text/headers if the raw download is unavailable.
#   - Uses flock on the state file so concurrent invocations are safe.
#   - Logs to ~/Library/Logs/opendeclawed/resend-inbound-poll.log.
#   - Exit 0 on success (including "no new messages"); non-zero only on transport
#     or config errors so launchd can flag real failures.
#
# Resend rate limit: 5 req/sec per team. A single poll cycle uses at most
# 1 list call + N retrieve calls for N new messages, nowhere near that cap.
# Received emails count against the daily/monthly quota, not a separate meter.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

# ── Paths ─────────────────────────────────────────────────────────────────────
CONFIG_DIR="${HOME}/.opendeclawed"
SECRETS_FILE="${CONFIG_DIR}/secrets.env"
STATE_FILE="${CONFIG_DIR}/resend-inbound-state.txt"
INBOX_DIR="${RESEND_INBOUND_DIR:-${CONFIG_DIR}/inbox}"
TMP_DIR="${INBOX_DIR}/tmp"
NEW_DIR="${INBOX_DIR}/new"
CUR_DIR="${INBOX_DIR}/cur"

LOG_DIR="${HOME}/Library/Logs/opendeclawed"
mkdir -p "$LOG_DIR" "$CONFIG_DIR" "$TMP_DIR" "$NEW_DIR" "$CUR_DIR"

printf "\n${BOLD}=== Resend inbound poll — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets ───────────────────────────────────────────────────────────────────
if [[ ! -f "$SECRETS_FILE" ]]; then
  die "Secrets file not found: ${SECRETS_FILE}"
fi
# shellcheck disable=SC1090
set -a; source "$SECRETS_FILE"; set +a

RESEND_API_KEY="${RESEND_API_KEY:-}"
[[ -n "$RESEND_API_KEY" ]] || die "RESEND_API_KEY missing from ${SECRETS_FILE}"

# ── Concurrency guard ─────────────────────────────────────────────────────────
# mkdir-based lock: portable (macOS ships no flock(1)), atomic, self-cleaning
# via trap. If another poller is running, exit cleanly.
LOCK_DIR="${STATE_FILE}.lock.d"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  # Check for stale lock: if the owning pid is gone, take it over.
  if [[ -f "${LOCK_DIR}/pid" ]] && ! kill -0 "$(cat "${LOCK_DIR}/pid" 2>/dev/null)" 2>/dev/null; then
    warn "Stale lock found (owner dead) — reclaiming"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || { info "Another poll cycle is running — exiting"; exit 0; }
  else
    info "Another poll cycle is running — exiting"
    exit 0
  fi
fi
echo "$$" > "${LOCK_DIR}/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

# ── Cursor ────────────────────────────────────────────────────────────────────
# State file stores the most recent email id we successfully ingested.
# On first run it's empty; we fetch everything currently visible and persist
# the newest id so subsequent runs only pull true deltas.
LAST_ID=""
[[ -f "$STATE_FILE" ]] && LAST_ID="$(tr -d '[:space:]' < "$STATE_FILE" || true)"

API_BASE="https://api.resend.com"
AUTH_HEADER="Authorization: Bearer ${RESEND_API_KEY}"
UA_HEADER="User-Agent: opendeclawed-resend-poll/1.0"

http_get() {
  # $1 = path, writes body to stdout, exits non-zero on HTTP >=400.
  local url="$1"
  local tmp_body tmp_code
  tmp_body="$(mktemp)"
  tmp_code="$(mktemp)"
  if ! curl -sS -o "$tmp_body" -w "%{http_code}" \
      -H "$AUTH_HEADER" -H "$UA_HEADER" \
      "$url" > "$tmp_code"; then
    rm -f "$tmp_body" "$tmp_code"
    return 2
  fi
  local code; code="$(cat "$tmp_code")"
  if [[ "$code" -ge 400 ]]; then
    warn "HTTP ${code} from ${url}"
    cat "$tmp_body" >&2 || true
    rm -f "$tmp_body" "$tmp_code"
    return 1
  fi
  cat "$tmp_body"
  rm -f "$tmp_body" "$tmp_code"
}

# ── Fetch recent received emails ──────────────────────────────────────────────
# The list is ordered newest-first. We walk it until we hit LAST_ID (or the
# bottom), collecting new ids. We do not use `after` because the cursor would
# require us to know the *next* id past our cursor — Resend's `after` excludes
# the cursor id itself, and the list is newest-first, so `after=LAST_ID` would
# return items newer than LAST_ID only if the API supports reverse semantics.
# Walking newest-first until LAST_ID is simpler and safe for our volume.
info "Listing received emails (cursor=${LAST_ID:-<none>})..."
LIST_JSON="$(http_get "${API_BASE}/emails/receiving?limit=100")" || die "List call failed"

# Python parse: emit new ids in chronological (oldest-first) order so the
# maildir timestamps match the actual arrival order. Cursor is passed via env
# rather than shell-string interpolation — the previous implementation used
# `${LAST_ID:+repr('$LAST_ID')}` which expanded to a bare `last_id =` syntax
# error on first runs (empty cursor) and was silenced by `2>/dev/null`,
# leaving every fresh install with a poller that ingested nothing.
NEW_IDS="$(printf '%s' "$LIST_JSON" | LAST_ID="$LAST_ID" python3 -c "
import os, sys, json
last_id = os.environ.get('LAST_ID') or None
data = json.load(sys.stdin).get('data', []) or []
# data is newest-first; collect until we hit last_id
out = []
for item in data:
    if last_id and item.get('id') == last_id:
        break
    out.append(item.get('id'))
# reverse so oldest-first
for i in reversed(out):
    if i:
        print(i)
")"

if [[ -z "$NEW_IDS" ]]; then
  ok "No new messages"
  exit 0
fi

NEW_COUNT="$(printf '%s\n' "$NEW_IDS" | wc -l | tr -d ' ')"
info "Found ${NEW_COUNT} new message(s)"

# ── Per-message ingest ────────────────────────────────────────────────────────
INGESTED=0
NEWEST_ID=""
while IFS= read -r id; do
  [[ -z "$id" ]] && continue
  info "Fetching ${id}..."
  MSG_JSON="$(http_get "${API_BASE}/emails/receiving/${id}")" || { warn "Retrieve failed for ${id}"; continue; }

  # Extract raw download_url if present
  DOWNLOAD_URL="$(printf '%s' "$MSG_JSON" | python3 -c "
import sys, json
d = json.load(sys.stdin)
raw = d.get('raw') or {}
print(raw.get('download_url') or '')
" 2>/dev/null || echo '')"

  # Maildir filename: <epoch>.<pid>_<id>.<host>,S=<size>
  TS="$(date +%s)"
  HOSTNAME_SAFE="$(hostname -s | tr -c 'A-Za-z0-9' '_')"
  TMP_NAME="${TS}.${$}_${id}.${HOSTNAME_SAFE}"
  TMP_PATH="${TMP_DIR}/${TMP_NAME}"

  WROTE=0
  if [[ -n "$DOWNLOAD_URL" ]]; then
    if curl -sfSL -o "$TMP_PATH" "$DOWNLOAD_URL"; then
      WROTE=1
    else
      warn "Raw download failed for ${id}, falling back to synthesised message"
    fi
  fi

  if [[ "$WROTE" -eq 0 ]]; then
    # Fallback: build an RFC-822 message from html/text/headers.
    # Pass the JSON via a temp file rather than stdin — the heredoc below is
    # python's stdin (the program body), and MSG_JSON can be multi-MB which
    # would blow past ARG_MAX if passed via env var. See shellcheck SC2259.
    MSG_IN="$(mktemp "${TMPDIR:-/tmp}/resend-msg.XXXXXX.json")"
    printf '%s' "$MSG_JSON" > "$MSG_IN"
    MSG_IN="$MSG_IN" OUT_PATH="$TMP_PATH" python3 <<'PYEOF'
import os, json, email.message, email.utils
with open(os.environ['MSG_IN']) as f:
    d = json.load(f)
out_path = os.environ['OUT_PATH']
msg = email.message.EmailMessage()
for k, v in (d.get('headers') or {}).items():
    if k.lower() in ('from','to','cc','bcc','subject','date','message-id','reply-to','in-reply-to','references'):
        try:
            msg[k] = v
        except Exception:
            pass
if 'From' not in msg and d.get('from'):
    msg['From'] = d['from']
if 'To' not in msg and d.get('to'):
    msg['To'] = ', '.join(d['to']) if isinstance(d['to'], list) else d['to']
if 'Subject' not in msg and d.get('subject'):
    msg['Subject'] = d['subject']
if 'Date' not in msg:
    msg['Date'] = email.utils.formatdate(localtime=True)
if 'Message-ID' not in msg and d.get('message_id'):
    msg['Message-ID'] = d['message_id']
text = d.get('text') or ''
html = d.get('html') or ''
if html and text:
    msg.set_content(text)
    msg.add_alternative(html, subtype='html')
elif html:
    msg.set_content(html, subtype='html')
else:
    msg.set_content(text)
with open(out_path, 'wb') as f:
    f.write(bytes(msg))
PYEOF
    rm -f "$MSG_IN"
  fi

  # Compute size, rename to maildir naming spec: filename:2,
  SIZE="$(stat -f '%z' "$TMP_PATH" 2>/dev/null || stat -c '%s' "$TMP_PATH")"
  FINAL_NAME="${TMP_NAME},S=${SIZE}"
  # Maildir++ info suffix: `:2,` = experimental info; empty flags = unread.
  FINAL_PATH="${NEW_DIR}/${FINAL_NAME}:2,"
  mv "$TMP_PATH" "$FINAL_PATH"
  ok "Ingested ${id} -> ${FINAL_NAME}"
  INGESTED=$((INGESTED + 1))
  NEWEST_ID="$id"
done <<< "$NEW_IDS"

# ── Persist cursor ────────────────────────────────────────────────────────────
if [[ -n "$NEWEST_ID" ]]; then
  printf '%s\n' "$NEWEST_ID" > "$STATE_FILE"
  ok "Cursor advanced to ${NEWEST_ID}"
fi

printf "\n${GREEN}${BOLD}Poll complete: ${INGESTED} ingested of ${NEW_COUNT} new.${RESET}\n\n"
