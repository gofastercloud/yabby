#!/bin/sh
# life-firewall entrypoint — generates configs from env vars, starts services.
set -eu

log() { echo "[life-firewall] $(date '+%H:%M:%S') $*"; }

LOCAL_USER="${LF_LOCAL_USER:-odc}"
LOCAL_PASS="${LF_LOCAL_PASSWORD:-changeme}"
STALWART_DIR="/opt/stalwart"
TEMPLATES="/etc/life-firewall"

# --- 1. Generate Stalwart config ---
log "Generating Stalwart configuration..."
envsubst < "$TEMPLATES/stalwart.toml.template" > "$STALWART_DIR/etc/config.toml"

# --- 2. Start Stalwart in background, wait for ready ---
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

# --- 3. Create accounts (idempotent) ---
ADMIN_TOKEN="${LF_ADMIN_TOKEN:-$(cat /opt/stalwart/data/.admin-token 2>/dev/null || echo admin)}"
API="http://127.0.0.1:8080/api"
AUTH="Authorization: Bearer $ADMIN_TOKEN"

create_account() {
    local user="$1" pass="$2" name="$3"
    # Check if account exists first
    if curl -sf -H "$AUTH" "$API/account/$user" >/dev/null 2>&1; then
        log "Account '$user' already exists"
        return 0
    fi
    curl -sf -X POST -H "$AUTH" -H "Content-Type: application/json" \
        "$API/account" \
        -d "{\"name\":\"$user\",\"type\":\"individual\",\"secrets\":[\"$pass\"],\"description\":\"$name\"}" \
        >/dev/null 2>&1 && log "Created account '$user'" || log "WARNING: Failed to create account '$user'"
}

create_account "owner" "$(openssl rand -hex 16)" "Owner (sync target)"
create_account "$LOCAL_USER" "$LOCAL_PASS" "OpenClaw Agent"

# --- 4. Generate fetchmail config ---
log "Generating fetchmail configuration..."
FETCHMAILRC="/home/lifefw/.fetchmailrc"
cat > "$FETCHMAILRC" << FMEOF
set no bouncemail
set logfile /dev/stdout
FMEOF

if [ "${LF_GMAIL_ENABLED:-false}" = "true" ]; then
    cat >> "$FETCHMAILRC" << FMEOF

poll imap.gmail.com
  protocol imap
  port 993
  user "${LF_GMAIL_USER}"
  password "${LF_GMAIL_APP_PASSWORD}"
  ssl
  folder INBOX
  keep
  fetchlimit 50
FMEOF
    log "Gmail IMAP sync enabled"
fi

if [ "${LF_ICLOUD_ENABLED:-false}" = "true" ]; then
    cat >> "$FETCHMAILRC" << FMEOF

poll imap.mail.me.com
  protocol imap
  port 993
  user "${LF_ICLOUD_USER}"
  password "${LF_ICLOUD_APP_PASSWORD}"
  ssl
  folder INBOX
  keep
  fetchlimit 50
FMEOF
    log "iCloud IMAP sync enabled"
fi

chmod 600 "$FETCHMAILRC"
chown lifefw:lifefw "$FETCHMAILRC"

# --- 5. Generate vdirsyncer config ---
log "Generating vdirsyncer configuration..."
VDIRCONF="/home/lifefw/.vdirsyncer/config"
mkdir -p /home/lifefw/.vdirsyncer/status
cat > "$VDIRCONF" << VSEOF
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
password = "$(cat /opt/stalwart/data/.owner-pass 2>/dev/null || echo owner)"
VSEOF
    log "Google CalDAV sync enabled"
fi

if [ "${LF_ICLOUD_ENABLED:-true}" = "true" ]; then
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
password = "$(cat /opt/stalwart/data/.owner-pass 2>/dev/null || echo owner)"
VSEOF
    log "iCloud CalDAV sync enabled"
fi

chown -R lifefw:lifefw /home/lifefw/.vdirsyncer

# --- 6. Start supervisor (manages fetchmail + vdirsyncer) ---
# fetchmail with fetchlimit 500 per poll catches up over a few hours.
# No imapsync needed — simpler, fewer deps, same result.
log "Starting fetchmail + vdirsyncer via supervisor..."
exec /usr/bin/supervisord -c /etc/supervisord.conf
