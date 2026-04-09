#!/usr/bin/env bash
# scripts/test-cf-tunnel.sh — Test Cloudflare API token, DNS record creation,
# and Cloudflare Tunnel operations using the REST API directly.
#
# This test script exercises the exact API calls the wizard will make.
# It deliberately avoids `cloudflared tunnel create` / `list` / `delete`
# because those commands require a cert.pem from browser OAuth
# (`cloudflared tunnel login`), which is impractical for headless deploys.
#
# The deployment model this test validates:
#   1. Wizard creates the tunnel via REST API           (needs API token only)
#   2. Wizard creates a CNAME DNS route via REST API    (needs API token only)
#   3. docker-compose runs `cloudflared tunnel run \
#        --token <tunnel-token>` in a container         (needs tunnel token only)
# No cert.pem, no OAuth, no browser.
#
# Required env vars (or pass as args):
#   CF_TOKEN   — Cloudflare API token (user-owned OR account-owned/"cfat_")
#                Permissions: Zone:Read, Zone:DNS:Edit,
#                             Account:Cloudflare Tunnel:Edit
#   CF_DOMAIN  — zone/domain name (e.g. example.com)
#
# Usage:
#   CF_TOKEN=xxx CF_DOMAIN=example.com bash scripts/test-cf-tunnel.sh
#   bash scripts/test-cf-tunnel.sh --token TOKEN --domain DOMAIN
#
# All test resources use 'opendeclawed-test' prefix — cleaned up via EXIT trap.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

PASS=0; FAIL=0
pass()    { printf "  ${GREEN}✓${RESET} %s\n" "$*"; PASS=$((PASS+1)); }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAIL=$((FAIL+1)); }
warn()    { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }
info()    { printf "  ${BLUE}[INFO]${RESET} %s\n" "$*"; }

# ── Args ──────────────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --token)  CF_TOKEN="$2";  shift 2 ;;
    --domain) CF_DOMAIN="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

CF_TOKEN="${CF_TOKEN:-}"
CF_DOMAIN="${CF_DOMAIN:-}"

if [[ -z "$CF_TOKEN" ]] || [[ -z "$CF_DOMAIN" ]]; then
  printf "${RED}Usage: CF_TOKEN=xxx CF_DOMAIN=example.com bash %s${RESET}\n" "$0"
  exit 1
fi

API="https://api.cloudflare.com/client/v4"
AUTH=(-H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json")

# ── State for cleanup ─────────────────────────────────────────────────────────
ZONE_ID=""
ACCOUNT_ID=""
TUNNEL_ID=""
CREATED_DNS_RECORDS=()
TEST_TUNNEL_NAME="opendeclawed-test-$$"
TEST_TXT_NAME="_opendeclawed-test-$$.${CF_DOMAIN}"
TEST_CNAME_NAME="opendeclawed-test-$$.${CF_DOMAIN}"

json_get() {
  # $1 = JSON string, $2 = python expression on `d`
  # e.g. json_get "$RESP" "d['result']['id']"
  uv run python -c "
import json, sys
d = json.loads(sys.argv[1] or '{}')
try:
    v = $2
    print(v if v is not None else '')
except Exception:
    print('')
" "$1" 2>/dev/null
}

cleanup() {
  printf "\n${YELLOW}Cleaning up test resources...${RESET}\n"

  # Delete DNS records first (some may be CNAME routes for the tunnel)
  if [[ ${#CREATED_DNS_RECORDS[@]} -gt 0 ]] && [[ -n "$ZONE_ID" ]]; then
    for rec_id in "${CREATED_DNS_RECORDS[@]}"; do
      if curl -sf -X DELETE "${API}/zones/${ZONE_ID}/dns_records/${rec_id}" "${AUTH[@]}" &>/dev/null; then
        printf "  deleted DNS record %s\n" "${rec_id:0:8}"
      else
        printf "  ${RED}DNS delete failed for %s (manual cleanup needed)${RESET}\n" "${rec_id:0:8}"
      fi
    done
  fi

  # Delete tunnel (must be empty of connections and config)
  if [[ -n "$TUNNEL_ID" ]] && [[ -n "$ACCOUNT_ID" ]]; then
    if curl -sf -X DELETE "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}" "${AUTH[@]}" &>/dev/null; then
      printf "  deleted tunnel %s\n" "${TUNNEL_ID:0:8}"
    else
      printf "  ${RED}Tunnel delete failed for %s (manual cleanup at dash.cloudflare.com)${RESET}\n" "${TUNNEL_ID:0:8}"
    fi
  fi
}
trap cleanup EXIT

printf "\n${BOLD}=== Cloudflare REST API Tests — $(date '+%Y-%m-%d %H:%M:%S') ===${RESET}\n"
printf "  Domain:    %s\n" "$CF_DOMAIN"
printf "  Token:     %s...\n" "${CF_TOKEN:0:8}"
printf "  Test name: %s\n" "$TEST_TUNNEL_NAME"

# ── 1. Zone lookup ────────────────────────────────────────────────────────────
# This is our token-validity check too — account-owned tokens can't hit
# /user/tokens/verify, so zone lookup is a more reliable probe.
section "Zone Lookup"

ZONE_RESP="$(curl -sf --max-time 10 "${API}/zones?name=${CF_DOMAIN}" "${AUTH[@]}" 2>/dev/null || echo '{}')"
ZONE_SUCCESS="$(json_get "$ZONE_RESP" "d.get('success')")"

if [[ "$ZONE_SUCCESS" != "True" ]]; then
  fail "Zone lookup failed — token invalid or lacks Zone:Read"
  printf "    Response: %s\n" "$(echo "$ZONE_RESP" | uv run python -c "import json,sys; print(json.load(sys.stdin).get('errors','?'))" 2>/dev/null || echo "?")"
  exit 1
fi

ZONE_ID="$(json_get "$ZONE_RESP" "d['result'][0]['id']")"
ACCOUNT_ID="$(json_get "$ZONE_RESP" "d['result'][0]['account']['id']")"

if [[ -z "$ZONE_ID" ]]; then
  fail "Zone '${CF_DOMAIN}' not found in this account"
  exit 1
fi

pass "Zone found: ${CF_DOMAIN} → ${ZONE_ID:0:16}..."
pass "Account ID discovered: ${ACCOUNT_ID:0:16}..."

# ── 2. DNS TXT record create + idempotency ────────────────────────────────────
section "DNS Record Creation (Zone:DNS:Edit)"

TXT_VALUE="opendeclawed-test-$(date +%s)"
CREATE_RESP="$(curl -sf --max-time 10 -X POST "${API}/zones/${ZONE_ID}/dns_records" "${AUTH[@]}" \
  -d "{\"type\":\"TXT\",\"name\":\"${TEST_TXT_NAME}\",\"content\":\"${TXT_VALUE}\",\"ttl\":60}" 2>/dev/null || echo '{}')"

TXT_ID="$(json_get "$CREATE_RESP" "d.get('result',{}).get('id','') if d.get('success') else ''")"

if [[ -n "$TXT_ID" ]]; then
  pass "TXT record created: ${TEST_TXT_NAME}"
  CREATED_DNS_RECORDS+=("$TXT_ID")
else
  fail "TXT record creation failed"
  printf "    %s\n" "$(json_get "$CREATE_RESP" "d.get('errors','?')")"
fi

# Duplicate create must fail (the wizard's idempotency strategy relies on this)
DUP_RESP="$(curl -s --max-time 10 -X POST "${API}/zones/${ZONE_ID}/dns_records" "${AUTH[@]}" \
  -d "{\"type\":\"TXT\",\"name\":\"${TEST_TXT_NAME}\",\"content\":\"${TXT_VALUE}\",\"ttl\":60}" 2>/dev/null || echo '{}')"
DUP_SUCCESS="$(json_get "$DUP_RESP" "d.get('success')")"

if [[ "$DUP_SUCCESS" == "False" ]]; then
  pass "Duplicate TXT rejected (wizard can grep for this)"
else
  warn "Duplicate TXT was accepted — wizard must GET+match before POST"
fi

# ── 3. Tunnel create via REST API ─────────────────────────────────────────────
section "Tunnel Creation (Account:Cloudflare Tunnel:Edit)"

# Generate a random 32-byte secret for the tunnel (base64-encoded as CF expects)
TUNNEL_SECRET="$(uv run python -c "import secrets,base64; print(base64.b64encode(secrets.token_bytes(32)).decode())")"

TUNNEL_CREATE_RESP="$(curl -s --max-time 10 -X POST \
  "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel" "${AUTH[@]}" \
  -d "{\"name\":\"${TEST_TUNNEL_NAME}\",\"tunnel_secret\":\"${TUNNEL_SECRET}\",\"config_src\":\"cloudflare\"}" 2>/dev/null || echo '{}')"

TUNNEL_ID="$(json_get "$TUNNEL_CREATE_RESP" "d.get('result',{}).get('id','') if d.get('success') else ''")"
TUNNEL_SUCCESS="$(json_get "$TUNNEL_CREATE_RESP" "d.get('success')")"

if [[ -n "$TUNNEL_ID" ]]; then
  pass "Tunnel created: ${TEST_TUNNEL_NAME} (${TUNNEL_ID:0:8}...)"
else
  fail "Tunnel creation failed"
  printf "    %s\n" "$(json_get "$TUNNEL_CREATE_RESP" "d.get('errors','?')")"
fi

# ── 4. Retrieve tunnel token (what docker-compose needs) ──────────────────────
if [[ -n "$TUNNEL_ID" ]]; then
  section "Tunnel Token Retrieval"

  TOKEN_RESP="$(curl -sf --max-time 10 \
    "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token" "${AUTH[@]}" 2>/dev/null || echo '{}')"
  TUNNEL_RUN_TOKEN="$(json_get "$TOKEN_RESP" "d.get('result','') if d.get('success') else ''")"

  if [[ -n "$TUNNEL_RUN_TOKEN" ]]; then
    pass "Tunnel run-token retrieved (${#TUNNEL_RUN_TOKEN} chars)"
    info "This is what 'cloudflared tunnel run --token <...>' needs"
  else
    fail "Could not retrieve tunnel run-token"
    printf "    %s\n" "$(json_get "$TOKEN_RESP" "d.get('errors','?')")"
  fi
fi

# ── 5. Tunnel CNAME route (proxied) ───────────────────────────────────────────
if [[ -n "$TUNNEL_ID" ]]; then
  section "Tunnel CNAME DNS Route"

  # A tunnel route is just a CNAME: ${subdomain}.${domain} → ${tunnel-id}.cfargotunnel.com
  # proxied=true is mandatory; Cloudflare refuses CNAME-to-cfargotunnel otherwise.
  CNAME_TARGET="${TUNNEL_ID}.cfargotunnel.com"
  CNAME_RESP="$(curl -s --max-time 10 -X POST "${API}/zones/${ZONE_ID}/dns_records" "${AUTH[@]}" \
    -d "{\"type\":\"CNAME\",\"name\":\"${TEST_CNAME_NAME}\",\"content\":\"${CNAME_TARGET}\",\"proxied\":true,\"ttl\":1}" 2>/dev/null || echo '{}')"

  CNAME_ID="$(json_get "$CNAME_RESP" "d.get('result',{}).get('id','') if d.get('success') else ''")"

  if [[ -n "$CNAME_ID" ]]; then
    pass "CNAME route created: ${TEST_CNAME_NAME} → ${CNAME_TARGET}"
    CREATED_DNS_RECORDS+=("$CNAME_ID")
  else
    fail "CNAME route creation failed"
    printf "    %s\n" "$(json_get "$CNAME_RESP" "d.get('errors','?')")"
  fi
fi

# ── 6. Tunnel list (confirms read-back works after create) ────────────────────
if [[ -n "$TUNNEL_ID" ]]; then
  section "Tunnel List (read-back)"

  LIST_RESP="$(curl -sf --max-time 10 \
    "${API}/accounts/${ACCOUNT_ID}/cfd_tunnel?is_deleted=false" "${AUTH[@]}" 2>/dev/null || echo '{}')"
  FOUND="$(json_get "$LIST_RESP" "any(t.get('id')=='${TUNNEL_ID}' for t in d.get('result',[]))")"

  if [[ "$FOUND" == "True" ]]; then
    pass "Tunnel visible in list endpoint"
  else
    fail "Tunnel not found in list (should have been)"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
TOTAL=$((PASS + FAIL))
printf "  ${GREEN}✓${RESET} Pass: ${PASS}/${TOTAL}\n"
[[ $FAIL -gt 0 ]] && printf "  ${RED}✗${RESET} Fail: ${FAIL}/${TOTAL}\n"
printf "\n"

[[ $FAIL -eq 0 ]]
