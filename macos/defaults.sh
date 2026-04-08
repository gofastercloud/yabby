#!/usr/bin/env bash
# macos/defaults.sh — macOS system configuration for a headless server Mac.
# Run once during initial setup. Requires sudo for system-level settings.
# Most settings take effect immediately; a reboot is recommended after.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
prompt(){ printf "${BOLD}%s${RESET} " "$*"; }

printf "\n${BOLD}=== OpenDeclawed — macOS Server Defaults ===${RESET}\n\n"
printf "This script configures macOS for headless, always-on server operation.\n"
printf "Sudo is required for system-level settings.\n\n"

# Verify we're on macOS
[[ "$(uname)" == "Darwin" ]] || { echo "This script is macOS only."; exit 1; }

# Pre-flight: request sudo credentials once
sudo -v
# Extend sudo timeout in background throughout the script
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &
SUDO_KEEPALIVE_PID=$!
trap 'kill $SUDO_KEEPALIVE_PID 2>/dev/null || true' EXIT

# ── Hostname ──────────────────────────────────────────────────────────────────
info "Hostname configuration"
CURRENT_HOST="$(scutil --get HostName 2>/dev/null || hostname -s)"
prompt "Enter desired hostname [${CURRENT_HOST}]:"
read -r NEW_HOST
NEW_HOST="${NEW_HOST:-$CURRENT_HOST}"
if [[ "$NEW_HOST" != "$CURRENT_HOST" ]]; then
  sudo scutil --set HostName "$NEW_HOST"
  sudo scutil --set LocalHostName "$NEW_HOST"
  sudo scutil --set ComputerName "$NEW_HOST"
  ok "Hostname set to: ${NEW_HOST}"
else
  ok "Hostname unchanged: ${CURRENT_HOST}"
fi

# ── Timezone ──────────────────────────────────────────────────────────────────
info "Timezone configuration"
CURRENT_TZ="$(systemsetup -gettimezone 2>/dev/null | awk '{print $NF}' || echo 'UTC')"
printf "Current timezone: %s\n" "$CURRENT_TZ"
printf "Common options: UTC, America/New_York, America/Los_Angeles, Europe/London,\n"
printf "                Australia/Sydney, Asia/Tokyo, Asia/Singapore\n"
prompt "Enter timezone [${CURRENT_TZ}]:"
read -r NEW_TZ
NEW_TZ="${NEW_TZ:-$CURRENT_TZ}"
sudo systemsetup -settimezone "$NEW_TZ" 2>/dev/null \
  || warn "Failed to set timezone — check: sudo systemsetup -listtimezones"
ok "Timezone: ${NEW_TZ}"

# ── Power management ──────────────────────────────────────────────────────────
info "Configuring power management for always-on operation..."

# Never sleep on AC power
sudo pmset -c sleep 0
ok "Sleep disabled on AC power"

# Never spin down disks on AC power
sudo pmset -c disksleep 0
ok "Disk sleep disabled"

# Display sleep: 60 minutes (not 0 — lets the display rest without affecting services)
sudo pmset -c displaysleep 60
ok "Display sleep set to 60 minutes"

# Auto-restart after power failure or kernel panic
sudo pmset -a autorestart 1
ok "Auto-restart on power failure enabled"

# Wake for network access (so remote SSH, Tailscale work after display sleep)
sudo pmset -c womp 1
ok "Wake on network access enabled"

# ── Screensaver ───────────────────────────────────────────────────────────────
info "Disabling screensaver..."
defaults write com.apple.screensaver idleTime 0
ok "Screensaver disabled"

# ── Performance & Background Services ────────────────────────────────────────
# App Nap throttles background processes. Unacceptable for a server.
info "Disabling App Nap..."
defaults write NSGlobalDomain NSAppSleepDisabled -bool true
ok "App Nap disabled"

# Don't restore window state on relaunch (saves memory)
info "Disabling window state restoration..."
defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows -bool false
ok "Window state restoration disabled"

# Disable automatic termination of backgrounded apps
defaults write NSGlobalDomain NSDisableAutomaticTermination -bool true
ok "Automatic app termination disabled"

# Disable all animations (nothing to render on a headless server)
info "Disabling animations..."
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain NSScrollAnimationEnabled           -bool false
defaults write com.apple.dock expose-animation-duration          -float 0.1
defaults write com.apple.finder DisableAllAnimations             -bool true
ok "Animations disabled"

# ── Security ──────────────────────────────────────────────────────────────────
info "Enabling firewall + stealth mode..."
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on   2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on   2>/dev/null || true
ok "Firewall enabled (stealth mode on)"

# ── Telemetry & Analytics ─────────────────────────────────────────────────────
info "Disabling telemetry, analytics, and Siri..."
DIAG_PLIST="/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist"
[[ -f "$DIAG_PLIST" ]] && sudo defaults write "$DIAG_PLIST" AutoSubmit -bool false 2>/dev/null || true
defaults write com.apple.SubmitDiagInfo AutoSubmit -bool false 2>/dev/null || true
defaults write com.apple.assistant.support "Assistant Enabled" -bool false 2>/dev/null || true
defaults write com.apple.Siri SiriEnabled       -bool false 2>/dev/null || true
defaults write com.apple.Siri StatusMenuVisible -bool false 2>/dev/null || true
ok "Telemetry, analytics, and Siri disabled"

# ── Crash reporter ────────────────────────────────────────────────────────────
# Suppress crash reporter UI dialogs — let them log silently
info "Disabling crash reporter UI dialogs..."
defaults write com.apple.CrashReporter DialogType none
ok "Crash reporter dialogs disabled"

# ── Notification Centre ───────────────────────────────────────────────────────
# Disable Notification Center (server doesn't need it; saves CPU wake-ups)
info "Disabling Notification Centre..."
launchctl unload -w /System/Library/LaunchAgents/com.apple.notificationcenterui.plist \
  2>/dev/null || true
ok "Notification Centre disabled (or already disabled)"

# ── Keyboard ──────────────────────────────────────────────────────────────────
# Fast key repeat — essential for comfortable SSH sessions
info "Configuring keyboard for remote use..."
defaults write NSGlobalDomain KeyRepeat        -int 1   # ~15ms between repeats
defaults write NSGlobalDomain InitialKeyRepeat -int 10  # ~150ms delay before repeat
defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
ok "Key repeat configured (fast, no press-and-hold)"

# ── Bonjour advertising ───────────────────────────────────────────────────────
# Stop advertising unnecessary services via mDNS
info "Disabling unnecessary Bonjour service advertising..."
sudo defaults write /Library/Preferences/com.apple.mDNSResponder NoMulticastAdvertisements -bool true
ok "Multicast mDNS advertising disabled"

# ── FileVault check ───────────────────────────────────────────────────────────
info "Checking FileVault status..."
FV_STATUS="$(fdesetup status 2>/dev/null | head -1 || echo 'unknown')"
if echo "$FV_STATUS" | grep -qi "on"; then
  ok "FileVault is ON — full disk encryption active"
else
  printf "\n${RED}${BOLD}WARNING: FileVault is NOT enabled.${RESET}\n"
  printf "For a server with sensitive data, enable it:\n"
  printf "  System Settings → Privacy & Security → FileVault → Turn On\n"
  printf "Or via CLI: sudo fdesetup enable\n\n"
fi

# ── DNS reminder ─────────────────────────────────────────────────────────────
printf "\n${YELLOW}${BOLD}Note:${RESET} After the stack starts, set system DNS to 127.0.0.1 (Blocky):\n"
printf "  System Settings → Network → [interface] → DNS → add 127.0.0.1\n"
printf "  Or: networksetup -setdnsservers <interface> 127.0.0.1\n"
printf "  (List interfaces: networksetup -listallnetworkservices)\n\n"

printf "${GREEN}${BOLD}macOS defaults applied.${RESET}\n"
printf "A reboot is recommended to ensure all settings take effect.\n\n"
