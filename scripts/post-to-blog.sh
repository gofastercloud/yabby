#!/usr/bin/env bash
# scripts/post-to-blog.sh — Publish a post to Ghost via the Admin API.
#
# Usage:
#   post-to-blog.sh --title "Post Title" --content "Markdown content here"
#   post-to-blog.sh --title "Post Title" --file /path/to/post.md
#   post-to-blog.sh --title "Post Title" --content "..." --status draft
#
# Options:
#   --title    Post title (required)
#   --content  Markdown content string (mutually exclusive with --file)
#   --file     Path to Markdown file
#   --status   published (default) or draft
#   --tags     Comma-separated tag list (default: "AI,Security")
#   --url      Ghost URL (default: read from ~/.opendeclawed/config)
#
# Ghost Admin API key must be set in ~/.opendeclawed/secrets.env:
#   echo "GHOST_ADMIN_API_KEY='<id>:<secret>'" >> ~/.opendeclawed/secrets.env
#     -l GHOST_ADMIN_API_KEY -w "<key-id>:<key-secret>"
#
# Get the key: Ghost Admin → Settings → Integrations → Add custom integration
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RESET='\033[0m'
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }

# ── Parse args ────────────────────────────────────────────────────────────────
TITLE=""
CONTENT=""
FILE=""
STATUS="published"
TAGS="AI,Security,BorderSquirrel"
GHOST_URL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --title)   TITLE="$2";   shift 2 ;;
    --content) CONTENT="$2"; shift 2 ;;
    --file)    FILE="$2";    shift 2 ;;
    --status)  STATUS="$2";  shift 2 ;;
    --tags)    TAGS="$2";    shift 2 ;;
    --url)     GHOST_URL="$2"; shift 2 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ -z "$TITLE" ]] && die "--title is required"
[[ -n "$CONTENT" && -n "$FILE" ]] && die "Use --content OR --file, not both"

# Load content from file if specified
if [[ -n "$FILE" ]]; then
  [[ -f "$FILE" ]] || die "File not found: $FILE"
  CONTENT="$(cat "$FILE")"
fi
[[ -z "$CONTENT" ]] && die "Post content is empty"

# ── Load Ghost URL ─────────────────────────────────────────────────────────────
if [[ -z "$GHOST_URL" ]]; then
  CONFIG_FILE="${HOME}/.opendeclawed/config"
  if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    GHOST_URL="$(grep '^GHOST_URL=' "$CONFIG_FILE" | cut -d'=' -f2- | tr -d '"' | head -1 || true)"
  fi
fi
if [[ -z "$GHOST_URL" ]]; then
  warn "GHOST_URL not set — skipping blog post (pass --url or add GHOST_URL to ~/.opendeclawed/config)"
  exit 0
fi
GHOST_URL="${GHOST_URL%/}"  # strip trailing slash

# ── Load Admin API key from ~/.opendeclawed/secrets.env ─────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
[[ -f "$SECRETS_FILE" ]] || die "Secrets file not found: ${SECRETS_FILE}"
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
[[ "$PERMS" == "600" ]] || die "Secrets file permissions are ${PERMS}, expected 600"
set -a; source "$SECRETS_FILE"; set +a
ADMIN_KEY="${GHOST_ADMIN_API_KEY:-}"
if [[ -z "$ADMIN_KEY" ]]; then
  warn "GHOST_ADMIN_API_KEY not set in ${SECRETS_FILE} — skipping blog post (set up Ghost integration first)"
  exit 0
fi
if [[ "$ADMIN_KEY" != *:* ]]; then
  warn "GHOST_ADMIN_API_KEY must be in format <id>:<secret> — skipping blog post"
  exit 0
fi

KEY_ID="${ADMIN_KEY%%:*}"
KEY_SECRET="${ADMIN_KEY##*:}"

# ── Generate Ghost JWT ────────────────────────────────────────────────────────
# Ghost Admin API uses HS256 JWT: { alg: HS256, typ: JWT, kid: key_id }
# Payload: { iat: now, exp: now+5min, aud: /admin/ }
base64url() {
  # Encode stdin as base64url (no padding, url-safe chars)
  openssl base64 -e -A | tr '+/' '-_' | tr -d '='
}

NOW="$(date +%s)"
EXP="$(( NOW + 300 ))"

HEADER="$(printf '{"alg":"HS256","typ":"JWT","kid":"%s"}' "$KEY_ID" | base64url)"
PAYLOAD="$(printf '{"iat":%d,"exp":%d,"aud":"/admin/"}' "$NOW" "$EXP" | base64url)"

# HMAC-SHA256 signature: key is hex-decoded secret
SIGNING_INPUT="${HEADER}.${PAYLOAD}"
SIG="$(printf '%s' "$SIGNING_INPUT" | \
  openssl dgst -sha256 -mac HMAC -macopt "hexkey:${KEY_SECRET}" -binary | \
  base64url)"

JWT="${SIGNING_INPUT}.${SIG}"

# ── Convert Markdown to Mobiledoc ─────────────────────────────────────────────
# Ghost 5.x accepts Markdown via the 'lexical' format or as mobiledoc cards.
# The simplest approach: post as HTML converted from Markdown via Python.
HTML_CONTENT="$(python3 - <<'PYEOF'
import sys, re

md = sys.stdin.read()

# Very basic Markdown → HTML for Ghost. Ghost will re-render this.
# For production-quality conversion, install: pip install markdown
# and replace this with: import markdown; print(markdown.markdown(md))
try:
    import markdown as md_lib
    print(md_lib.markdown(md, extensions=['tables', 'fenced_code']))
except ImportError:
    # Fallback: wrap in a paragraph, Ghost handles basic formatting
    # Replace newlines with <br> for readability
    html = md
    html = re.sub(r'^# (.+)$', r'<h1>\1</h1>', html, flags=re.MULTILINE)
    html = re.sub(r'^## (.+)$', r'<h2>\1</h2>', html, flags=re.MULTILINE)
    html = re.sub(r'^### (.+)$', r'<h3>\1</h3>', html, flags=re.MULTILINE)
    html = re.sub(r'\*\*(.+?)\*\*', r'<strong>\1</strong>', html)
    html = re.sub(r'\*(.+?)\*', r'<em>\1</em>', html)
    html = re.sub(r'\[(.+?)\]\((.+?)\)', r'<a href="\2">\1</a>', html)
    # Wrap blocks in <p>
    paras = [f'<p>{p.strip()}</p>' for p in html.split('\n\n') if p.strip()]
    print('\n'.join(paras))
PYEOF
)"
# Pass markdown via env var — the heredoc IS python's stdin (the program),
# so piping would be clobbered. See shellcheck SC2259.
POST_CONTENT="$CONTENT" python3 <<'PYEOF' > /tmp/post-html-$$.txt
import os, re
md = os.environ.get('POST_CONTENT', '')
try:
    import markdown as md_lib
    print(md_lib.markdown(md, extensions=['tables', 'fenced_code', 'nl2br']))
except ImportError:
    html = md
    html = re.sub(r'^# (.+)$', r'<h1>\1</h1>', html, flags=re.MULTILINE)
    html = re.sub(r'^## (.+)$', r'<h2>\1</h2>', html, flags=re.MULTILINE)
    html = re.sub(r'^### (.+)$', r'<h3>\1</h3>', html, flags=re.MULTILINE)
    html = re.sub(r'\*\*(.+?)\*\*', r'<strong>\1</strong>', html)
    html = re.sub(r'\*(.+?)\*', r'<em>\1</em>', html)
    html = re.sub(r'\[(.+?)\]\((.+?)\)', r'<a href="\2">\1</a>', html)
    paras = [f'<p>{p.strip()}</p>' for p in html.split('\n\n') if p.strip()]
    print('\n'.join(paras))
PYEOF
HTML_CONTENT="$(cat /tmp/post-html-$$.txt)"
rm -f /tmp/post-html-$$.txt

# ── Build tag array ────────────────────────────────────────────────────────────
TAG_JSON="$(python3 -c "
import json, sys
tags = [t.strip() for t in '''${TAGS}'''.split(',') if t.strip()]
print(json.dumps([{'name': t} for t in tags]))
")"

# ── Build post payload ─────────────────────────────────────────────────────────
POST_PAYLOAD="$(python3 -c "
import json, sys

title = '''${TITLE}'''
html = sys.stdin.read()
status = '''${STATUS}'''
tags = json.loads('''${TAG_JSON}''')

post = {
    'title': title,
    'html': html,
    'status': status,
    'tags': tags,
    'feature_image': None,
    'custom_excerpt': '',
}
print(json.dumps({'posts': [post]}))
" <<< "$HTML_CONTENT")"

# ── Publish post ──────────────────────────────────────────────────────────────
RESPONSE="$(curl -sf --max-time 30 \
  -X POST "${GHOST_URL}/ghost/api/admin/posts/?source=html" \
  -H "Authorization: Ghost ${JWT}" \
  -H "Content-Type: application/json" \
  -d "$POST_PAYLOAD")"

# Extract published URL
POST_URL="$(echo "$RESPONSE" | python3 -c "
import json, sys
d = json.load(sys.stdin)
posts = d.get('posts', [])
if posts:
    print(posts[0].get('url', ''))
" 2>/dev/null || true)"

POST_ID="$(echo "$RESPONSE" | python3 -c "
import json, sys
d = json.load(sys.stdin)
posts = d.get('posts', [])
if posts:
    print(posts[0].get('id', ''))
" 2>/dev/null || true)"

if [[ -n "$POST_ID" ]]; then
  ok "Post published: ${POST_URL:-${GHOST_URL}/}"
  echo "$POST_URL"
else
  die "Post creation failed. Response: $RESPONSE"
fi
