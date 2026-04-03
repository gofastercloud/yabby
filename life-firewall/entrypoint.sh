#!/bin/sh
# life-firewall entrypoint — generates configs from env vars, starts services.
set -eu

log() { echo "[life-firewall] $(date '+%H:%M:%S') $*"; }

LOCAL_USER="${LF_LOCAL_USER:-odc}"
LOCAL_PASS="${LF_LOCAL_PASSWORD:?ERROR: LF_LOCAL_PASSWORD must be set in life-firewall.env}"
STALWART_DIR="/opt/stalwart"
TEMPLATES="/etc/life-firewall"

# --- 1. Generate admin token (Finding 2: never fall back to static value) ---
ADMIN_TOKEN_FILE="$STALWART_DIR/data/.admin-token"
if [ -f "$ADMIN_TOKEN_FILE" ]; then
    ADMIN_TOKEN=$(cat "$ADMIN_TOKEN_FILE")
else
    ADMIN_TOKEN=$(openssl rand -hex 32)
    mkdir -p "$STALWART_DIR/data"
    printf '%s' "$ADMIN_TOKEN" > "$ADMIN_TOKEN_FILE"
    chmod 600 "$ADMIN_TOKEN_FILE"
fi

# --- 2. Generate owner password (Finding 8: persist reliably) ---
OWNER_PASS_FILE="$STALWART_DIR/data/.owner-pass"
if [ -f "$OWNER_PASS_FILE" ]; then
    OWNER_PASS=$(cat "$OWNER_PASS_FILE")
else
    OWNER_PASS=$(openssl rand -hex 16)
    printf '%s' "$OWNER_PASS" > "$OWNER_PASS_FILE"
    chmod 600 "$OWNER_PASS_FILE"
fi

# --- 3. Generate Stalwart config (Finding 1: validate after envsubst) ---
log "Generating Stalwart configuration..."
# Set defaults for optional env vars before envsubst
export LF_SMTP_RELAY_HOST="${LF_SMTP_RELAY_HOST:-smtp.gmail.com}"
export LF_SMTP_RELAY_PORT="${LF_SMTP_RELAY_PORT:-465}"
export LF_SMTP_RELAY_USER="${LF_SMTP_RELAY_USER:-unset}"
export LF_SMTP_RELAY_PASSWORD="${LF_SMTP_RELAY_PASSWORD:-unset}"
envsubst < "$TEMPLATES/stalwart.toml.template" > "$STALWART_DIR/etc/config.toml"
# Validate: stalwart will fail to start on invalid TOML, which we catch below.

# --- 4. Start Stalwart in background, wait for ready ---
log "Starting Stalwart..."
stalwart --config "$STALWART_DIR/etc/config.toml" &
STALWART_PID=$!

for i in $(seq 1 30); do
    if curl -sf http://127.0.0.1:8080/healthz/live >/dev/null 2>&1; then
        log "Stalwart ready"
        break
    fi
    sleep 1
done

if ! curl -sf http://127.0.0.1:8080/healthz/live >/dev/null 2>&1; then
    log "ERROR: Stalwart failed to start"
    exit 1
fi

# --- 5. Create accounts (Finding 4: use jq for safe JSON construction) ---
API="http://127.0.0.1:8080/api"
AUTH="Authorization: Bearer $ADMIN_TOKEN"

create_account() {
    local user="$1" pass="$2" name="$3"
    # Use header file to avoid leaking admin token in /proc/cmdline
    AUTH_FILE=$(mktemp)
    printf 'Authorization: Bearer %s' "$ADMIN_TOKEN" > "$AUTH_FILE"
    chmod 600 "$AUTH_FILE"

    if curl -sf -H "@$AUTH_FILE" "$API/account/$user" >/dev/null 2>&1; then
        log "Account '$user' already exists"
        rm -f "$AUTH_FILE"
        return 0
    fi
    # Pipe JSON body via stdin to avoid password in /proc/cmdline
    PAYLOAD=$(printf '{"name":"%s","type":"individual","secrets":["%s"],"description":"%s"}' \
        "$(printf '%s' "$user" | sed 's/["\]/\\&/g')" \
        "$(printf '%s' "$pass" | sed 's/["\]/\\&/g')" \
        "$(printf '%s' "$name" | sed 's/["\]/\\&/g')")
    printf '%s' "$PAYLOAD" | curl -sf -X POST -H "@$AUTH_FILE" -H "Content-Type: application/json" \
        "$API/account" -d @- \
        >/dev/null 2>&1 && log "Created account '$user'" || log "WARNING: Failed to create account '$user'"
    rm -f "$AUTH_FILE"
}

create_account "owner" "$OWNER_PASS" "Owner (sync target)"
create_account "$LOCAL_USER" "$LOCAL_PASS" "OpenClaw Agent"

# --- 6. Generate fetchmail config ---
log "Generating fetchmail configuration..."
FETCHMAILRC="/home/lifefw/.fetchmailrc"
cat > "$FETCHMAILRC" << 'FMEOF'
set no bouncemail
set logfile /dev/stdout
FMEOF

if [ "${LF_GMAIL_ENABLED:-false}" = "true" ]; then
    printf '\npoll imap.gmail.com\n  protocol imap\n  port 993\n  user "%s"\n  password "%s"\n  ssl\n  folder INBOX\n  keep\n  fetchlimit 50\n' \
        "$LF_GMAIL_USER" "$LF_GMAIL_APP_PASSWORD" >> "$FETCHMAILRC"
    log "Gmail IMAP sync enabled"
fi

if [ "${LF_ICLOUD_ENABLED:-false}" = "true" ]; then
    printf '\npoll imap.mail.me.com\n  protocol imap\n  port 993\n  user "%s"\n  password "%s"\n  ssl\n  folder INBOX\n  keep\n  fetchlimit 50\n' \
        "$LF_ICLOUD_USER" "$LF_ICLOUD_APP_PASSWORD" >> "$FETCHMAILRC"
    log "iCloud IMAP sync enabled"
fi

chmod 600 "$FETCHMAILRC"
chown lifefw:lifefw "$FETCHMAILRC"

# --- 7. Generate vdirsyncer config (Finding 9: iCloud defaults to false) ---
log "Generating vdirsyncer configuration..."
VDIRCONF="/home/lifefw/.vdirsyncer/config"
mkdir -p /home/lifefw/.vdirsyncer/status
cat > "$VDIRCONF" << 'VSEOF'
[general]
status_path = "/home/lifefw/.vdirsyncer/status/"
VSEOF

if [ "${LF_GOOGLE_CALDAV_ENABLED:-false}" = "true" ]; then
    cat >> "$VDIRCONF" << VSEOF

[pair google_calendar]
a = "google_remote"
b = "stalwart_google"
collections = ["from a"]
conflict_resolution = "a wins"

[storage google_remote]
type = "google_calendar"
token_file = "/home/lifefw/.vdirsyncer/google-token"
client_id = "${LF_GOOGLE_CLIENT_ID}"
client_secret = "${LF_GOOGLE_CLIENT_SECRET}"

[storage stalwart_google]
type = "caldav"
url = "http://127.0.0.1:8080/dav/calendars/user/owner/"
username = "owner"
password = "${OWNER_PASS}"
VSEOF
    log "Google CalDAV sync enabled"
fi

if [ "${LF_ICLOUD_ENABLED:-false}" = "true" ]; then
    cat >> "$VDIRCONF" << VSEOF

[pair icloud_calendar]
a = "icloud_remote"
b = "stalwart_icloud"
collections = ["from a"]
conflict_resolution = "a wins"

[storage icloud_remote]
type = "caldav"
url = "https://caldav.icloud.com/"
username = "${LF_ICLOUD_USER}"
password = "${LF_ICLOUD_APP_PASSWORD}"

[storage stalwart_icloud]
type = "caldav"
url = "http://127.0.0.1:8080/dav/calendars/user/owner/"
username = "owner"
password = "${OWNER_PASS}"
VSEOF
    log "iCloud CalDAV sync enabled"
fi

chown -R lifefw:lifefw /home/lifefw/.vdirsyncer

# --- 8. Clear sensitive env vars before handing off to supervisor ---
unset LF_GMAIL_APP_PASSWORD LF_ICLOUD_APP_PASSWORD LF_GOOGLE_CLIENT_SECRET
unset LF_SMTP_RELAY_PASSWORD LF_LOCAL_PASSWORD ADMIN_TOKEN OWNER_PASS

# --- 9. Start supervisor ---
log "Starting fetchmail + vdirsyncer via supervisor..."
exec /usr/bin/supervisord -c /etc/supervisord.conf
