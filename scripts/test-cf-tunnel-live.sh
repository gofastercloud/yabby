#!/usr/bin/env bash
# scripts/test-cf-tunnel-live.sh — Full end-to-end Cloudflare Tunnel test.
#
# Creates a real CF Tunnel, wires a CNAME, runs cloudflared + a test HTTP
# origin in Docker containers, curls the public CF URL, verifies the response
# roundtrips through the tunnel, and tears it all down.
#
# This is the exact flow the blog stack uses. If this works, the blog stack
# works.
#
# Requirements:
#   CF_TOKEN   — CF API token (Zone:Read + Zone:DNS:Edit + Account:Tunnel:Edit)
#   CF_DOMAIN  — zone name (e.g. bordersquirrel.io)
#   Docker running (OrbStack)
#
# Usage:
#   CF_TOKEN=xxx CF_DOMAIN=example.com bash scripts/test-cf-tunnel-live.sh
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

PASS=0; FAIL=0
pass()    { printf "  ${GREEN}✓${RESET} %s\n" "$*"; PASS=$((PASS+1)); }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAIL=$((FAIL+1)); }
warn()    { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
info()    { printf "  ${BLUE}[INFO]${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

CF_TOKEN="${CF_TOKEN:-}"
CF_DOMAIN="${CF_DOMAIN:-}"
if [[ -z "$CF_TOKEN" ]] || [[ -z "$CF_DOMAIN" ]]; then
  printf "${RED}Usage: CF_TOKEN=xxx CF_DOMAIN=example.com bash %s${RESET}\n" "$0"; exit 1
fi

API="https://api.cloudflare.com/client/v4"
AUTH=(-H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")

# Test identifiers — epoch-timestamped to avoid collisions
EPOCH="$(date +%s)"
TEST_TUNNEL="od-e2e-${EPOCH}"
TEST_SUBDOMAIN="od-e2e-${EPOCH}.${CF_DOMAIN}"
EXPECTED_PAYLOAD="opendeclawed-tunnel-e2e-${EPOCH}-OK"
COMPOSE_PROJECT="od-tunnel-test-${EPOCH}"
NETWORK_NAME="${COMPOSE_PROJECT}_tunnel"

# State for cleanup
ZONE_ID=""
ACCOUNT_ID=""
TUNNEL_ID=""
CNAME_ID=""
TEST_DIR=""

json_get() {
  uv run python -c "
import json, sys
d = json.loads(sys.argv[1] or '{}')
try:
    v = $2
    print(v if v is not None else '')
except Exception: print('')
" "$1" 2>/dev/null
}

cleanup() {
  printf "\n${YELLOW}Cleaning up test resources...${RESET}\n"
  if [[ -n "$TEST_DIR" ]]; then
    (cd "$TEST_DIR" && docker compose -p "$COMPOSE_PROJECT" down -v 2>&1 | tail -5) || true
    rm -rf "$TEST_DIR"
  fi
  if [[ -n "$CNAME_ID" ]] && [[ -n "$ZONE_ID" ]]; then
    curl -sf -X DELETE "${API}/zones/${ZONE_ID}/dns_records/${CNAME_ID}" "${AUTH[@]}" &>/dev/null \
      && printf "  deleted CNAME record\n" || printf "  ${RED}CNAME delete failed${RESET}\n"
  fi
  if [[ -n "$TUNNEL_ID" ]] && [[ -n "$ACCOUNT_ID" ]]; then
    curl -sf -X DELETE "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}" "${AUTH[@]}" &>/dev/null \
      && printf "  deleted tunnel\n" || printf "  ${RED}tunnel delete failed${RESET}\n"
  fi
}
trap cleanup EXIT

printf "\n${BOLD}=== Cloudflare Tunnel LIVE e2e Test ===${RESET}\n"
printf "  Domain:    %s\n" "$CF_DOMAIN"
printf "  Subdomain: %s\n" "$TEST_SUBDOMAIN"
printf "  Tunnel:    %s\n" "$TEST_TUNNEL"
printf "  Payload:   %s\n" "$EXPECTED_PAYLOAD"

# ── 1. Zone lookup ────────────────────────────────────────────────────────────
section "1. Zone lookup"
ZONE_RESP="$(curl -sf --max-time 10 "${API}/zones?name=${CF_DOMAIN}" "${AUTH[@]}" 2>/dev/null || echo '{}')"
ZONE_ID="$(json_get "$ZONE_RESP" "d['result'][0]['id']")"
ACCOUNT_ID="$(json_get "$ZONE_RESP" "d['result'][0]['account']['id']")"
[[ -n "$ZONE_ID" ]] && pass "Zone found: ${ZONE_ID:0:16}..." || { fail "Zone lookup failed"; exit 1; }
[[ -n "$ACCOUNT_ID" ]] && pass "Account ID: ${ACCOUNT_ID:0:16}..." || { fail "Account ID missing"; exit 1; }

# ── 2. Create tunnel ──────────────────────────────────────────────────────────
section "2. Create tunnel (config_src=cloudflare → remotely managed)"
TUNNEL_SECRET="$(uv run python -c "import secrets,base64; print(base64.b64encode(secrets.token_bytes(32)).decode())")"
T_RESP="$(curl -s --max-time 10 -X POST "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel" "${AUTH[@]}" \
  -d "{\"name\":\"${TEST_TUNNEL}\",\"tunnel_secret\":\"${TUNNEL_SECRET}\",\"config_src\":\"cloudflare\"}")"
TUNNEL_ID="$(json_get "$T_RESP" "d['result']['id']")"
[[ -n "$TUNNEL_ID" ]] && pass "Tunnel created: ${TUNNEL_ID:0:8}..." \
  || { fail "Tunnel create failed: $(json_get "$T_RESP" "d.get('errors')")"; exit 1; }

# ── 3. Retrieve runtime token ─────────────────────────────────────────────────
section "3. Retrieve tunnel runtime token"
TOKEN_RESP="$(curl -sf --max-time 10 "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token" "${AUTH[@]}")"
TUNNEL_RUN_TOKEN="$(json_get "$TOKEN_RESP" "d['result']")"
[[ -n "$TUNNEL_RUN_TOKEN" ]] && pass "Runtime token retrieved (${#TUNNEL_RUN_TOKEN} chars)" \
  || { fail "Token retrieval failed"; exit 1; }

# ── 4. Push ingress config via API ────────────────────────────────────────────
# This replaces `cloudflared tunnel route ingress` — remotely-managed tunnel.
section "4. Push ingress config (hostname → container)"
CONFIG_PAYLOAD=$(cat <<JSON
{
  "config": {
    "ingress": [
      {
        "hostname": "${TEST_SUBDOMAIN}",
        "service": "http://origin:5678"
      },
      {
        "service": "http_status:404"
      }
    ]
  }
}
JSON
)
CFG_RESP="$(curl -s --max-time 10 -X PUT \
  "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations" "${AUTH[@]}" \
  -d "$CONFIG_PAYLOAD")"
CFG_SUCCESS="$(json_get "$CFG_RESP" "d.get('success')")"
[[ "$CFG_SUCCESS" == "True" ]] && pass "Ingress config pushed" \
  || { fail "Config push failed: $(json_get "$CFG_RESP" "d.get('errors')")"; exit 1; }

# ── 5. Create CNAME route ─────────────────────────────────────────────────────
section "5. Create CNAME DNS record"
CNAME_TARGET="${TUNNEL_ID}.cfargotunnel.com"
C_RESP="$(curl -s --max-time 10 -X POST "${API}/zones/${ZONE_ID}/dns_records" "${AUTH[@]}" \
  -d "{\"type\":\"CNAME\",\"name\":\"${TEST_SUBDOMAIN}\",\"content\":\"${CNAME_TARGET}\",\"proxied\":true,\"ttl\":1}")"
CNAME_ID="$(json_get "$C_RESP" "d['result']['id']")"
[[ -n "$CNAME_ID" ]] && pass "CNAME created: ${TEST_SUBDOMAIN} → ${CNAME_TARGET}" \
  || { fail "CNAME failed: $(json_get "$C_RESP" "d.get('errors')")"; exit 1; }

# ── 6. Start containers: origin + cloudflared ─────────────────────────────────
section "6. Start origin + cloudflared containers"
TEST_DIR="$(mktemp -d)"
cat > "$TEST_DIR/docker-compose.yml" <<COMPOSE
services:
  origin:
    image: hashicorp/http-echo:latest
    command: ["-text=${EXPECTED_PAYLOAD}", "-listen=:5678"]
    networks: [tunnel]
    restart: "no"
  cloudflared:
    image: cloudflare/cloudflared:latest
    command: tunnel --no-autoupdate run
    environment:
      TUNNEL_TOKEN: "${TUNNEL_RUN_TOKEN}"
    networks: [tunnel]
    depends_on: [origin]
    restart: "no"
networks:
  tunnel: {}
COMPOSE
(cd "$TEST_DIR" && docker compose -p "$COMPOSE_PROJECT" up -d 2>&1 | tail -5)
sleep 2
if docker ps --format '{{.Names}}' | grep -q "${COMPOSE_PROJECT}"; then
  pass "Containers started"
else
  fail "Containers failed to start"
  docker compose -p "$COMPOSE_PROJECT" logs 2>&1 | tail -20
  exit 1
fi

# ── 7. Wait for cloudflared tunnel to connect ─────────────────────────────────
section "7. Wait for cloudflared connection"
# cloudflared logs "Registered tunnel connection" when connected.
CONNECTED=0
for i in $(seq 1 30); do
  LOGS="$(docker logs "${COMPOSE_PROJECT}-cloudflared-1" 2>&1)"
  if echo "$LOGS" | grep -q "Registered tunnel connection"; then
    CONNECTED=1
    CONNECTIONS=$(echo "$LOGS" | grep -c "Registered tunnel connection")
    pass "cloudflared connected (${CONNECTIONS} connection(s))"
    break
  fi
  sleep 1
done
if [[ $CONNECTED -eq 0 ]]; then
  fail "cloudflared never registered a connection"
  docker logs "${COMPOSE_PROJECT}-cloudflared-1" 2>&1 | tail -20
  exit 1
fi

# ── 8. DNS propagation + HTTP roundtrip ───────────────────────────────────────
section "8. Public HTTP roundtrip through Cloudflare edge"
# CF edge caches DNS aggressively but the new CNAME should propagate within seconds.
ROUNDTRIP=0
for i in $(seq 1 30); do
  RESP_BODY="$(curl -sf --max-time 10 "https://${TEST_SUBDOMAIN}/" 2>/dev/null || echo "")"
  if [[ "$RESP_BODY" == *"$EXPECTED_PAYLOAD"* ]]; then
    ROUNDTRIP=1
    pass "Roundtrip OK — response body matches expected payload"
    break
  fi
  if [[ $((i % 5)) -eq 0 ]]; then
    info "attempt ${i}/30: body='${RESP_BODY:0:60}'"
  fi
  sleep 2
done
if [[ $ROUNDTRIP -eq 0 ]]; then
  fail "Roundtrip failed after 30 attempts"
  info "Last response body: ${RESP_BODY:0:200}"
  info "cloudflared logs:"
  docker logs "${COMPOSE_PROJECT}-cloudflared-1" 2>&1 | tail -15
  exit 1
fi

# ── 9. Verify response metadata (CF edge headers) ─────────────────────────────
section "9. Verify CF edge served the response"
HEADERS="$(curl -sfI --max-time 10 "https://${TEST_SUBDOMAIN}/" 2>/dev/null || echo "")"
if echo "$HEADERS" | grep -qi "^server: cloudflare"; then
  pass "Response served by Cloudflare edge (server: cloudflare header present)"
else
  warn "Server header not 'cloudflare' — unusual but not fatal"
fi
if echo "$HEADERS" | grep -qi "^cf-ray:"; then
  CF_RAY="$(echo "$HEADERS" | grep -i '^cf-ray:' | head -1 | tr -d '\r\n')"
  pass "CF-Ray header present: ${CF_RAY:0:40}..."
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
TOTAL=$((PASS + FAIL))
printf "  ${GREEN}✓${RESET} Pass: ${PASS}/${TOTAL}\n"
[[ $FAIL -gt 0 ]] && printf "  ${RED}✗${RESET} Fail: ${FAIL}/${TOTAL}\n"
[[ $FAIL -eq 0 ]] && printf "\n${GREEN}${BOLD}Blog tunnel architecture validated end-to-end.${RESET}\n\n"

exit $FAIL
