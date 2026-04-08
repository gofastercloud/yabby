#!/usr/bin/env bash
# bootstrap.sh — OpenDeclawed pre-install bootstrap.
#
# Run this FIRST, directly on the Mac Mini (keyboard/display attached).
# It configures macOS for headless server operation and enables SSH with
# password authentication so you can complete the full install remotely.
#
# After this script completes, SSH in from your MacBook and run install.sh.
# The wizard will disable password auth and set up key-only SSH at the end.
#
# Usage (fresh machine, sitting at keyboard):
#   curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/bootstrap.sh | bash
#   # or after download:
#   bash bootstrap.sh
#
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[ OK ]${RESET}  %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
section() { printf "\n${CYAN}${BOLD}── %s ──${RESET}\n" "$*"; }

# ── Preflight ─────────────────────────────────────────────────────────────────

printf "\n${BOLD}${CYAN}"
printf " ██████╗ ██████╗  ██████╗ ██████╗ ████████╗███████╗████████╗██████╗  █████╗ ██████╗ \n"
printf " ██╔══██╗██╔══██╗██╔═══██╗██╔══██╗╚══██╔══╝██╔════╝╚══██╔══╝██╔══██╗██╔══██╗██╔══██╗\n"
printf " ██████╔╝██║  ██║██║   ██║██████╔╝   ██║   ███████╗   ██║   ██████╔╝███████║██████╔╝\n"
printf " ██╔══██╗██║  ██║██║   ██║██╔═══╝    ██║   ╚════██║   ██║   ██╔══██╗██╔══██║██╔═══╝ \n"
printf " ██████╔╝██████╔╝╚██████╔╝██║        ██║   ███████║   ██║   ██║  ██║██║  ██║██║     \n"
printf " ╚═════╝ ╚═════╝  ╚═════╝ ╚═╝        ╚═╝   ╚══════╝   ╚═╝   ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     \n"
printf "${RESET}\n"
printf "${BOLD}Pre-install Bootstrap${RESET} — macOS server defaults + SSH access\n\n"

[[ "$(uname)" == "Darwin" ]] || die "macOS only."

# macOS version check (>= 14 / Sonoma)
SW_VERS=$(sw_vers -productVersion)
MAJOR=$(echo "$SW_VERS" | cut -d. -f1)
[[ "$MAJOR" -ge 14 ]] || die "macOS 14 (Sonoma) or later required. Found: $SW_VERS"
ok "macOS $SW_VERS"

# Apple Silicon check
ARCH=$(uname -m)
if [[ "$ARCH" != "arm64" ]]; then
  warn "Intel Mac detected. OpenDeclawed is optimised for Apple Silicon (MLX)."
  printf "Continue anyway? [y/N] "; read -r CONT
  [[ "${CONT,,}" == "y" ]] || { info "Aborted."; exit 0; }
fi

# Sudo keepalive: request once, refresh in background
info "This script requires sudo for system-level settings."
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &
SUDO_PID=$!
trap 'kill "$SUDO_PID" 2>/dev/null || true' EXIT

CURRENT_USER="$(id -un)"
ok "Running as: $CURRENT_USER"

# ── Hostname ──────────────────────────────────────────────────────────────────
section "Hostname"

CURRENT_HOST=$(scutil --get HostName 2>/dev/null || hostname -s)
printf "Current hostname: %s\n" "$CURRENT_HOST"
printf "Enter desired hostname [%s]: " "$CURRENT_HOST"
read -r NEW_HOST
NEW_HOST="${NEW_HOST:-$CURRENT_HOST}"
if [[ "$NEW_HOST" != "$CURRENT_HOST" ]]; then
  sudo scutil --set HostName       "$NEW_HOST"
  sudo scutil --set LocalHostName  "$NEW_HOST"
  sudo scutil --set ComputerName   "$NEW_HOST"
  ok "Hostname → $NEW_HOST"
else
  ok "Hostname unchanged: $CURRENT_HOST"
fi

# ── Timezone ──────────────────────────────────────────────────────────────────
section "Timezone"

CURRENT_TZ=$(systemsetup -gettimezone 2>/dev/null | awk '{print $NF}' || echo "UTC")
printf "Current timezone: %s\n" "$CURRENT_TZ"
printf "Examples: UTC  America/New_York  America/Los_Angeles  Europe/London\n"
printf "          Australia/Sydney  Asia/Singapore  Asia/Tokyo\n"
printf "Enter timezone [%s]: " "$CURRENT_TZ"
read -r NEW_TZ
NEW_TZ="${NEW_TZ:-$CURRENT_TZ}"
sudo systemsetup -settimezone "$NEW_TZ" 2>/dev/null \
  || warn "Failed to set timezone — try: sudo systemsetup -listtimezones"
ok "Timezone → $NEW_TZ"

# ── Power Management ──────────────────────────────────────────────────────────
section "Power Management"

# Never sleep on AC power (server must stay awake)
sudo pmset -a sleep 0
sudo pmset -a disksleep 0
sudo pmset -a displaysleep 60       # Display can sleep; services stay up
sudo pmset -a autorestart 1         # Auto-restart after power failure / kernel panic
sudo pmset -a womp 1                # Wake for network access (SSH/Tailscale)
sudo pmset -a networkoversleep 1    # Keep network stack alive during display sleep
sudo pmset -a tcpkeepalive 1        # Keep TCP connections alive during sleep
ok "Power management configured for always-on server"

# ── Security ──────────────────────────────────────────────────────────────────
section "Firewall"

sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on   2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on   2>/dev/null || true
ok "Application firewall enabled (stealth mode on)"

# ── Telemetry & Analytics ─────────────────────────────────────────────────────
section "Telemetry"

# Crash reporter: silent (no dialogs blocking the server)
defaults write com.apple.CrashReporter DialogType none

# Apple analytics
DIAG_PLIST="/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist"
if [[ -f "$DIAG_PLIST" ]]; then
  sudo defaults write "$DIAG_PLIST" AutoSubmit        -bool false 2>/dev/null || true
  sudo defaults write "$DIAG_PLIST" AutoSubmitVersion -int  4     2>/dev/null || true
fi
defaults write com.apple.SubmitDiagInfo AutoSubmit -bool false 2>/dev/null || true

# Siri
defaults write com.apple.assistant.support "Assistant Enabled" -bool false 2>/dev/null || true
defaults write com.apple.Siri SiriEnabled          -bool false 2>/dev/null || true
defaults write com.apple.Siri StatusMenuVisible    -bool false 2>/dev/null || true
ok "Telemetry, analytics, and Siri disabled"

# ── Performance ───────────────────────────────────────────────────────────────
section "Performance"

# App Nap throttles background apps — unacceptable for a server
defaults write NSGlobalDomain NSAppSleepDisabled -bool true

# Don't restore window state on relaunch (saves memory + avoids UI noise)
defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows -bool false

# Disable automatic termination of backgrounded apps
defaults write NSGlobalDomain NSDisableAutomaticTermination -bool true

# Disable animations (saves CPU on a headless box)
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain NSScrollAnimationEnabled           -bool false
defaults write com.apple.dock expose-animation-duration          -float 0.1
defaults write com.apple.finder DisableAllAnimations             -bool true

# Disable Notification Centre (saves CPU wake-ups on a server)
launchctl unload -w /System/Library/LaunchAgents/com.apple.notificationcenterui.plist \
  2>/dev/null || true

# Disable screensaver
defaults write com.apple.screensaver idleTime 0

# Bonjour: stop advertising unnecessary services
sudo defaults write /Library/Preferences/com.apple.mDNSResponder \
  NoMulticastAdvertisements -bool true 2>/dev/null || true

ok "App Nap, animations, and unnecessary services disabled"

# ── Keyboard ──────────────────────────────────────────────────────────────────
section "Keyboard"

# Fast key repeat — critical for comfortable remote SSH sessions
defaults write NSGlobalDomain KeyRepeat         -int 1   # ~15ms between repeats
defaults write NSGlobalDomain InitialKeyRepeat  -int 10  # ~150ms initial delay

# Don't intercept held key for accent picker (we want repeat instead)
defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false

ok "Key repeat optimised for remote use"

# ── FileVault Check ───────────────────────────────────────────────────────────
section "FileVault"

FV_STATUS=$(fdesetup status 2>/dev/null | head -1 || echo "unknown")
if echo "$FV_STATUS" | grep -qi "on"; then
  ok "FileVault is enabled — full disk encryption active"
else
  printf "\n${YELLOW}${BOLD}FileVault is NOT enabled.${RESET}\n"
  printf "Enable it now? This is strongly recommended for a server.\n"
  printf "Enable FileVault? [y/N]: "; read -r FV_ENABLE
  if [[ "${FV_ENABLE,,}" == "y" ]]; then
    sudo fdesetup enable -user "$CURRENT_USER" || \
      warn "Could not enable FileVault via CLI — enable manually in System Settings → Privacy & Security → FileVault"
  else
    warn "FileVault skipped — enable manually before putting the server into production"
  fi
fi

# ── Remote Login (SSH) ────────────────────────────────────────────────────────
section "SSH Access"

info "Enabling Remote Login (SSH)..."
sudo systemsetup -setremotelogin on 2>/dev/null \
  || warn "systemsetup unavailable — enabling via launchctl"
sudo launchctl enable system/com.openssh.sshd 2>/dev/null || true
sudo launchctl load -w /System/Library/LaunchDaemons/ssh.plist 2>/dev/null || true

# Allow SSH through the application firewall
sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --add /usr/sbin/sshd 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --unblockapp /usr/sbin/sshd 2>/dev/null || true

# Write a temporary bootstrap sshd config that allows password auth.
# The wizard will replace this with key-only auth at the end of setup.
SSHD_BOOTSTRAP=/etc/ssh/sshd_config.d/100-opendeclawed-bootstrap.conf
info "Writing temporary sshd config: $SSHD_BOOTSTRAP"
sudo mkdir -p /etc/ssh/sshd_config.d
sudo tee "$SSHD_BOOTSTRAP" > /dev/null << EOF
# OpenDeclawed bootstrap — temporary password auth for remote install.
# Replaced by 200-opendeclawed-hardened.conf at end of wizard setup.
# Do NOT leave this in place after setup is complete.
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PermitRootLogin no
AllowUsers $CURRENT_USER
EOF
sudo chmod 644 "$SSHD_BOOTSTRAP"

# Reload sshd to pick up the new config
sudo launchctl kickstart -k system/com.openssh.sshd 2>/dev/null \
  || sudo launchctl unload /System/Library/LaunchDaemons/ssh.plist \
  && sudo launchctl load  /System/Library/LaunchDaemons/ssh.plist 2>/dev/null \
  || warn "Could not reload sshd — reboot to activate SSH config"
ok "SSH enabled with temporary password auth"
ok "Restricted to user: $CURRENT_USER"

# ── Print Connection Info ─────────────────────────────────────────────────────
section "Bootstrap Complete"

# Get the primary LAN IP (first non-loopback IPv4)
LAN_IP=$(ipconfig getifaddr en0 2>/dev/null \
  || ipconfig getifaddr en1 2>/dev/null \
  || route -n get default 2>/dev/null | awk '/interface:/{print $2}' | xargs -I{} ipconfig getifaddr {} 2>/dev/null \
  || echo "<your-mac-mini-ip>")

printf "\n${GREEN}${BOLD}Bootstrap complete.${RESET}\n\n"
printf "${BOLD}macOS configured for:${RESET}\n"
printf "  ✓ Never sleep on AC power (auto-restart on power failure)\n"
printf "  ✓ Firewall enabled (stealth mode)\n"
printf "  ✓ App Nap disabled, animations killed\n"
printf "  ✓ Telemetry, analytics, and Siri disabled\n"
printf "  ✓ SSH enabled (temporary password auth)\n\n"

printf "${BOLD}${CYAN}From your MacBook, run:${RESET}\n\n"
printf "  ${BOLD}ssh %s@%s${RESET}\n\n" "$CURRENT_USER" "$LAN_IP"

printf "Then in the SSH session:\n\n"
printf "  ${BOLD}curl -fsSL https://raw.githubusercontent.com/gofastercloud/opendeclawed/main/install.sh | bash${RESET}\n\n"

printf "${YELLOW}Note:${RESET} SSH password auth is TEMPORARY. The wizard will set up\n"
printf "SSH key authentication and disable password auth at the end.\n\n"

printf "${YELLOW}Note:${RESET} A reboot is recommended once the full install is complete\n"
printf "to ensure all macOS defaults take full effect.\n\n"
