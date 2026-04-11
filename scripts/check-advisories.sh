#!/usr/bin/env bash
# scripts/check-advisories.sh — Advisory RSS poller.
# Fetches immediate-alert-tier advisory feeds, detects new items since last run,
# sends Telegram alerts directly (not via OpenClaw) for speed and reliability.
# Runs every 30 minutes via launchd. Exit 0 always — individual feed errors are
# logged and skipped so a bad feed never blocks the others.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

# ── Logging ───────────────────────────────────────────────────────────────────
# OPENDECLAWED_LOG_DIR and OPENDECLAWED_STATE_DIR are honoured so this script
# can run from inside the gateway container (via openclaw cron + exec tool)
# where $HOME is /home/node and the host's ~/.opendeclawed/ is bind-mounted
# at /home/node/.openclaw. See docker-compose.yml + CLAUDE.md § Scheduled work.
LOG_DIR="${OPENDECLAWED_LOG_DIR:-${HOME}/Library/Logs/opendeclawed}"
LOG_FILE="${LOG_DIR}/advisory-check.log"
mkdir -p "$LOG_DIR"

# Rotate if >5MB (5242880 bytes)
if [[ -f "$LOG_FILE" ]] && [[ "$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi

# NOTE: No tee here — launchd already redirects stdout/stderr to $LOG_FILE
# via StandardOutPath/StandardErrorPath in the plist. Adding tee would
# double-write every line.

printf "\n${BOLD}=== Advisory Check — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets from ~/.opendeclawed/secrets.env ──────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

[[ -n "${TELEGRAM_BOT_TOKEN:-}" ]] || die "TELEGRAM_BOT_TOKEN not set in ${SECRETS_FILE}"
# For DMs chat_id == user_id; accept either name so old installs keep working.
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-${TELEGRAM_USER_ID:-}}"
[[ -n "$TELEGRAM_CHAT_ID" ]] || die "TELEGRAM_CHAT_ID (or TELEGRAM_USER_ID) not set in ${SECRETS_FILE}"

# ── State ─────────────────────────────────────────────────────────────────────
STATE_DIR="${OPENDECLAWED_STATE_DIR:-${HOME}/.opendeclawed}"
STATE_FILE="${STATE_DIR}/advisory-seen.txt"
mkdir -p "$STATE_DIR"

# Validate state file — recreate if corrupt
if [[ -f "$STATE_FILE" ]]; then
  if ! python3 -c "
import sys
with open(sys.argv[1], 'r', encoding='utf-8', errors='strict') as fh:
    fh.read()
" "$STATE_FILE" 2>/dev/null; then
    warn "State file corrupt — recreating: ${STATE_FILE}"
    rm -f "$STATE_FILE"
  fi
fi

touch "$STATE_FILE"

# First-run: state file empty → seed without alerting
FIRST_RUN=0
if [[ ! -s "$STATE_FILE" ]]; then
  FIRST_RUN=1
  info "First run detected — seeding state file. No alerts this run."
fi

# ── Temp files (cleaned up on exit) ──────────────────────────────────────────
TMP_NEW="$(mktemp /tmp/advisory-new.XXXXXX.json)"
TMP_SEEN="$(mktemp /tmp/advisory-seen-add.XXXXXX.txt)"
cleanup() { rm -f "$TMP_NEW" "$TMP_SEEN"; }
trap cleanup EXIT

# ── Fetch + parse feeds ───────────────────────────────────────────────────────
info "Fetching advisory feeds..."

python3 - "$STATE_FILE" "$TMP_NEW" "$TMP_SEEN" "$FIRST_RUN" <<'PYEOF'
import sys
import json
import urllib.request
import xml.etree.ElementTree as ET
import datetime

state_file     = sys.argv[1]
new_items_file = sys.argv[2]
additions_file = sys.argv[3]
first_run      = sys.argv[4] == "1"

FEEDS = {
    # ASD ACSC feeds removed 2026-04-10: cyber.gov.au consistently times out
    # from non-AU IPs (geo-blocking or aggressive rate limiting). Produces
    # nothing but noisy timeout warnings every 30 minutes.
    # Was: "ASD ACSC Alerts/Advisories/Threats" → https://www.cyber.gov.au/rss/{alerts,advisories,threats}
    "CISA Bulletins":     "https://www.cisa.gov/cybersecurity-advisories/bulletins.xml",
    "MS-ISAC Advisories": "https://www.cisecurity.org/feed/advisories",
    "Have I Been Pwned":  "https://haveibeenpwned.com/feed/breaches/",
}

NS_ATOM = "http://www.w3.org/2005/Atom"

DATE_FORMATS = [
    "%a, %d %b %Y %H:%M:%S %z",
    "%a, %d %b %Y %H:%M:%S GMT",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S.%f%z",
    "%Y-%m-%dT%H:%M:%S",
]

CUTOFF = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=72)

def parse_date(s):
    if not s:
        return None
    s = s.strip().replace(" GMT", " +0000")
    for fmt in DATE_FORMATS:
        try:
            dt = datetime.datetime.strptime(s, fmt)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=datetime.timezone.utc)
            return dt
        except ValueError:
            continue
    return None

def fetch(url):
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "OpenDeclawed-AdvisoryBot/1.0 (+https://github.com/opendeclawed)"},
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        return resp.read()

# Load known GUIDs
with open(state_file, "r", encoding="utf-8") as fh:
    seen = set(line.strip() for line in fh if line.strip())

new_items  = []
all_guids  = []  # everything we encountered this run (within age window) → add to seen

for source, url in FEEDS.items():
    try:
        raw  = fetch(url)
        root = ET.fromstring(raw)
        tag  = root.tag

        # Detect Atom vs RSS
        if "feed" in tag.lower() or NS_ATOM in tag:
            # Atom feed
            ns = {"a": NS_ATOM}
            entries = root.findall("a:entry", ns) or root.findall("entry")
            for entry in entries:
                title_el = (entry.find("a:title", ns) or entry.find("title"))
                title    = (title_el.text or "").strip() or "(no title)"

                id_el   = entry.find("a:id", ns) or entry.find("id")
                link_el = entry.find("a:link", ns) or entry.find("link")

                if id_el is not None and id_el.text:
                    guid = id_el.text.strip()
                elif link_el is not None:
                    guid = (link_el.get("href") or "").strip()
                else:
                    continue

                link = guid
                if link_el is not None:
                    link = (link_el.get("href") or guid).strip()

                date_el  = (entry.find("a:updated", ns) or entry.find("updated")
                         or entry.find("a:published", ns) or entry.find("published"))
                pub_date = parse_date(date_el.text if date_el is not None else None)

                # Age gate
                if pub_date and pub_date < CUTOFF:
                    continue

                all_guids.append(guid)

                if guid not in seen and not first_run:
                    new_items.append({
                        "source": source,
                        "title":  title,
                        "link":   link,
                        "date":   pub_date.strftime("%Y-%m-%d %H:%M UTC") if pub_date else "unknown",
                    })
        else:
            # RSS 2.0
            channel = root.find("channel") or root
            for item in channel.findall("item"):
                title_el = item.find("title")
                title    = (title_el.text or "").strip() if title_el is not None else "(no title)"

                guid_el = item.find("guid")
                link_el = item.find("link")

                if guid_el is not None and guid_el.text:
                    guid = guid_el.text.strip()
                elif link_el is not None and link_el.text:
                    guid = link_el.text.strip()
                else:
                    continue

                link = (link_el.text or guid).strip() if link_el is not None else guid

                date_el  = item.find("pubDate")
                pub_date = parse_date(date_el.text if date_el is not None else None)

                if pub_date and pub_date < CUTOFF:
                    continue

                all_guids.append(guid)

                if guid not in seen and not first_run:
                    new_items.append({
                        "source": source,
                        "title":  title,
                        "link":   link,
                        "date":   pub_date.strftime("%Y-%m-%d %H:%M UTC") if pub_date else "unknown",
                    })

        new_count = sum(1 for i in new_items if i.get("source") == source)
        print(f"  FEED [{source}]: ok, {new_count} new item(s)")

    except Exception as exc:
        print(f"  WARN [{source}]: {exc}", file=sys.stderr)
        continue

# Write new alerts
with open(new_items_file, "w", encoding="utf-8") as fh:
    json.dump(new_items, fh, ensure_ascii=False)

# Write new GUIDs to append to state file
with open(additions_file, "w", encoding="utf-8") as fh:
    for guid in all_guids:
        if guid not in seen:
            fh.write(guid + "\n")

PYEOF

# ── Update state file ─────────────────────────────────────────────────────────
if [[ -s "$TMP_SEEN" ]]; then
  cat "$TMP_SEEN" >> "$STATE_FILE"
  sort -u "$STATE_FILE" -o "$STATE_FILE"
fi

# ── First run: done (no alerts) ───────────────────────────────────────────────
if [[ "$FIRST_RUN" -eq 1 ]]; then
  ok "State file seeded. Alerts will fire on next run."
  exit 0
fi

# ── Send Telegram alerts ──────────────────────────────────────────────────────
ALERT_COUNT="$(python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    print(len(json.load(f)))
" "$TMP_NEW" 2>/dev/null || echo 0)"

if [[ "$ALERT_COUNT" -eq 0 ]]; then
  ok "No new advisories found."
  exit 0
fi

info "Sending ${ALERT_COUNT} Telegram alert(s)..."

# ── Prompt injection pre-filter ───────────────────────────────────────────────
# Advisory feed titles/links go directly to your Telegram. Screen them first.
GUARD_SCRIPT="${OPENDECLAWED_DIR}/scripts/guard.py"
if [[ -f "$GUARD_SCRIPT" ]]; then
  GUARD_TEXT="$(python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    items = json.load(f)
print('\n'.join(f\"{i.get('title','')} {i.get('link','')}\" for i in items))
" "$TMP_NEW" 2>/dev/null || true)"

  if [[ -n "$GUARD_TEXT" ]]; then
    GUARD_RC=0
    echo "$GUARD_TEXT" | python3 "$GUARD_SCRIPT" --source "advisory feed items" || GUARD_RC=$?
    if [[ $GUARD_RC -eq 1 ]]; then
      warn "Prompt injection detected in advisory feed — suppressing all alerts this cycle"
      warn "Check ${LOG_FILE} for details."
      exit 0  # Don't die — launchd should not retry an injection event
    elif [[ $GUARD_RC -eq 2 ]]; then
      warn "guard.py unavailable — proceeding without injection screening"
    else
      ok "Advisory content passed injection guard"
    fi
  fi
fi

python3 - "$TMP_NEW" "$TELEGRAM_BOT_TOKEN" "$TELEGRAM_CHAT_ID" <<'PYEOF'
import sys
import json
import re
import urllib.request
import urllib.parse

new_items_file = sys.argv[1]
bot_token      = sys.argv[2]
chat_id        = sys.argv[3]

with open(new_items_file, "r", encoding="utf-8") as fh:
    items = json.load(fh)

# MarkdownV2 special chars that must be escaped outside code/pre blocks
_SPECIAL = r"\_*[]()~`>#+-=|{}.!"

def mdv2(text):
    """Escape text for Telegram MarkdownV2."""
    return re.sub(r"([" + re.escape(_SPECIAL) + r"])", r"\\\1", str(text))

def send(token, chat_id, text):
    url     = f"https://api.telegram.org/bot{token}/sendMessage"
    payload = urllib.parse.urlencode({
        "chat_id":                  chat_id,
        "text":                     text,
        "parse_mode":               "MarkdownV2",
        "disable_web_page_preview": "true",
    }).encode("utf-8")
    req = urllib.request.Request(url, data=payload, method="POST")
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read())

sent   = 0
errors = 0

for item in items:
    msg = (
        "🚨 *New Advisory*\n\n"
        f"*{mdv2(item['source'])}*\n"
        f"{mdv2(item['title'])}\n\n"
        f"🔗 {mdv2(item['link'])}"
    )
    try:
        send(bot_token, chat_id, msg)
        print(f"  SENT: [{item['source']}] {item['title'][:80]}")
        sent += 1
    except Exception as exc:
        print(f"  ERROR: Telegram send failed for [{item['source']}]: {exc}", file=sys.stderr)
        errors += 1

print(f"  Alerts sent: {sent}, errors: {errors}")
PYEOF

printf "\n${GREEN}${BOLD}Advisory check complete. ${ALERT_COUNT} alert(s) dispatched.${RESET}\n\n"
