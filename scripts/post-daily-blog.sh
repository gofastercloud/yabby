#!/usr/bin/env bash
# scripts/post-daily-blog.sh — Daily LLM-written news roundup blog post.
#
# Fetches the last 24h of items from the project's curated RSS feeds,
# enriches the top items with SearXNG results (the project's standing
# answer to "private web search"), hands the bundle to the local
# mlx-vlm.server for a ~400-800 word witty roundup, and publishes it to
# Ghost via the Admin API as slug `daily-YYYY-MM-DD` with tag
# `bot-authored`. Sends a Telegram link on success.
#
# Idempotent: if a post with today's slug already exists, logs and
# exits 0. Running the script twice on the same day is a no-op.
#
# Auth to Ghost: HS256 JWT minted from GHOST_ADMIN_API_KEY (the same
# integration-key path post-to-blog.sh uses). Post creation AND listing
# are allowed via integration keys — only settings PUT is restricted
# (which is why the powered-by footer uses session cookies, not JWT).
#
# Exit codes:
#   0  success (post created OR already exists)
#   1  preconditions missing / secrets unloadable
#   2  mlx-vlm unreachable
#   3  RSS collection failed hard (too few feeds)
#   4  LLM output failed validation
#   5  Ghost API call failed
#   6  Telegram delivery failed (non-fatal — post was created)
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { local code="$1"; shift; printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit "$code"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="${OPENDECLAWED_DIR:-$(cd -- "${SCRIPT_DIR}/.." && pwd)}"

# Runtime state dir (lock file, log file). Same auto-detect logic as LOG_DIR
# below: ~/.opendeclawed/ on the host, /home/node/.openclaw/ inside the
# gateway container, /tmp/opendeclawed-state/ as a last resort.
for candidate_runtime_dir in \
    "${HOME}/.opendeclawed" \
    "/home/node/.openclaw" \
    "/tmp/opendeclawed-state"; do
  if mkdir -p "$candidate_runtime_dir" 2>/dev/null && [[ -w "$candidate_runtime_dir" ]]; then
    RUNTIME_DIR="$candidate_runtime_dir"
    break
  fi
done
if [[ -z "${RUNTIME_DIR:-}" ]]; then
  echo "post-daily-blog: no writable runtime dir found" >&2
  exit 1
fi

# ── Concurrency guard ────────────────────────────────────────────────────────
LOCK_DIR="${RUNTIME_DIR}/post-daily-blog.lock.d"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [[ -f "${LOCK_DIR}/pid" ]] && ! kill -0 "$(cat "${LOCK_DIR}/pid" 2>/dev/null)" 2>/dev/null; then
    warn "Stale lock (owner dead) — reclaiming"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || { info "Another run in progress — exiting"; exit 0; }
  else
    info "Another run in progress — exiting"
    exit 0
  fi
fi
echo "$$" > "${LOCK_DIR}/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

# ── Logging ──────────────────────────────────────────────────────────────────
# Log path. Try the canonical host location first; if that's not writable
# (e.g. inside the openclaw-gateway container, where rootfs is read-only
# except for /home/node/.openclaw/ and the tmpfs mounts), fall back to
# /home/node/.openclaw/logs/ (persisted via the existing bind mount) and
# finally to /tmp/ (ephemeral but always writable). This lets the same
# script run both as a manual host-side debug trigger AND as a
# container-side agent exec invocation under the "Daily news roundup"
# openclaw cron entry without choking on the path difference.
for candidate_log_dir in \
    "${HOME}/.opendeclawed/logs" \
    "/home/node/.openclaw/logs" \
    "/tmp/opendeclawed-logs"; do
  if mkdir -p "$candidate_log_dir" 2>/dev/null && [[ -w "$candidate_log_dir" ]]; then
    LOG_DIR="$candidate_log_dir"
    break
  fi
done
if [[ -z "${LOG_DIR:-}" ]]; then
  echo "post-daily-blog: no writable log dir found" >&2
  exit 1
fi
LOG_FILE="${LOG_DIR}/post-daily-blog.log"
# Rotate if > 5 MB
if [[ -f "$LOG_FILE" ]] && [[ "$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== post-daily-blog — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Secrets + env ────────────────────────────────────────────────────────────
# Soft-source: try the documented host path first, then the in-container
# mount path, then fall back to whatever the process env already has.
# This lets the script run BOTH directly on the host (for manual testing)
# and inside the gateway container (when invoked by the openclaw cron
# agent via its exec tool). The gateway container mounts the host
# ~/.opendeclawed/ at /home/node/.openclaw/, so the secrets file is
# at /home/node/.openclaw/secrets.env inside the container — the loop
# below tries both.
#
# This matches the fail-loud-on-missing-vars pattern used by
# scripts/rss-summarize.sh and openclaw/skills/send-email/scripts/send-email.sh
# (see PR #13 for the rationale). If the required env vars are already set
# (e.g. via docker-compose env_file directives for the gateway container),
# we don't need the file at all.
for candidate in \
    "${OPENDECLAWED_SECRETS_FILE:-}" \
    "${HOME}/.opendeclawed/secrets.env" \
    "/home/node/.openclaw/secrets.env"; do
  if [[ -n "$candidate" && -f "$candidate" ]]; then
    # BSD stat (macOS) first, then GNU stat (Linux container). The
    # trailing `|| true + PERMS=""` pattern ensures that on Linux the
    # BSD `stat -f` form — which means "filesystem stats" in GNU stat
    # and floods stdout — doesn't corrupt the PERMS value. Both
    # streams are discarded for the failed attempt.
    PERMS="$(stat -f '%OLp' "$candidate" 2>/dev/null)" || PERMS=""
    if [[ -z "$PERMS" ]]; then
      PERMS="$(stat -c '%a' "$candidate" 2>/dev/null)" || PERMS=""
    fi
    if [[ "$PERMS" == "600" || -z "$PERMS" ]]; then
      # shellcheck disable=SC1090
      set -a; source "$candidate"; set +a
      info "Loaded secrets from ${candidate}"
      break
    else
      warn "Skipping ${candidate} — permissions ${PERMS}, expected 600"
    fi
  fi
done

for candidate in \
    "${OPENDECLAWED_ENV_FILE:-}" \
    "${HOME}/.opendeclawed/.env" \
    "/home/node/.openclaw/.env"; do
  if [[ -n "$candidate" && -f "$candidate" ]]; then
    # shellcheck disable=SC1090
    set -a; source "$candidate"; set +a
    info "Loaded env from ${candidate}"
    break
  fi
done

# Fail loud on missing required vars regardless of whether they came from
# a file or the process env.
: "${DOMAIN:?DOMAIN not set — source .env or export DOMAIN explicitly}"
: "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN not set — source secrets.env or export explicitly}"
: "${TELEGRAM_USER_ID:?TELEGRAM_USER_ID not set}"
: "${GHOST_URL:?GHOST_URL not set}"
: "${GHOST_ADMIN_API_KEY:?GHOST_ADMIN_API_KEY not set}"
[[ "$GHOST_ADMIN_API_KEY" == *:* ]] || die 1 "GHOST_ADMIN_API_KEY must be <id>:<secret>"

BLOG_TITLE="${GHOST_BLOG_TITLE:-${AGENT_NAME:-OpenDeclawed}}"
GHOST_URL="${GHOST_URL%/}"
# mlx-vlm endpoint. Defaults to localhost — fine on the host, but when the
# script runs INSIDE the openclaw-gateway container (via the exec tool
# invoked by the openclaw cron `Daily news roundup` agent turn),
# 127.0.0.1 is the container's own loopback and doesn't reach mlx-vlm.
# Auto-detect: if /.dockerenv exists OR host.docker.internal resolves,
# we're in a container and should talk to the host via host.docker.internal.
MLX_HOST="${MLX_HOST:-}"
if [[ -z "$MLX_HOST" ]]; then
  if [[ -f /.dockerenv ]] || getent hosts host.docker.internal >/dev/null 2>&1; then
    MLX_HOST="host.docker.internal"
  else
    MLX_HOST="127.0.0.1"
  fi
fi
MLX_PORT="${MLX_PORT:-11435}"
MLX_MODEL_ID="${MLX_MODEL_ID:-mlx-community/gemma-4-26b-a4b-it-4bit}"
MLX_URL="http://${MLX_HOST}:${MLX_PORT}"
# SearXNG endpoint. Same auto-detect logic: on the host it's localhost,
# inside the gateway container it's the searxng service on the
# openclaw-egress docker network.
if [[ -z "${SEARXNG_URL:-}" ]]; then
  if [[ -f /.dockerenv ]] || getent hosts searxng >/dev/null 2>&1; then
    SEARXNG_URL="http://searxng:8080"
  else
    SEARXNG_URL="http://127.0.0.1:8888"
  fi
fi

info "Blog: ${GHOST_URL}  Model: ${MLX_MODEL_ID}"

# ── Compute today's slug (via the pure-function helper) ────────────────────
export PYTHONPATH="${SCRIPT_DIR}${PYTHONPATH:+:${PYTHONPATH}}"
TODAY_SLUG="$(python3 -c "from post_daily_blog_helpers import today_slug; print(today_slug())")"
TODAY_HUMAN="$(python3 -c "from post_daily_blog_helpers import today_human; print(today_human())")"
info "Today slug: ${TODAY_SLUG}  (${TODAY_HUMAN})"

# ── Ghost JWT helper ─────────────────────────────────────────────────────────
mint_jwt() {
  KEY="$GHOST_ADMIN_API_KEY" python3 - <<'PY'
import os, time, hmac, hashlib, base64, json
key = os.environ["KEY"]
kid, secret_hex = key.split(":", 1)
secret = bytes.fromhex(secret_hex)
def b64u(b): return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
now = int(time.time())
header  = b64u(json.dumps({"alg":"HS256","typ":"JWT","kid":kid},separators=(",",":")).encode())
payload = b64u(json.dumps({"iat":now,"exp":now+300,"aud":"/admin/"},separators=(",",":")).encode())
sig = b64u(hmac.new(secret, f"{header}.{payload}".encode(), hashlib.sha256).digest())
print(f"{header}.{payload}.{sig}")
PY
}

ghost_api() {
  # ghost_api METHOD PATH [JSON_BODY_STRING]
  local method="$1" path="$2" body="${3:-}"
  local jwt; jwt="$(mint_jwt)"
  if [[ -n "$body" ]]; then
    curl -sf --max-time 60 -X "$method" "${GHOST_URL}${path}" \
      -H "Authorization: Ghost ${jwt}" \
      -H "Content-Type: application/json" \
      -H "Accept-Version: v5.0" \
      -H "User-Agent: opendeclawed-post-daily-blog/1.0" \
      -d "$body"
  else
    curl -sf --max-time 60 -X "$method" "${GHOST_URL}${path}" \
      -H "Authorization: Ghost ${jwt}" \
      -H "Accept-Version: v5.0" \
      -H "User-Agent: opendeclawed-post-daily-blog/1.0"
  fi
}

# ── Idempotency check: does today's post already exist? ────────────────────
info "Checking for existing post with slug=${TODAY_SLUG}..."
EXISTING_JSON="$(ghost_api GET "/ghost/api/admin/posts/slug/${TODAY_SLUG}/?fields=id,slug,url" 2>/dev/null || true)"
if [[ -n "$EXISTING_JSON" ]] && echo "$EXISTING_JSON" | grep -q '"id"'; then
  EXISTING_URL="$(echo "$EXISTING_JSON" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    p = (d.get('posts') or [{}])[0]
    print(p.get('url', ''))
except Exception:
    pass
")"
  info "Daily post already exists for ${TODAY_SLUG} (${EXISTING_URL:-no url}) — skipping."
  exit 0
fi

# ── Preflight: mlx-vlm reachable? ──────────────────────────────────────────
info "Probing mlx-vlm at ${MLX_URL}/v1/models..."
if ! curl -sf -m 30 "${MLX_URL}/v1/models" >/dev/null 2>&1; then
  die 2 "mlx-vlm not reachable after 30s — aborting daily blog post"
fi
ok "mlx-vlm responding"

# ── Fetch RSS + SearXNG enrichment → structured payload ───────────────────
TMP_PAYLOAD="$(mktemp /tmp/daily-blog-payload.XXXXXX.json)"
trap 'rm -f "$TMP_PAYLOAD"; rm -rf "$LOCK_DIR"' EXIT INT TERM

info "Fetching RSS feeds + SearXNG enrichment..."
PYTHONPATH="${SCRIPT_DIR}" SEARXNG_URL="$SEARXNG_URL" python3 - "$TMP_PAYLOAD" <<'PYEOF'
import sys, os, json, datetime, urllib.request, urllib.parse, xml.etree.ElementTree as ET, re, unicodedata

from post_daily_blog_helpers import extract_search_query, top_items_for_search

out_path = sys.argv[1]
searxng_url = os.environ.get("SEARXNG_URL", "http://127.0.0.1:8888").rstrip("/")

# Feed list mirrors scripts/news-digest.sh — kept in sync by hand. If you
# add feeds here, mirror them there too (or extract to configs/ if the
# duplication ever hurts).
FEEDS = [
    ("Troy Hunt",                  "https://feeds.feedburner.com/TroyHunt"),
    ("tl;dr sec",                  "https://rss.beehiiv.com/feeds/xgTKUmMmUm.xml"),
    ("Schneier on Security",       "https://www.schneier.com/feed/"),
    ("Dark Reading",               "https://www.darkreading.com/rss.xml"),
    ("Krebs on Security",          "https://krebsonsecurity.com/feed/"),
    ("SecurityWeek",               "https://feeds.feedburner.com/securityweek"),
    ("BleepingComputer",           "https://www.bleepingcomputer.com/feed/"),
    ("The Register Security",      "https://www.theregister.com/security/headlines.atom"),
    ("AWS Security Blog",          "https://aws.amazon.com/blogs/security/feed/"),
    ("Sophos Threat Research",     "https://news.sophos.com/en-us/category/threat-research/feed/"),
    ("Wiz Blog",                   "https://www.wiz.io/blog/rss.xml"),
    ("SANS ISC",                   "https://isc.sans.edu/rssfeed_full.xml"),
]

UA = "Mozilla/5.0 OpenDeclawed-DailyBlog/1.0"
NS_ATOM = "http://www.w3.org/2005/Atom"
DATE_FORMATS = [
    "%a, %d %b %Y %H:%M:%S %z",
    "%a, %d %b %Y %H:%M:%S GMT",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S.%f%z",
]
CUTOFF = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=24)

def parse_date(s):
    if not s: return None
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

def sanitise(text):
    if not text: return ""
    text = unicodedata.normalize("NFC", str(text))
    text = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", text)
    return text.strip()

def fetch(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()

articles = []
feeds_ok = 0
for source, url in FEEDS:
    try:
        raw = fetch(url)
        root = ET.fromstring(raw)
        items_this = []
        if "feed" in root.tag.lower() or NS_ATOM in root.tag:
            ns = {"a": NS_ATOM}
            entries = root.findall("a:entry", ns) or root.findall("entry")
            for entry in entries:
                t_el = entry.find("a:title", ns) or entry.find("title")
                title = sanitise(t_el.text if t_el is not None else "")
                l_el = entry.find("a:link", ns) or entry.find("link")
                link = ""
                if l_el is not None:
                    link = (l_el.get("href") or l_el.text or "").strip()
                d_el = (entry.find("a:updated", ns) or entry.find("updated")
                        or entry.find("a:published", ns) or entry.find("published"))
                pub = parse_date(d_el.text if d_el is not None else None)
                if pub and pub < CUTOFF: continue
                if not title or not link: continue
                items_this.append({"date": pub, "title": title, "url": link})
        else:
            channel = root.find("channel") or root
            for item in channel.findall("item"):
                t_el = item.find("title")
                title = sanitise(t_el.text if t_el is not None else "")
                l_el = item.find("link")
                link = sanitise(l_el.text if l_el is not None else "")
                d_el = item.find("pubDate")
                pub = parse_date(d_el.text if d_el is not None else None)
                if pub and pub < CUTOFF: continue
                if not title or not link: continue
                items_this.append({"date": pub, "title": title, "url": link})
        items_this.sort(
            key=lambda x: x["date"] or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc),
            reverse=True,
        )
        for it in items_this[:5]:
            articles.append({"source": source, "title": it["title"], "url": it["url"]})
        feeds_ok += 1
    except Exception as exc:
        print(f"  WARN [{source}]: {exc}", file=sys.stderr)
        continue

print(f"  RSS: {feeds_ok}/{len(FEEDS)} feeds ok, {len(articles)} articles total", file=sys.stderr)

# SearXNG enrichment for the top N items
searxng_results = []
for item in top_items_for_search(articles, n=4):
    q = extract_search_query(item["title"])
    if not q:
        continue
    try:
        qs = urllib.parse.urlencode({"q": q, "format": "json", "safesearch": "0"})
        req = urllib.request.Request(f"{searxng_url}/search?{qs}", headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read())
        top = []
        for res in (data.get("results") or [])[:3]:
            top.append({
                "title":   sanitise(res.get("title", "")),
                "url":     res.get("url", ""),
                "content": sanitise(res.get("content", ""))[:300],
            })
        if top:
            searxng_results.append({
                "rss_item":   item,
                "query":      q,
                "web_results": top,
            })
        print(f"  SearXNG: '{q}' → {len(top)} results", file=sys.stderr)
    except Exception as exc:
        print(f"  WARN SearXNG '{q}': {exc}", file=sys.stderr)
        continue

payload = {
    "articles": articles,
    "searxng":  searxng_results,
    "feeds_ok": feeds_ok,
    "feeds_total": len(FEEDS),
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, ensure_ascii=False)

if feeds_ok < 3:
    print(f"FATAL: only {feeds_ok} feeds ok (need ≥3)", file=sys.stderr)
    sys.exit(3)
if len(articles) == 0:
    print("FATAL: no articles in the last 24h", file=sys.stderr)
    sys.exit(3)
PYEOF
RSS_RC=$?
if [[ $RSS_RC -ne 0 ]]; then
  die 3 "RSS collection failed (exit ${RSS_RC}) — see log"
fi
ok "RSS + SearXNG payload built ($(wc -c < "$TMP_PAYLOAD") bytes)"

# ── Prompt injection guard ─────────────────────────────────────────────────
# Stopgap until the v0.6.0 opendeclawed-prompt-proxy ships. Screens the
# concatenated RSS titles + article snippets + SearXNG results before
# handing to mlx-vlm. Mirrors the pattern from rss-summarize.sh / news-digest.sh.
# Fail-open on model unavailable (exit 2): the agent's SOUL.md spotlighting
# is the backstop, and v0.6.0 will replace this with network-level enforcement.
GUARD_SCRIPT="${OPENDECLAWED_DIR}/scripts/guard.py"
if [[ -f "$GUARD_SCRIPT" ]]; then
  # Extract every title/summary/search-snippet into one plain-text blob for the guard
  GUARD_TEXT="$(PAYLOAD_FILE="$TMP_PAYLOAD" python3 -c "
import json, os, sys
p = json.load(open(os.environ['PAYLOAD_FILE'], 'r', encoding='utf-8'))
parts = []
for item in p.get('items', []):
    parts.append(item.get('title', ''))
    parts.append(item.get('summary', ''))
    for r in (item.get('searxng_results') or []):
        parts.append(r.get('title', ''))
        parts.append(r.get('content', ''))
sys.stdout.write('\n'.join(x for x in parts if x))
" 2>/dev/null || true)"
  if [[ -n "$GUARD_TEXT" ]]; then
    GUARD_RC=0
    printf '%s' "$GUARD_TEXT" | uv run python "$GUARD_SCRIPT" --source "post-daily-blog RSS+SearXNG content" || GUARD_RC=$?
    case "$GUARD_RC" in
      0) ok "RSS+SearXNG content passed injection guard" ;;
      1) die 4 "Prompt injection detected in daily-blog source content — aborting post" ;;
      2) warn "guard.py unavailable — proceeding without screening (v0.6.0 proxy will make this impossible)" ;;
    esac
  fi
fi

# ── LLM call: hand payload to mlx-vlm, parse structured JSON response ─────
info "Calling mlx-vlm for blog post generation..."
TMP_LLM_OUT="$(mktemp /tmp/daily-blog-llm.XXXXXX.json)"
trap 'rm -f "$TMP_PAYLOAD" "$TMP_LLM_OUT"; rm -rf "$LOCK_DIR"' EXIT INT TERM

MLX_URL="${MLX_URL}/v1/chat/completions" \
MODEL="$MLX_MODEL_ID" \
BLOG_TITLE="$BLOG_TITLE" \
TODAY_HUMAN="$TODAY_HUMAN" \
PAYLOAD_FILE="$TMP_PAYLOAD" \
OUT_FILE="$TMP_LLM_OUT" \
python3 - <<'PYEOF'
import os, json, urllib.request, sys
payload = json.load(open(os.environ["PAYLOAD_FILE"], "r", encoding="utf-8"))
blog_title = os.environ["BLOG_TITLE"]
today_human = os.environ["TODAY_HUMAN"]

# Pretty-compact the payload for the prompt.
rss_block = "\n".join(
    f"- [{a['source']}] {a['title']} — {a['url']}"
    for a in payload["articles"][:15]
)
search_block_parts = []
for g in payload["searxng"]:
    item = g["rss_item"]
    search_block_parts.append(f"### Context for: {item['title']}")
    search_block_parts.append(f"RSS source: {item['source']} — {item['url']}")
    search_block_parts.append(f"Web search query: {g['query']}")
    for r in g["web_results"]:
        search_block_parts.append(f"  • {r['title']} — {r['url']}")
        if r.get("content"):
            search_block_parts.append(f"    {r['content']}")
    search_block_parts.append("")
search_block = "\n".join(search_block_parts) if search_block_parts else "(no web enrichment available)"

system_msg = (
    "You write daily news roundup blog posts for a personal blog. Voice: witty, "
    "slightly cynical, anti-cloud, honest. First person plural ('we'). You ALWAYS "
    "respond with a single JSON object and NOTHING ELSE — no markdown code fences, "
    "no prose around it, no explanations. The JSON object has exactly three keys: "
    "title (string, <80 chars), tagline (string, <140 chars), body_html (string, "
    "400-800 words, valid HTML using <p>, <strong>, <em>, <a>, <ul>, <li>, <blockquote> "
    "tags only — no <h1>/<h2>/<h3>, no <html>/<body>, no code fences). Include inline "
    "<a href=\"...\">source links</a> for the stories you cite. Never invent URLs — only "
    "use URLs from the data block."
)

user_msg = f"""Write today's daily news roundup post for the blog titled '{blog_title}'.
Today is {today_human}.

Pick 3-5 of the most interesting items from the data below and stitch them into a
coherent 400-800 word post. Include inline source links. Be witty and cynical but
accurate. Don't cover everything — pick a theme if one emerges.

---
TODAY'S RSS ITEMS:

{rss_block}

---
ADDITIONAL WEB CONTEXT (from SearXNG):

{search_block}

---
Remember: reply with ONLY the JSON object. Start your response with `{{` and end
with `}}`. No prose, no code fences."""

req_body = json.dumps({
    "model": os.environ["MODEL"],
    "messages": [
        {"role": "system", "content": system_msg},
        {"role": "user",   "content": user_msg},
    ],
    "max_tokens": 3000,
    "temperature": 0.8,
}).encode()

req = urllib.request.Request(
    os.environ["MLX_URL"],
    data=req_body,
    headers={"Content-Type": "application/json"},
)
try:
    with urllib.request.urlopen(req, timeout=600) as r:
        data = json.loads(r.read())
        content = data["choices"][0]["message"]["content"]
except Exception as e:
    sys.stderr.write(f"mlx-vlm call failed: {e}\n")
    sys.exit(2)

with open(os.environ["OUT_FILE"], "w", encoding="utf-8") as fh:
    fh.write(content)
print(f"  LLM: {len(content)} chars raw response", file=sys.stderr)
PYEOF
LLM_RC=$?
if [[ $LLM_RC -ne 0 ]]; then
  die 2 "mlx-vlm call failed (exit ${LLM_RC}) — see log"
fi

# Parse + validate via the pure helper.
POST_JSON="$(PYTHONPATH="${SCRIPT_DIR}" OUT_FILE="$TMP_LLM_OUT" python3 <<'PYEOF'
import os, json, sys
from post_daily_blog_helpers import parse_llm_post
raw = open(os.environ["OUT_FILE"], "r", encoding="utf-8").read()
try:
    data = parse_llm_post(raw)
except ValueError as e:
    sys.stderr.write(f"LLM validation failed: {e}\n")
    sys.exit(4)
print(json.dumps(data))
PYEOF
)" || die 4 "LLM output validation failed — see log"

POST_TITLE="$(echo "$POST_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["title"])')"
POST_BODY="$(echo "$POST_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["body_html"])')"
POST_TAGLINE="$(echo "$POST_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["tagline"])')"
ok "LLM post generated: '${POST_TITLE}' (${#POST_BODY} chars body)"

# ── Post to Ghost ──────────────────────────────────────────────────────────
info "Publishing to Ghost with slug=${TODAY_SLUG} tag=bot-authored..."
GHOST_PAYLOAD="$(
  TITLE="$POST_TITLE" SLUG="$TODAY_SLUG" HTML="$POST_BODY" EXCERPT="$POST_TAGLINE" \
  python3 -c '
import os, json
post = {
  "title":          os.environ["TITLE"],
  "slug":           os.environ["SLUG"],
  "status":         "published",
  "html":           os.environ["HTML"],
  "custom_excerpt": os.environ["EXCERPT"][:300],
  "tags": [{"name": "bot-authored"}, {"name": "daily"}],
}
print(json.dumps({"posts": [post]}))'
)"

CREATE_RESPONSE="$(ghost_api POST "/ghost/api/admin/posts/?source=html" "$GHOST_PAYLOAD")" \
  || die 5 "Ghost post creation failed — see log"

POST_URL="$(echo "$CREATE_RESPONSE" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    p = (d.get('posts') or [{}])[0]
    print(p.get('url', ''))
except Exception:
    pass
")"
POST_ID="$(echo "$CREATE_RESPONSE" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    p = (d.get('posts') or [{}])[0]
    print(p.get('id', ''))
except Exception:
    pass
")"

if [[ -z "$POST_ID" ]]; then
  die 5 "Ghost returned no post id (response: $(echo "$CREATE_RESPONSE" | head -c 400))"
fi
[[ -z "$POST_URL" ]] && POST_URL="${GHOST_URL}/${TODAY_SLUG}/"
ok "Published: ${POST_URL}  (id=${POST_ID})"

# ── Telegram notify ────────────────────────────────────────────────────────
TG_MSG="$(PYTHONPATH="${SCRIPT_DIR}" TITLE="$POST_TITLE" URL="$POST_URL" BODY="$POST_BODY" \
  python3 -c "
import os
from post_daily_blog_helpers import build_telegram_message
print(build_telegram_message(os.environ['TITLE'], os.environ['URL'], os.environ['BODY']))
")"

info "Sending Telegram notification..."
if curl -sf -m 10 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d "chat_id=${TELEGRAM_USER_ID}" \
    --data-urlencode "text=${TG_MSG}" >/dev/null; then
  ok "Telegram delivered"
else
  warn "Telegram delivery failed (non-fatal — post is live)"
  exit 6
fi

printf "\n${GREEN}${BOLD}Daily blog post complete: ${POST_URL}${RESET}\n\n"
