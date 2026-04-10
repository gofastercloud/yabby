#!/usr/bin/env bash
# post-blog.sh — Agent-facing Ghost blog publisher.
#
# Posts a new draft to the Ghost CMS Admin API. Uses GHOST_ADMIN_API_KEY from
# secrets.env, which must be created via Ghost's GUI:
#   https://blog.<domain>/ghost → Settings → Integrations → Add custom integration
# and saved as `GHOST_ADMIN_API_KEY='<id>:<secret>'` (note the colon).
#
# Usage:
#   post-blog.sh <title> [body-file]
#   echo "markdown body" | post-blog.sh <title>
#
# Posts are created as DRAFTS by default. Pass `--publish` as the third
# argument to publish immediately. Drafts are safer — gives the user a
# review opportunity before content goes live.
#
# Exit codes:
#   0 success
#   1 missing title
#   2 missing/empty body
#   3 missing GHOST_ADMIN_API_KEY in env (or wrong format)
#   4 Ghost API rejected the post
set -euo pipefail

if [[ $# -lt 1 || -z "${1:-}" ]]; then
  echo "post-blog: title is required" >&2
  echo "usage: post-blog.sh <title> [body-file] [--publish]" >&2
  exit 1
fi
TITLE="$1"

BODY=""
PUBLISH="false"
shift
while (( $# > 0 )); do
  case "$1" in
    --publish) PUBLISH="true"; shift ;;
    -*)        echo "post-blog: unknown flag: $1" >&2; exit 1 ;;
    *)         if [[ -f "$1" ]]; then BODY="$(cat "$1")"; else echo "post-blog: body file not found: $1" >&2; exit 2; fi; shift ;;
  esac
done

if [[ -z "$BODY" ]]; then
  BODY="$(cat)"
fi

if [[ -z "${BODY// /}" ]]; then
  echo "post-blog: body is empty" >&2
  exit 2
fi

# ── Secrets + Ghost URL ──────────────────────────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$SECRETS_FILE"; set +a
fi

if [[ -z "${GHOST_ADMIN_API_KEY:-}" ]]; then
  echo "post-blog: GHOST_ADMIN_API_KEY not set in ${SECRETS_FILE}" >&2
  echo "         Create one at \${GHOST_URL}/ghost → Settings → Integrations" >&2
  exit 3
fi
if [[ "${GHOST_ADMIN_API_KEY}" != *:* ]]; then
  echo "post-blog: GHOST_ADMIN_API_KEY is not in <id>:<secret> format" >&2
  exit 3
fi
if [[ -z "${GHOST_URL:-}" ]]; then
  echo "post-blog: GHOST_URL not set in ${SECRETS_FILE}" >&2
  exit 3
fi

KEY_ID="${GHOST_ADMIN_API_KEY%%:*}"
KEY_SECRET="${GHOST_ADMIN_API_KEY##*:}"

# ── JWT for Ghost Admin API ──────────────────────────────────────────────────
# Ghost requires a 5-minute JWT signed with the hex-decoded secret, kid=key_id,
# audience=/admin/. Build it in python — bash + openssl + base64url is too
# error-prone for this.
TOKEN="$(KEY_ID="$KEY_ID" KEY_SECRET="$KEY_SECRET" python3 -c '
import os, time, hmac, hashlib, base64, json
def b64u(b): return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
kid = os.environ["KEY_ID"]
secret = bytes.fromhex(os.environ["KEY_SECRET"])
now = int(time.time())
header  = {"alg": "HS256", "typ": "JWT", "kid": kid}
payload = {"iat": now, "exp": now + 300, "aud": "/admin/"}
h = b64u(json.dumps(header,  separators=(",",":")).encode())
p = b64u(json.dumps(payload, separators=(",",":")).encode())
sig = hmac.new(secret, f"{h}.{p}".encode(), hashlib.sha256).digest()
print(f"{h}.{p}.{b64u(sig)}")')"

# ── Post ─────────────────────────────────────────────────────────────────────
# Ghost wants Lexical or Mobiledoc; both are JSON. Easiest path: post markdown
# wrapped in HTML (the source: html parameter does the conversion server-side).
PAYLOAD="$(TITLE="$TITLE" BODY="$BODY" PUBLISH="$PUBLISH" python3 -c '
import os, json
status = "published" if os.environ["PUBLISH"] == "true" else "draft"
print(json.dumps({"posts":[{
  "title":  os.environ["TITLE"],
  "html":   "<p>" + os.environ["BODY"].replace("\n\n","</p><p>").replace("\n","<br>") + "</p>",
  "status": status,
}]}))')"

RESP="$(curl -sS -w '\n__HTTP__:%{http_code}' \
  -X POST "${GHOST_URL}/ghost/api/admin/posts/?source=html" \
  -H "Authorization: Ghost ${TOKEN}" \
  -H 'Content-Type: application/json' \
  -H 'Accept-Version: v5.0' \
  -d "$PAYLOAD")"

HTTP_CODE="${RESP##*__HTTP__:}"
BODY_RESP="${RESP%__HTTP__:*}"

if [[ "$HTTP_CODE" != "201" ]]; then
  echo "post-blog: Ghost rejected the post (HTTP ${HTTP_CODE})" >&2
  echo "$BODY_RESP" >&2
  exit 4
fi

URL="$(printf '%s' "$BODY_RESP" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("posts",[{}])[0].get("url",""))' 2>/dev/null || echo '')"
echo "ok status=${PUBLISH:+published}${PUBLISH:-draft} url=${URL}"
