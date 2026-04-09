#!/usr/bin/env bash
# scripts/register-specialist.sh — Register a provisioned specialist on the primary.
#
# Run this on the PRIMARY Mac Mini after a specialist node is up and reachable on the
# tailnet. It:
#   1. Prompts for specialist details (name, Tailscale FQDN, gateway token)
#   2. Appends the token to ~/.opendeclawed/secrets.env (mode 0600)
#   3. Appends the FQDN to ~/.opendeclawed/config so start.sh exports it
#   4. (start.sh sources secrets.env on boot — no extra steps needed)
#   5. Prints a JSON5 block to paste into openclaw/openclaw.json specialists section
#   6. Verifies connectivity to the specialist
#   7. Restarts openclaw-gateway to pick up the new specialist
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="${HOME}/.opendeclawed/config"

printf "\n${BOLD}=== OpenDeclawed — Register Specialist ===${RESET}\n\n"

# ── Gather details ────────────────────────────────────────────────────────────
printf "Specialist name (lowercase, no spaces, e.g. rpi5-research): "
read -r SPECIALIST_NAME
[[ "$SPECIALIST_NAME" =~ ^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$ ]] || \
  die "Name must be lowercase alphanumeric + hyphens, 3-32 chars"

printf "Specialist Tailscale FQDN (e.g. rpi5-research.your-tailnet.ts.net): "
read -r SPECIALIST_FQDN
[[ -n "$SPECIALIST_FQDN" ]] || die "FQDN required"

printf "Specialist role (e.g. research, comms, tasks): "
read -r SPECIALIST_ROLE
SPECIALIST_ROLE="${SPECIALIST_ROLE:-general}"

printf "Specialist gateway token (from provision-specialist.sh output): "
read -rs SPECIALIST_TOKEN
printf "\n"
[[ -n "$SPECIALIST_TOKEN" ]] || die "Token required"

# Canonical env var name: SPECIALIST_RPI5_RESEARCH → uppercase, hyphens to underscores
ENV_NAME="SPECIALIST_$(echo "$SPECIALIST_NAME" | tr '[:lower:]-' '[:upper:]_')"
FQDN_VAR="${ENV_NAME}_FQDN"
TOKEN_VAR="${ENV_NAME}_TOKEN"

info "Registering as: ${ENV_NAME}"

# ── Append token to ~/.opendeclawed/secrets.env ──────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
info "Appending token to ${SECRETS_FILE}..."
mkdir -p "$(dirname "$SECRETS_FILE")"
umask 077
touch "$SECRETS_FILE"
chmod 600 "$SECRETS_FILE"

# Idempotent: remove any existing assignment for this var first.
if grep -q "^${TOKEN_VAR}=" "$SECRETS_FILE" 2>/dev/null; then
  TMP="$(mktemp)"
  chmod 600 "$TMP"
  grep -v "^${TOKEN_VAR}=" "$SECRETS_FILE" > "$TMP"
  mv "$TMP" "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE"
fi

# Shell-escape the token value to survive `source` parsing.
# We bracket with single quotes and escape embedded single quotes.
_escaped_token="'${SPECIALIST_TOKEN//\'/\'\\\'\'}'"
printf '%s=%s\n' "${TOKEN_VAR}" "$_escaped_token" >> "$SECRETS_FILE"
unset SPECIALIST_TOKEN _escaped_token
ok "Token written to ${SECRETS_FILE} as: ${TOKEN_VAR}"

# ── Append FQDN to config ─────────────────────────────────────────────────────
mkdir -p "$(dirname "$CONFIG_FILE")"
touch "$CONFIG_FILE"

# Remove any existing entry for this specialist (idempotent re-registration)
if grep -q "^${FQDN_VAR}=" "$CONFIG_FILE" 2>/dev/null; then
  warn "Updating existing ${FQDN_VAR} entry in config"
  # Use temp file for portability (no sed -i on macOS without backup)
  TMP="$(mktemp)"
  grep -v "^${FQDN_VAR}=" "$CONFIG_FILE" > "$TMP"
  mv "$TMP" "$CONFIG_FILE"
fi

printf "\n# Specialist: %s (registered by register-specialist.sh)\n" "$SPECIALIST_NAME" >> "$CONFIG_FILE"
printf "%s=%s\n" "$FQDN_VAR" "$SPECIALIST_FQDN" >> "$CONFIG_FILE"
ok "FQDN written to ${CONFIG_FILE}"

# ── Verify connectivity ───────────────────────────────────────────────────────
info "Verifying connectivity to specialist..."
if curl -sf --max-time 10 "https://${SPECIALIST_FQDN}:18789/healthz" &>/dev/null; then
  ok "Specialist gateway is reachable and healthy"
else
  warn "Could not reach https://${SPECIALIST_FQDN}:18789/healthz"
  warn "Check that the specialist is on the tailnet and tailscale serve is running"
  warn "Continuing with registration anyway — retry connectivity manually"
fi

# ── Print openclaw.json snippet ───────────────────────────────────────────────
printf "\n${BOLD}─────────────────────────────────────────────────────────────────${RESET}\n"
printf "${BOLD}Add this block to the 'specialists' array in openclaw/openclaw.json:${RESET}\n"
printf "${BOLD}─────────────────────────────────────────────────────────────────${RESET}\n\n"

cat <<EOF
  {
    "name": "${SPECIALIST_NAME}",
    "url": "https://\${${FQDN_VAR}}:18789",
    "token": "\${${TOKEN_VAR}}",
    "role": "${SPECIALIST_ROLE}"
  }
EOF

printf "\n${BOLD}─────────────────────────────────────────────────────────────────${RESET}\n\n"

# ── Restart gateway ───────────────────────────────────────────────────────────
info "Restarting openclaw-gateway to load new specialist config..."
cd "$OPENDECLAWED_DIR"
if docker compose ps openclaw-gateway 2>/dev/null | grep -q "running"; then
  docker compose restart openclaw-gateway
  ok "Gateway restarted"
else
  warn "openclaw-gateway not running — start the stack first with scripts/start.sh"
fi

printf "\n${GREEN}${BOLD}Specialist '${SPECIALIST_NAME}' registered.${RESET}\n"
printf "  Next: paste the JSON block above into openclaw/openclaw.json → specialists array\n"
printf "  Then: docker compose restart openclaw-gateway\n\n"
