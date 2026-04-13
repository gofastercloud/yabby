#!/usr/bin/env bash
# scripts/publish-ghost-draft.sh — Publish HTML content as a hidden Ghost post.
#
# "Hidden" = published + tagged with #internal (Ghost's built-in mechanism
# for excluding posts from the main feed/index while keeping them accessible
# via direct URL). This is the project's answer to Telegram's 4096-char limit:
# longer-form cron outputs (news digest, RSS summary) are published here and
# a link is sent to Telegram instead of the full text.
#
# Designed to run INSIDE the slim openclaw-gateway container, which has
# Node.js but NOT Python. All JWT minting and HTTP calls use Node.js.
#
# Usage:
#   publish-ghost-draft.sh --title "..." --html "..." [--tag digest]
#   publish-ghost-draft.sh --title "..." --html-file /path/to/file.html [--tag digest]
#
# Environment (sourced from secrets.env / .env before invocation):
#   GHOST_URL              - e.g. https://blog.example.com
#   GHOST_ADMIN_API_KEY    - format: <id>:<hex-secret>
#
# On success, prints the post URL to stdout and exits 0.
# On failure, prints an error to stderr and exits non-zero.
#
# Exit codes:
#   0  success — post URL on stdout
#   1  missing arguments or environment
#   2  Ghost API call failed
set -euo pipefail

# ── Argument parsing ────────────────────────────────────────────────────────
TITLE=""
HTML_BODY=""
TAG="internal-digest"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --title)   TITLE="$2";    shift 2 ;;
    --html)    HTML_BODY="$2"; shift 2 ;;
    --html-file)
      if [[ ! -f "$2" ]]; then
        echo "ERROR: --html-file '$2' not found" >&2
        exit 1
      fi
      HTML_BODY="$(cat "$2")"
      shift 2
      ;;
    --tag)     TAG="$2";      shift 2 ;;
    *)         echo "ERROR: unknown arg '$1'" >&2; exit 1 ;;
  esac
done

if [[ -z "$TITLE" ]]; then
  echo "ERROR: --title is required" >&2
  exit 1
fi
if [[ -z "$HTML_BODY" ]]; then
  echo "ERROR: --html or --html-file is required" >&2
  exit 1
fi

# ── Secrets loading ─────────────────────────────────────────────────────────
# Same multi-path pattern as post-daily-blog.sh: try host path, then
# in-container path, then fall back to process env.
for candidate in \
    "${YABBY_SECRETS_FILE:-}" \
    "${HOME}/.yabby/secrets.env" \
    "/home/node/.openclaw/secrets.env"; do
  if [[ -n "$candidate" && -f "$candidate" ]]; then
    PERMS="$(stat -f '%OLp' "$candidate" 2>/dev/null)" || PERMS=""
    if [[ -z "$PERMS" ]]; then
      PERMS="$(stat -c '%a' "$candidate" 2>/dev/null)" || PERMS=""
    fi
    if [[ "$PERMS" == "600" || -z "$PERMS" ]]; then
      # shellcheck disable=SC1090
      set -a; source "$candidate"; set +a
      break
    fi
  fi
done

for candidate in \
    "${YABBY_ENV_FILE:-}" \
    "${HOME}/.yabby/.env" \
    "/home/node/.openclaw/.env"; do
  if [[ -n "$candidate" && -f "$candidate" ]]; then
    # shellcheck disable=SC1090
    set -a; source "$candidate"; set +a
    break
  fi
done

: "${GHOST_URL:?GHOST_URL not set}"
: "${GHOST_ADMIN_API_KEY:?GHOST_ADMIN_API_KEY not set}"
[[ "$GHOST_ADMIN_API_KEY" == *:* ]] || { echo "ERROR: GHOST_ADMIN_API_KEY must be <id>:<secret>" >&2; exit 1; }

GHOST_URL="${GHOST_URL%/}"

# ── Publish via Node.js (JWT mint + HTTP POST) ──────────────────────────────
# Everything below runs in a single node invocation. The script passes
# title, html, tag, ghost_url, and api_key via environment variables to
# avoid shell-escaping nightmares with HTML content.
GHOST_POST_TITLE="$TITLE" \
GHOST_POST_HTML="$HTML_BODY" \
GHOST_POST_TAG="$TAG" \
GHOST_POST_URL="$GHOST_URL" \
GHOST_POST_API_KEY="$GHOST_ADMIN_API_KEY" \
node -e '
const crypto = require("crypto");
const https = require("https");
const http = require("http");
const url = require("url");

const title   = process.env.GHOST_POST_TITLE;
const html    = process.env.GHOST_POST_HTML;
const tag     = process.env.GHOST_POST_TAG;
const ghostUrl = process.env.GHOST_POST_URL;
const apiKey  = process.env.GHOST_POST_API_KEY;

// Mint HS256 JWT for Ghost Admin API
const [kid, secretHex] = apiKey.split(":");
const secret = Buffer.from(secretHex, "hex");

function b64url(buf) {
  return buf.toString("base64").replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
}

const now = Math.floor(Date.now() / 1000);
const header  = b64url(Buffer.from(JSON.stringify({alg:"HS256",typ:"JWT",kid})));
const payload = b64url(Buffer.from(JSON.stringify({iat:now,exp:now+300,aud:"/admin/"})));
const sig     = b64url(crypto.createHmac("sha256", secret).update(header+"."+payload).digest());
const jwt     = header + "." + payload + "." + sig;

// Build Ghost post payload
const body = JSON.stringify({
  posts: [{
    title: title,
    html: html,
    status: "published",
    tags: [
      {name: "#internal"},
      {name: tag}
    ]
  }]
});

// POST to Ghost Admin API
const endpoint = ghostUrl + "/ghost/api/admin/posts/?source=html";
const parsed = new URL(endpoint);
const mod = parsed.protocol === "https:" ? https : http;

const req = mod.request(endpoint, {
  method: "POST",
  headers: {
    "Authorization": "Ghost " + jwt,
    "Content-Type": "application/json",
    "Accept-Version": "v5.0",
    "User-Agent": "yabby-publish-ghost-draft/1.0",
    "Content-Length": Buffer.byteLength(body)
  }
}, (res) => {
  let data = "";
  res.on("data", (chunk) => data += chunk);
  res.on("end", () => {
    if (res.statusCode < 200 || res.statusCode >= 300) {
      process.stderr.write("Ghost API error " + res.statusCode + ": " + data.slice(0, 500) + "\n");
      process.exit(2);
    }
    try {
      const result = JSON.parse(data);
      const post = (result.posts || [{}])[0];
      const postUrl = post.url || (ghostUrl + "/" + (post.slug || "unknown") + "/");
      process.stdout.write(postUrl + "\n");
    } catch (e) {
      process.stderr.write("Failed to parse Ghost response: " + e.message + "\n");
      process.exit(2);
    }
  });
});

req.on("error", (e) => {
  process.stderr.write("Ghost request failed: " + e.message + "\n");
  process.exit(2);
});

req.write(body);
req.end();
'
