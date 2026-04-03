#!/usr/bin/env bash
# Install a launchd agent that runs health-check.sh every 5 minutes.
# On failure, sends a Slack notification if SLACK_WEBHOOK_URL is set in ~/.openclaw/.env.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PLIST_NAME="com.opendeclawed.healthcheck"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_NAME}.plist"
WRAPPER="$PROJECT_DIR/scripts/health-check-cron.sh"

# Create the wrapper script that runs health check and alerts on failure
cat > "$WRAPPER" << 'WRAPEOF'
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$HOME/.openclaw}"
LOG="/tmp/opendeclawed-healthcheck.log"

# Source .env for SLACK_WEBHOOK_URL if available
if [ -f "$OPENCLAW_CONFIG_DIR/.env" ]; then
    SLACK_WEBHOOK_URL=$(grep '^SLACK_WEBHOOK_URL=' "$OPENCLAW_CONFIG_DIR/.env" 2>/dev/null | cut -d= -f2- || true)
fi

# Run health check
if ! "$SCRIPT_DIR/health-check.sh" > "$LOG" 2>&1; then
    FAILURES=$(grep FAIL "$LOG" | head -5)

    # Alert via Slack webhook if configured
    if [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
        PAYLOAD=$(printf '{"text":"OpenDeclawed health check failed:\n```\n%s\n```"}' "$FAILURES")
        curl -sf -X POST -H 'Content-Type: application/json' -d "$PAYLOAD" "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 || true
    fi

    echo "$(date '+%Y-%m-%d %H:%M:%S') FAIL" >> /tmp/opendeclawed-healthcheck-history.log
else
    echo "$(date '+%Y-%m-%d %H:%M:%S') OK" >> /tmp/opendeclawed-healthcheck-history.log
fi
WRAPEOF
chmod +x "$WRAPPER"

# Create launchd plist
cat > "$PLIST_PATH" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_NAME}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${WRAPPER}</string>
    </array>
    <key>StartInterval</key>
    <integer>300</integer>
    <key>StandardOutPath</key>
    <string>/tmp/opendeclawed-cron.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/opendeclawed-cron.log</string>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>
EOF

launchctl load "$PLIST_PATH"
echo "[cron] Installed health check agent: every 5 minutes"
echo "[cron] Plist: $PLIST_PATH"
echo "[cron] Add SLACK_WEBHOOK_URL to ~/.openclaw/.env for failure alerts"
