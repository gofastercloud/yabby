#!/bin/sh
# life-firewall entrypoint — config generation, account bootstrap, credential cleanup.
# Runs as root to generate configs and create accounts, then drops to lifefw
# before exec'ing supervisord.
#
# Required env vars (injected from Keychain by start.sh):
#   LF_DOMAIN              — mail domain, e.g. example.com
#   LF_OWNER_EMAIL         — owner mailbox, e.g. admin@example.com
#   LF_ASSISTANT_EMAIL     — assistant mailbox, e.g. assistant@example.com
#
# Optional env vars:
#   RESEND_ENABLED         — "true" (default) | "false". If false, deliver direct via MX.
#   RESEND_API_KEY         — required when RESEND_ENABLED=true
#   LF_ICAL_ICLOUD         — iCal feed URL for iCloud calendar
#   LF_ICAL_GOOGLE         — iCal feed URL for Google calendar
#   LF_ICAL_WORK           — iCal feed URL for work/M365 calendar
#
# Outputs:
#   /data/agent-creds      — LF_AGENT_USER + LF_AGENT_PASSWORD for openclaw to read
#   /data/.dkim-public-key — DKIM public key (print at startup for DNS setup)
set -euo pipefail

log()  { printf '[life-firewall] %s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
warn() { log "WARNING: $*" >&2; }

# ── Validate required env vars ────────────────────────────────────────────
: "${LF_DOMAIN:?LF_DOMAIN must be set (e.g. example.com)}"
: "${LF_OWNER_EMAIL:?LF_OWNER_EMAIL must be set (e.g. admin@example.com)}"
: "${LF_ASSISTANT_EMAIL:?LF_ASSISTANT_EMAIL must be set (e.g. assistant@example.com)}"

RESEND_ENABLED="${RESEND_ENABLED:-true}"

if [ "$RESEND_ENABLED" = "true" ]; then
    : "${RESEND_API_KEY:?RESEND_API_KEY must be set when RESEND_ENABLED=true}"
else
    # Export a placeholder so envsubst in the config template doesn't fail.
    # The direct-MX route ignores RESEND_API_KEY entirely.
    export RESEND_API_KEY="unused"
    warn "RESEND_ENABLED=false — outbound mail will be delivered directly via MX."
    warn "Ensure your sending IP has a clean reputation and valid PTR record."
fi

export RESEND_ENABLED

DATA_DIR="/data"
STALWART_DB="$DATA_DIR/stalwart"
STALWART_BIN="/usr/local/bin/stalwart"
STALWART_CONFIG="/etc/stalwart/config.toml"
CONFIG_TEMPLATE="/etc/stalwart/config.toml.template"
VDIRSYNCER_CONFIG="$DATA_DIR/vdirsyncer.conf"
VDIRSYNCER_STATUS="$DATA_DIR/vdirsyncer-status"
API_BASE="http://127.0.0.1:8080/api"

mkdir -p "$STALWART_DB" "$VDIRSYNCER_STATUS"

# ── Step 1: Admin token ───────────────────────────────────────────────────
# Generated once, stored 0600 on the persistent volume.
# Stalwart uses this as the superadmin bearer token for the REST API.
ADMIN_TOKEN_FILE="$DATA_DIR/.admin-token"
if [ -f "$ADMIN_TOKEN_FILE" ]; then
    ADMIN_TOKEN=$(cat "$ADMIN_TOKEN_FILE")
    log "Loaded existing admin token"
else
    ADMIN_TOKEN=$(openssl rand -hex 32)
    printf '%s' "$ADMIN_TOKEN" > "$ADMIN_TOKEN_FILE"
    chmod 600 "$ADMIN_TOKEN_FILE"
    log "Generated new admin token"
fi
export ADMIN_TOKEN

# ── Step 2: Owner password ────────────────────────────────────────────────
# Owner account = the human's mailbox. Full IMAP + CalDAV + SMTP send.
OWNER_PASS_FILE="$DATA_DIR/.owner-password"
if [ -f "$OWNER_PASS_FILE" ]; then
    OWNER_PASS=$(cat "$OWNER_PASS_FILE")
    log "Loaded existing owner password"
else
    OWNER_PASS=$(openssl rand -hex 24)
    printf '%s' "$OWNER_PASS" > "$OWNER_PASS_FILE"
    chmod 600 "$OWNER_PASS_FILE"
    log "Generated new owner password"
    log "Owner password written to $OWNER_PASS_FILE"
fi

# ── Step 3: Agent password ────────────────────────────────────────────────
# Agent account = OpenClaw reads mail/calendar here. Read-only IMAP + CalDAV.
# Password auto-generated; never an upstream credential.
AGENT_PASS_FILE="$DATA_DIR/.agent-password"
if [ -f "$AGENT_PASS_FILE" ]; then
    AGENT_PASS=$(cat "$AGENT_PASS_FILE")
    log "Loaded existing agent password"
else
    AGENT_PASS=$(openssl rand -hex 24)
    printf '%s' "$AGENT_PASS" > "$AGENT_PASS_FILE"
    chmod 600 "$AGENT_PASS_FILE"
    log "Generated new agent password"
fi
export AGENT_PASS

# Write agent credentials to /data/agent-creds so start.sh can inject them
# into the openclaw-gateway container without any upstream credential exposure.
AGENT_CREDS="$DATA_DIR/agent-creds"
printf 'LF_AGENT_USER=%s\nLF_AGENT_PASSWORD=%s\n' \
    "$LF_ASSISTANT_EMAIL" "$AGENT_PASS" > "$AGENT_CREDS"
chmod 640 "$AGENT_CREDS"
chown lifefw:lifefw "$AGENT_CREDS"
log "Agent credentials written to $AGENT_CREDS"

# ── Step 4: DKIM key pair ─────────────────────────────────────────────────
# RSA-2048 private key for signing outbound mail.
# The public key is written to /data/.dkim-public-key — publish it as:
#   DNS TXT  mail._domainkey.${LF_DOMAIN}  "v=DKIM1; k=rsa; p=<public-key>"
# Rotate by deleting /data/.dkim-private-key.pem and restarting.
DKIM_KEY_FILE="$DATA_DIR/.dkim-private-key.pem"
DKIM_PUB_FILE="$DATA_DIR/.dkim-public-key"

if [ ! -f "$DKIM_KEY_FILE" ]; then
    log "Generating DKIM RSA-2048 key pair..."
    openssl genrsa -out "$DKIM_KEY_FILE" 2048 2>/dev/null
    chmod 600 "$DKIM_KEY_FILE"
    log "DKIM private key written to $DKIM_KEY_FILE"
fi

# Always regenerate the public key file so it's available for DNS setup.
openssl rsa -in "$DKIM_KEY_FILE" -pubout 2>/dev/null \
    | grep -v "^-" | tr -d '\n' > "$DKIM_PUB_FILE"
chmod 644 "$DKIM_PUB_FILE"
chown lifefw:lifefw "$DKIM_KEY_FILE" "$DKIM_PUB_FILE"

log "DKIM public key (publish as DNS TXT at mail._domainkey.${LF_DOMAIN}):"
printf '  v=DKIM1; k=rsa; p=%s\n' "$(cat "$DKIM_PUB_FILE")" >&2

export DKIM_KEY_FILE STALWART_DB

# ── Step 5: Render Stalwart config from template ──────────────────────────
log "Rendering Stalwart config..."
envsubst < "$CONFIG_TEMPLATE" > "$STALWART_CONFIG"
chown lifefw:lifefw "$STALWART_CONFIG"

# ── Step 6: Start Stalwart (bootstrap instance) ───────────────────────────
# We run a temporary Stalwart instance to create accounts via the REST API.
# supervisord will start the persistent instance after this script exits.
log "Starting Stalwart (bootstrap)..."
su -s /bin/sh lifefw -c "$STALWART_BIN --config $STALWART_CONFIG" &
STALWART_PID=$!

STALWART_READY=0
for i in $(seq 1 60); do
    if curl -sf http://127.0.0.1:8080/healthz/live >/dev/null 2>&1; then
        STALWART_READY=1
        log "Stalwart ready after ${i}s"
        break
    fi
    sleep 1
done

if [ "$STALWART_READY" -eq 0 ]; then
    die "Stalwart failed to become healthy within 60s (PID $STALWART_PID)"
fi

# ── Helper: create Stalwart account if absent ─────────────────────────────
create_account() {
    local email="$1" password="$2" description="$3"

    HTTP_STATUS=$(curl -sf \
        -H "Authorization: Bearer $ADMIN_TOKEN" \
        "$API_BASE/principal/$email" \
        -o /dev/null -w '%{http_code}' 2>/dev/null || printf '000')

    if [ "$HTTP_STATUS" = "200" ]; then
        log "Account already exists: $email"
        return 0
    fi

    log "Creating account: $email ($description)"
    PAYLOAD=$(printf '{"name":"%s","type":"individual","secrets":["%s"],"description":"%s","quota":0}' \
        "$email" "$password" "$description")
    HTTP_STATUS=$(printf '%s' "$PAYLOAD" | curl -sf \
        -X POST \
        -H "Authorization: Bearer $ADMIN_TOKEN" \
        -H "Content-Type: application/json" \
        "$API_BASE/principal" \
        -d @- \
        -o /dev/null -w '%{http_code}' 2>/dev/null || printf '000')
    case "$HTTP_STATUS" in
        200|201) log "Account created: $email" ;;
        *) die "Failed to create account $email (HTTP $HTTP_STATUS)" ;;
    esac
}

# ── Step 7: Create owner account ──────────────────────────────────────────
create_account "$LF_OWNER_EMAIL" "$OWNER_PASS" "Owner — full access"

# ── Step 8: Create assistant account ──────────────────────────────────────
create_account "$LF_ASSISTANT_EMAIL" "$AGENT_PASS" "OpenClaw assistant — read-only"

# Grant assistant read access to owner's mailbox via Stalwart ACL.
# "read" permission: IMAP list + fetch, CalDAV read. No write/delete/admin.
log "Applying assistant ACL on owner mailbox..."
ACL_PAYLOAD=$(printf '{"acl":[{"identity":"%s","permissions":["read"]}]}' "$LF_ASSISTANT_EMAIL")
HTTP_STATUS=$(curl -sf \
    -X PATCH \
    -H "Authorization: Bearer $ADMIN_TOKEN" \
    -H "Content-Type: application/json" \
    "$API_BASE/principal/$LF_OWNER_EMAIL" \
    -d "$ACL_PAYLOAD" \
    -o /dev/null -w '%{http_code}' 2>/dev/null || printf '000')
case "$HTTP_STATUS" in
    200|204) log "ACL applied" ;;
    *) warn "ACL patch returned HTTP $HTTP_STATUS — verify assistant permissions manually" ;;
esac

# ── Step 9: Build vdirsyncer config ───────────────────────────────────────
# Generate a pair block for each iCal URL that is present. Skip providers
# that aren't configured — don't write blocks with empty URLs.
ICAL_COUNT=0

log "Building vdirsyncer config..."
cat > "$VDIRSYNCER_CONFIG" << VSEOF
[general]
status_path = "$VDIRSYNCER_STATUS"

VSEOF

# append_ical_pair NAME URL
# Writes a pair block that syncs an HTTP iCal feed into Stalwart CalDAV
# under a named sub-calendar of the assistant account.
append_ical_pair() {
    local name="$1" url="$2"
    local caldav_url="http://127.0.0.1:8080/dav/${LF_ASSISTANT_EMAIL}/calendar/${name}/"

    cat >> "$VDIRSYNCER_CONFIG" << VSEOF
[pair ${name}_cal]
a = "${name}_remote"
b = "${name}_local"
collections = null
conflict_resolution = "a wins"

[storage ${name}_remote]
type = "http"
url = "$url"

[storage ${name}_local]
type = "caldav"
url = "$caldav_url"
username = "$LF_ASSISTANT_EMAIL"
password = "$AGENT_PASS"

VSEOF
    ICAL_COUNT=$((ICAL_COUNT + 1))
    log "vdirsyncer: configured feed '${name}'"
}

[ -n "${LF_ICAL_ICLOUD:-}" ] && append_ical_pair "icloud" "$LF_ICAL_ICLOUD"
[ -n "${LF_ICAL_GOOGLE:-}" ] && append_ical_pair "google" "$LF_ICAL_GOOGLE"
[ -n "${LF_ICAL_WORK:-}"   ] && append_ical_pair "work"   "$LF_ICAL_WORK"

chmod 600 "$VDIRSYNCER_CONFIG"
chown lifefw:lifefw "$VDIRSYNCER_CONFIG"

# Write count to disk so supervisord's vdirsyncer-cron can check it.
printf '%d' "$ICAL_COUNT" > "$DATA_DIR/.ical-configured"
chown lifefw:lifefw "$DATA_DIR/.ical-configured"

if [ "$ICAL_COUNT" -eq 0 ]; then
    log "No iCal URLs configured — vdirsyncer cron will idle"
else
    log "vdirsyncer: $ICAL_COUNT feed(s) configured"
fi

# ── Step 10: Stop bootstrap Stalwart ─────────────────────────────────────
# supervisord will start a fresh managed instance. Kill cleanly and wait
# for the RocksDB lock to release before handing off.
log "Stopping bootstrap Stalwart (PID $STALWART_PID)..."
kill "$STALWART_PID" 2>/dev/null || true
wait "$STALWART_PID" 2>/dev/null || true
sleep 2  # allow RocksDB lock file to clear

# ── Step 11: Unset all upstream credentials ───────────────────────────────
# No child process inherits secret values from this point forward.
# The agent-creds file on the volume is the only credential handoff.
unset RESEND_API_KEY
unset LF_ICAL_ICLOUD LF_ICAL_GOOGLE LF_ICAL_WORK
unset ADMIN_TOKEN
unset OWNER_PASS AGENT_PASS
unset DKIM_KEY_FILE

log "Credentials cleared — handing off to supervisord"

# ── Step 12: Exec supervisord as lifefw ───────────────────────────────────
# supervisord manages stalwart + vdirsyncer-cron. Both run as lifefw (UID 1000).
exec su -s /bin/sh lifefw -c \
    "exec /usr/bin/supervisord -n -c /etc/supervisor/conf.d/life-firewall.conf"
