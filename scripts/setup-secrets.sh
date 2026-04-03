#!/usr/bin/env bash
# Interactive secret collection for OpenDeclawed.
# Prompts for each secret with validation, writes ~/.openclaw/.env.
set -euo pipefail

OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$HOME/.openclaw}"
ENV_FILE="$OPENCLAW_CONFIG_DIR/.env"

log() { echo "[setup] $*"; }
die() { log "ERROR: $*"; exit 1; }

prompt_secret() {
    local name="$1" desc="$2" pattern="${3:-}" value=""
    while true; do
        printf "%s (%s): " "$name" "$desc" >&2
        read -rs value
        echo >&2
        if [ -z "$value" ]; then
            log "  Skipped (empty)"
            echo ""
            return
        fi
        if [ -n "$pattern" ] && ! echo "$value" | grep -qE "$pattern"; then
            log "  Invalid format. Expected: $pattern"
            continue
        fi
        echo "$value"
        return
    done
}

log "OpenDeclawed Secret Setup"
log "========================="
log ""
log "Press Enter to skip optional secrets."
log "Config directory: $OPENCLAW_CONFIG_DIR"
log ""

# Create config directory
mkdir -p "$OPENCLAW_CONFIG_DIR"
chmod 700 "$OPENCLAW_CONFIG_DIR"
mkdir -p "$OPENCLAW_CONFIG_DIR/workspace"

# Collect secrets
SLACK_BOT_TOKEN=$(prompt_secret "Slack bot token" "starts with xoxb-" "^xoxb-")
TELEGRAM_BOT_TOKEN=$(prompt_secret "Telegram bot token" "digits:alphanumeric" "^[0-9]+:")
GMAIL_IMAP_PASSWORD=$(prompt_secret "Gmail IMAP password" "app-specific password")
CALDAV_CREDENTIALS=$(prompt_secret "CalDAV credentials" "iCloud app-specific password")
GDRIVE_OAUTH_TOKEN=$(prompt_secret "Google Drive OAuth token" "JSON object" "^\{")
OWNER_EMAIL=$(prompt_secret "Owner email" "email address" "@")
OWNER_MOBILE=$(prompt_secret "Owner mobile" "E.164 format +61..." "^\+[0-9]")

# Generate gateway token
GATEWAY_TOKEN=$(openssl rand -hex 32)
log ""
log "Generated gateway token: ${GATEWAY_TOKEN:0:8}..."

# Write .env using printf to avoid shell expansion of secret values
{
    printf 'SLACK_BOT_TOKEN=%s\n' "$SLACK_BOT_TOKEN"
    printf 'TELEGRAM_BOT_TOKEN=%s\n' "$TELEGRAM_BOT_TOKEN"
    printf 'GMAIL_IMAP_PASSWORD=%s\n' "$GMAIL_IMAP_PASSWORD"
    printf 'CALDAV_CREDENTIALS=%s\n' "$CALDAV_CREDENTIALS"
    printf 'GDRIVE_OAUTH_TOKEN=%s\n' "$GDRIVE_OAUTH_TOKEN"
    printf 'OWNER_EMAIL=%s\n' "$OWNER_EMAIL"
    printf 'OWNER_MOBILE=%s\n' "$OWNER_MOBILE"
    printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "$GATEWAY_TOKEN"
} > "$ENV_FILE"

chmod 600 "$ENV_FILE"

log ""
log "Secrets written to $ENV_FILE (mode 600)"
log "Run 'scripts/start.sh' to launch OpenDeclawed."
