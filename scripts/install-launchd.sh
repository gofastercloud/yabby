#!/usr/bin/env bash
# scripts/install-launchd.sh — Generate and install launchd agents for OpenDeclawed.
#
# Generates personalised plist files from templates, using the actual paths of
# this installation. Installs them to ~/Library/LaunchAgents/ and loads them.
#
# Run this once after initial setup, and again after moving the project directory.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs/opendeclawed"

# Detect the shell PATH that includes Homebrew (needed for launchd which has minimal PATH)
BREW_PREFIX="$(brew --prefix 2>/dev/null || echo '/opt/homebrew')"
LAUNCHD_PATH="${BREW_PREFIX}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

printf "\n${BOLD}=== OpenDeclawed — launchd Agent Installer ===${RESET}\n\n"

mkdir -p "$LAUNCH_AGENTS_DIR"
mkdir -p "$LOG_DIR"

# ── Helper: write a plist from a heredoc ──────────────────────────────────────
write_plist() {
  local label="$1"
  local content="$2"
  local dest="${LAUNCH_AGENTS_DIR}/${label}.plist"

  printf "%s" "$content" > "$dest"
  info "Written: ${dest}"

  # Unload if already loaded (idempotent re-install)
  launchctl unload "$dest" 2>/dev/null || true
  launchctl load -w "$dest"
  ok "Loaded: ${label}"
}

# ── 1. com.opendeclawed.start ─────────────────────────────────────────────────
# Runs start.sh at login. KeepAlive=false: start.sh exits after launching the
# Docker stack, so launchd should not restart it.
write_plist "com.opendeclawed.start" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.start</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/start.sh</string>
    </array>

    <!-- Run at login -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Do not restart after exit — start.sh is a one-shot launcher -->
    <key>KeepAlive</key>
    <false/>

    <!-- Homebrew PATH so ollama, docker, tailscale are found -->
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/start.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/start.log</string>
</dict>
</plist>"

# ── 2. com.opendeclawed.health ────────────────────────────────────────────────
# 5-minute health monitoring. Sends Slack/Telegram alerts on failure.
write_plist "com.opendeclawed.health" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.health</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/health-check.sh</string>
    </array>

    <!-- Run every 5 minutes -->
    <key>StartInterval</key>
    <integer>300</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/health.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/health.log</string>
</dict>
</plist>"

# ── 3. com.opendeclawed.backup ────────────────────────────────────────────────
# Hourly restic backup at :00 of every hour.
write_plist "com.opendeclawed.backup" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.backup</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/backup.sh</string>
    </array>

    <!-- Every hour on the hour -->
    <key>StartCalendarInterval</key>
    <dict>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/backup.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/backup.log</string>
</dict>
</plist>"

# ── 4. com.opendeclawed.tailscale ─────────────────────────────────────────────
# Ensures Tailscale is up at login. --advertise-exit-node is conditional.
# Check config to decide whether to add the flag.
CONFIG_FILE="${HOME}/.opendeclawed/config"
TAILSCALE_EXIT_NODE="false"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE" 2>/dev/null || true
fi

if [[ "${TAILSCALE_EXIT_NODE:-false}" == "true" ]]; then
  TS_ARGS="tailscale up --advertise-exit-node --accept-routes"
  info "Tailscale will advertise as exit node (TAILSCALE_EXIT_NODE=true)"
else
  TS_ARGS="tailscale up --accept-routes"
  info "Tailscale will NOT advertise as exit node (set TAILSCALE_EXIT_NODE=true to change)"
fi

write_plist "com.opendeclawed.tailscale" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.tailscale</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>${TS_ARGS}</string>
    </array>

    <!-- Run at login -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Do not restart — tailscale up is a one-shot command -->
    <key>KeepAlive</key>
    <false/>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/tailscale.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/tailscale.log</string>
</dict>
</plist>"

# ── 5. com.opendeclawed.resend-inbound ────────────────────────────────────────
# Every 5 minutes: poll Resend for newly received emails and drop them into the
# maildir at ~/.opendeclawed/inbox/new. OpenClaw reads from there.
write_plist "com.opendeclawed.resend-inbound" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.resend-inbound</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/resend-inbound-poll.sh</string>
    </array>

    <key>StartInterval</key>
    <integer>300</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>
</dict>
</plist>"

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Installed Agents ===${RESET}\n"
printf "  com.opendeclawed.start          — runs start.sh at login\n"
printf "  com.opendeclawed.health         — health check every 5 minutes\n"
printf "  com.opendeclawed.backup         — restic backup every hour\n"
printf "  com.opendeclawed.tailscale      — tailscale up at login\n"
printf "  com.opendeclawed.resend-inbound — Resend inbound poll every 5 minutes\n"
printf "\n${BOLD}Logs:${RESET} %s\n" "$LOG_DIR"
printf "\n${BOLD}To check status:${RESET}\n"
printf "  launchctl list | grep opendeclawed\n"
printf "\n${BOLD}To unload all agents:${RESET}\n"
printf "  for plist in %s/com.opendeclawed.*.plist; do launchctl unload \"\$plist\"; done\n" \
  "$LAUNCH_AGENTS_DIR"
printf "\n${GREEN}${BOLD}launchd agents installed and loaded.${RESET}\n\n"
