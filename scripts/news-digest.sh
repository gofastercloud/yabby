#!/usr/bin/env bash
# scripts/news-digest.sh — Daily infosec news digest via OpenClaw.
# Fetches digest-tier RSS feeds (last 24h), builds a structured prompt,
# POSTs to the OpenClaw sessions API, and waits for the agent to send via Telegram.
# Runs daily via launchd (recommended: 08:00 AEDT / 22:00 UTC).
# Exit 1 on OpenClaw unreachable — launchd will retry tomorrow.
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
LOG_DIR="${HOME}/Library/Logs/opendeclawed"
LOG_FILE="${LOG_DIR}/news-digest.log"
mkdir -p "$LOG_DIR"

# Rotate if >5MB
if [[ -f "$LOG_FILE" ]] && [[ "$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi

exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== News Digest — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets from ~/.opendeclawed/secrets.env ──────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a

[[ -n "${OPENCLAW_GATEWAY_TOKEN:-}" ]] || die "OPENCLAW_GATEWAY_TOKEN not set in ${SECRETS_FILE}"

OPENCLAW_API="http://127.0.0.1:18789"

# ── Pre-flight: OpenClaw reachable? (retry up to 3 times with 10s backoff) ────
info "Checking OpenClaw API..."
GATEWAY_UP=false
for attempt in 1 2 3; do
  if curl -sf --max-time 5 "${OPENCLAW_API}/api/sessions" \
      -H "Authorization: Bearer ${OPENCLAW_GATEWAY_TOKEN}" \
      -o /dev/null 2>/dev/null; then
    GATEWAY_UP=true
    break
  fi
  if [[ $attempt -lt 3 ]]; then
    warn "OpenClaw API not responding (attempt ${attempt}/3) — retrying in 10s..."
    sleep 10
  fi
done
if [[ "$GATEWAY_UP" != "true" ]]; then
  die "OpenClaw API unreachable at ${OPENCLAW_API} after 3 attempts — aborting"
fi
ok "OpenClaw API responding"

# ── Temp files ────────────────────────────────────────────────────────────────
TMP_PROMPT="$(mktemp /tmp/news-digest-prompt.XXXXXX.txt)"
TMP_STATS="$(mktemp /tmp/news-digest-stats.XXXXXX.json)"
FEED_CACHE_DIR="${HOME}/.opendeclawed/feed-cache"
mkdir -p "$FEED_CACHE_DIR"
cleanup() { rm -f "$TMP_PROMPT" "$TMP_STATS"; }
trap cleanup EXIT

# ── Fetch feeds + build prompt ────────────────────────────────────────────────
info "Fetching digest feeds..."

python3 - "$TMP_PROMPT" "$TMP_STATS" "$FEED_CACHE_DIR" <<'PYEOF'
import sys
import json
import re
import unicodedata
import urllib.request
import xml.etree.ElementTree as ET
import datetime

prompt_file     = sys.argv[1]
stats_file      = sys.argv[2]
feed_cache_dir  = sys.argv[3]

FEEDS = [
    # (source_name, url)
    ("Troy Hunt",                  "https://feeds.feedburner.com/TroyHunt"),
    ("tl;dr sec",                  "https://rss.beehiiv.com/feeds/xgTKUmMmUm.xml"),
    ("Schneier on Security",       "https://www.schneier.com/feed/"),
    ("Dark Reading",               "https://www.darkreading.com/rss.xml"),
    ("Krebs on Security",          "https://krebsonsecurity.com/feed/"),
    ("SecurityWeek",               "https://feeds.feedburner.com/securityweek"),
    ("BleepingComputer",           "https://www.bleepingcomputer.com/feed/"),
    ("AU Cyber Security Magazine", "https://australiancybersecuritymagazine.com.au/feed/"),
    ("Risky Business",             "https://risky.biz/feeds/risky-business/"),
    ("The Register Security",      "https://www.theregister.com/security/headlines.atom"),
    ("NCSC UK",                    "https://www.ncsc.gov.uk/api/1/services/v1/all-rss-feed.xml"),
    ("AWS Security Blog",          "https://aws.amazon.com/blogs/security/feed/"),
    ("Sophos Threat Research",     "https://news.sophos.com/en-us/category/threat-research/feed/"),
    ("Wiz Blog",                   "https://www.wiz.io/blog/rss.xml"),
    ("SANS ISC",                   "https://isc.sans.edu/rssfeed_full.xml"),
    ("r/netsec",                   "https://reddit.com/r/netsec/hot.rss"),
]

NS_ATOM = "http://www.w3.org/2005/Atom"

DATE_FORMATS = [
    "%a, %d %b %Y %H:%M:%S %z",
    "%a, %d %b %Y %H:%M:%S GMT",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S.%f%z",
    "%Y-%m-%dT%H:%M:%S",
]

CUTOFF   = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=24)
MAX_ITEMS_PER_FEED = 5

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/124.0.0.0 Safari/537.36 "
    "OpenDeclawed-DigestBot/1.0"
)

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
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=10) as resp:
        return resp.read()

def sanitise(text):
    """Strip control chars, ensure valid UTF-8, normalise unicode."""
    if not text:
        return ""
    # Normalise to NFC
    text = unicodedata.normalize("NFC", str(text))
    # Remove ASCII control chars (except tab/newline/CR)
    text = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", text)
    return text.strip()

def write_feed_cache(cache_dir, articles):
    """
    Write articles to the daily feed cache (~/.opendeclawed/feed-cache/YYYY-MM-DD.json).
    Merges with any existing entries for today (dedup by URL).
    Purges cache files older than 90 days.
    articles: list of dicts with keys source, title, url, published (datetime or None).
    """
    import os
    os.makedirs(cache_dir, exist_ok=True)

    today_str = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    cache_file = os.path.join(cache_dir, f"{today_str}.json")

    # Load existing entries for today
    existing = {}
    if os.path.exists(cache_file):
        try:
            with open(cache_file, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            for art in data.get("articles", []):
                if art.get("url"):
                    existing[art["url"]] = art
        except Exception:
            # Corrupt cache file — start fresh for today
            existing = {}

    # Merge new articles (new entries win on conflict)
    for art in articles:
        url = art.get("url", "")
        if not url:
            continue
        pub_dt = art.get("_pub_date")  # datetime object, may be None
        existing[url] = {
            "source":    art.get("source", ""),
            "title":     art.get("title", ""),
            "url":       url,
            "published": pub_dt.isoformat() if pub_dt else "",
            "summary":   "",
        }

    merged = sorted(existing.values(), key=lambda x: x.get("published", ""), reverse=True)

    cache_data = {"date": today_str, "articles": merged}
    with open(cache_file, "w", encoding="utf-8") as fh:
        json.dump(cache_data, fh, ensure_ascii=False, indent=2)

    print(f"  Feed cache: wrote {len(merged)} article(s) to {cache_file}")

    # Purge files older than 90 days
    cutoff_date = (
        datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=90)
    ).strftime("%Y-%m-%d")
    purged = 0
    for fname in os.listdir(cache_dir):
        if fname.endswith(".json") and fname < cutoff_date + ".json":
            try:
                os.remove(os.path.join(cache_dir, fname))
                purged += 1
            except OSError:
                pass
    if purged:
        print(f"  Feed cache: purged {purged} file(s) older than 90 days")

all_articles = []  # list of {"source", "title", "url", "date"}
feed_successes = 0
feed_failures  = 0
feed_stats     = {}

for source, url in FEEDS:
    try:
        raw  = fetch(url)
        root = ET.fromstring(raw)
        tag  = root.tag
        items_this_feed = []

        if "feed" in tag.lower() or NS_ATOM in tag:
            # Atom
            ns      = {"a": NS_ATOM}
            entries = root.findall("a:entry", ns) or root.findall("entry")
            for entry in entries:
                title_el = entry.find("a:title", ns) or entry.find("title")
                title    = sanitise(title_el.text if title_el is not None else "")

                link_el  = entry.find("a:link", ns) or entry.find("link")
                link     = ""
                if link_el is not None:
                    link = (link_el.get("href") or link_el.text or "").strip()

                date_el  = (entry.find("a:updated", ns) or entry.find("updated")
                         or entry.find("a:published", ns) or entry.find("published"))
                pub_date = parse_date(date_el.text if date_el is not None else None)

                if pub_date and pub_date < CUTOFF:
                    continue
                if not title or not link:
                    continue

                items_this_feed.append({"date": pub_date, "title": title, "url": link})
        else:
            # RSS 2.0
            channel = root.find("channel") or root
            for item in channel.findall("item"):
                title_el = item.find("title")
                title    = sanitise(title_el.text if title_el is not None else "")

                link_el  = item.find("link")
                link     = sanitise(link_el.text if link_el is not None else "")

                date_el  = item.find("pubDate")
                pub_date = parse_date(date_el.text if date_el is not None else None)

                if pub_date and pub_date < CUTOFF:
                    continue
                if not title or not link:
                    continue

                items_this_feed.append({"date": pub_date, "title": title, "url": link})

        if not items_this_feed:
            feed_stats[source] = {"items": 0, "error": None}
            continue

        # Sort newest-first, take top N
        items_this_feed.sort(
            key=lambda x: x["date"] or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc),
            reverse=True,
        )
        items_this_feed = items_this_feed[:MAX_ITEMS_PER_FEED]

        for item in items_this_feed:
            all_articles.append({
                "source":    source,
                "title":     item["title"],
                "url":       item["url"],
                "_pub_date": item["date"],  # datetime object; stripped before JSON serialise
            })

        feed_stats[source]  = {"items": len(items_this_feed), "error": None}
        feed_successes     += 1

    except Exception as exc:
        feed_stats[source] = {"items": 0, "error": str(exc)}
        feed_failures     += 1
        print(f"  WARN [{source}]: {exc}", file=sys.stderr)
        continue

# Write stats
with open(stats_file, "w", encoding="utf-8") as fh:
    json.dump(
        {
            "successes": feed_successes,
            "failures":  feed_failures,
            "articles":  len(all_articles),
            "feeds":     feed_stats,
        },
        fh,
        ensure_ascii=False,
    )

if not all_articles:
    print("  No articles found in last 24h across any feed.", file=sys.stderr)
    sys.exit(0)

# ── Write feed cache ──────────────────────────────────────────────────────────
try:
    write_feed_cache(feed_cache_dir, all_articles)
except Exception as exc:
    print(f"  WARN: feed cache write failed: {exc}", file=sys.stderr)

# Print per-feed summary
for source, stat in feed_stats.items():
    if stat["error"]:
        print(f"  FEED [{source}]: ERROR — {stat['error']}")
    elif stat["items"] == 0:
        print(f"  FEED [{source}]: no items in last 24h — skipped")
    else:
        print(f"  FEED [{source}]: {stat['items']} item(s)")

# Strip internal-only fields before building the prompt
for art in all_articles:
    art.pop("_pub_date", None)

# ── Build prompt ──────────────────────────────────────────────────────────────
today_sydney = datetime.datetime.now(
    datetime.timezone(datetime.timedelta(hours=10))  # AEST; close enough for digest label
).strftime("%A %-d %B %Y")

articles_block = "\n".join(
    f"{art['source']}: {art['title']} — {art['url']}"
    for art in all_articles
)

prompt = f"""You are generating a daily infosec and tech news digest. Below are today's articles from curated sources.

Synthesise these into a structured digest with the following format:

## 🔒 Daily Security Digest — {today_sydney} (Sydney)

### 🚨 Critical / High Priority
[Items that are breaking news, critical vulnerabilities, major breaches, or require immediate awareness]

### 📰 Key Stories
[Important but non-urgent stories — notable research, significant industry news, threat landscape updates]

### 🔬 Research & Deep Dives
[Technical research, blog posts, in-depth analysis worth reading later]

### 🌏 Australia / APAC Focus
[Any items specifically relevant to Australia, NZ, or APAC]

### 📊 Vendor / Product News
[AWS, cloud security, vendor announcements]

For each item include: source name, article title (as a link if sending via Telegram), and a 1-2 sentence summary.
Omit items that are: pure marketing, job listings, event announcements with no security content.
Keep the digest scannable. Prefer quality over completeness.

---
TODAY'S ARTICLES:

{articles_block}
"""

# Sanitise final prompt: strip control chars, ensure clean UTF-8
prompt = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", prompt)
prompt = unicodedata.normalize("NFC", prompt)

with open(prompt_file, "w", encoding="utf-8") as fh:
    fh.write(prompt)

print(f"  Prompt built: {len(all_articles)} articles from {feed_successes} feeds")
PYEOF

# ── Check stats ───────────────────────────────────────────────────────────────
FEED_SUCCESSES="$(python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d['successes'])
" "$TMP_STATS" 2>/dev/null || echo 0)"

ARTICLE_COUNT="$(python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d['articles'])
" "$TMP_STATS" 2>/dev/null || echo 0)"

info "Feeds: ${FEED_SUCCESSES} succeeded, articles collected: ${ARTICLE_COUNT}"

if [[ "$FEED_SUCCESSES" -lt 3 ]]; then
  die "Only ${FEED_SUCCESSES} feed(s) succeeded (minimum 3 required) — check network connectivity"
fi

if [[ "$ARTICLE_COUNT" -eq 0 ]]; then
  die "No articles found in the last 24 hours — something is wrong"
fi

if [[ ! -s "$TMP_PROMPT" ]]; then
  die "Prompt file is empty — aborting"
fi

# ── Prompt injection pre-filter ───────────────────────────────────────────────
# Screen the article content (from 16 external RSS feeds) for injection payloads
# before it reaches the agent. guard.py uses ProtectAI's DeBERTa-v3-base
# prompt-injection-v2 (ungated, Apache 2.0, ~30-50ms CPU per check on M4 Pro).
# Exit 1 (injection detected) → abort. Exit 2 (model unavailable) → warn + continue.
GUARD_SCRIPT="${OPENDECLAWED_DIR}/scripts/guard.py"
if [[ -f "$GUARD_SCRIPT" ]]; then
  info "Running prompt injection guard on feed content..."
  GUARD_RC=0
  python3 "$GUARD_SCRIPT" --source "news-digest feed content" < "$TMP_PROMPT" || GUARD_RC=$?
  if [[ $GUARD_RC -eq 1 ]]; then
    warn "Prompt injection detected in feed content — aborting digest to prevent agent manipulation"
    warn "Check ${LOG_FILE} for details. Remove the flagged item from feeds and re-run."
    exit 1
  elif [[ $GUARD_RC -eq 2 ]]; then
    warn "guard.py unavailable (model not installed?) — proceeding without injection screening"
    warn "Install: uv pip install transformers torch"
  else
    ok "Feed content passed injection guard"
  fi
else
  warn "guard.py not found — skipping injection screening"
fi

# ── POST to OpenClaw ──────────────────────────────────────────────────────────
info "Submitting digest task to OpenClaw..."

PROMPT_TEXT="$(cat "$TMP_PROMPT")"

SESSION_RESPONSE="$(curl -sf --max-time 30 \
  -X POST "${OPENCLAW_API}/api/sessions" \
  -H "Authorization: Bearer ${OPENCLAW_GATEWAY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$(python3 -c "
import json, sys
task = sys.stdin.read()
print(json.dumps({'task': task, 'channel': 'telegram'}))
" <<< "$PROMPT_TEXT")" \
  2>/dev/null)" || die "Failed to POST to OpenClaw sessions API"

SESSION_ID="$(python3 -c "
import json, sys
d = json.loads(sys.argv[1])
print(d.get('id') or d.get('session_id') or '')
" "$SESSION_RESPONSE" 2>/dev/null || true)"

if [[ -z "$SESSION_ID" ]]; then
  warn "Could not extract session ID from response: ${SESSION_RESPONSE}"
  die "OpenClaw API returned unexpected response"
fi

ok "Session created: ${SESSION_ID}"

# ── Poll for completion ───────────────────────────────────────────────────────
info "Waiting for OpenClaw to complete (up to 300s)..."

POLL_MAX=300
POLL_INTERVAL=5
ELAPSED=0
FINAL_STATUS=""

while [[ $ELAPSED -lt $POLL_MAX ]]; do
  STATUS_RESPONSE="$(curl -sf --max-time 10 \
    "${OPENCLAW_API}/api/sessions/${SESSION_ID}" \
    -H "Authorization: Bearer ${OPENCLAW_GATEWAY_TOKEN}" \
    2>/dev/null || true)"

  if [[ -z "$STATUS_RESPONSE" ]]; then
    warn "Poll attempt returned empty response (${ELAPSED}s elapsed) — retrying"
    sleep "$POLL_INTERVAL"
    ELAPSED=$(( ELAPSED + POLL_INTERVAL ))
    continue
  fi

  FINAL_STATUS="$(python3 -c "
import json, sys
d = json.loads(sys.argv[1])
print(d.get('status', 'unknown'))
" "$STATUS_RESPONSE" 2>/dev/null || echo "unknown")"

  case "$FINAL_STATUS" in
    completed|done|success)
      ok "Session ${SESSION_ID} completed after ${ELAPSED}s"
      break
      ;;
    failed|error)
      ERROR_MSG="$(python3 -c "
import json, sys
d = json.loads(sys.argv[1])
print(d.get('error') or d.get('message') or 'no detail')
" "$STATUS_RESPONSE" 2>/dev/null || echo "no detail")"
      die "Session ${SESSION_ID} failed: ${ERROR_MSG}"
      ;;
    pending|running|in_progress|*)
      info "  Status: ${FINAL_STATUS} (${ELAPSED}s elapsed)..."
      sleep "$POLL_INTERVAL"
      ELAPSED=$(( ELAPSED + POLL_INTERVAL ))
      ;;
  esac
done

if [[ $ELAPSED -ge $POLL_MAX ]] && [[ "$FINAL_STATUS" != "completed" ]] \
    && [[ "$FINAL_STATUS" != "done" ]] && [[ "$FINAL_STATUS" != "success" ]]; then
  warn "Session ${SESSION_ID} did not complete within ${POLL_MAX}s — final status: ${FINAL_STATUS}"
  warn "The digest may still be processing. Check OpenClaw logs."
  exit 1
fi

printf "\n${GREEN}${BOLD}News digest complete. Session ${SESSION_ID} — ${ARTICLE_COUNT} articles from ${FEED_SUCCESSES} feeds.${RESET}\n\n"
