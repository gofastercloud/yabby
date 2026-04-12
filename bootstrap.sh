#!/usr/bin/env bash
# bootstrap.sh — yabby Mac Mini bootstrap.
#
# Run this ONCE, sitting at the Mac Mini (keyboard + display attached).
# It installs all dependencies, joins your Tailscale tailnet, and enables
# temporary SSH password auth. After it completes, everything else is driven
# remotely from your MacBook via install.sh.
#
# Usage (interactive — first-time users):
#   curl -fsSL https://getyabby.com/bootstrap.sh | bash
#   bash bootstrap.sh          # if already downloaded
#
# Usage (non-interactive — automated/repeat installs):
#   YABBY_NONINTERACTIVE=1 \
#   YABBY_HOSTNAME=claw \
#   YABBY_TZ=Australia/Sydney \
#   YABBY_TS_AUTHKEY=tskey-... \
#   YABBY_FV=auto \
#   YABBY_GPU_RESERVE_GB=4 \
#   bash bootstrap.sh
#
# All YABBY_* env vars suppress the corresponding interactive prompt.
# YABBY_NONINTERACTIVE=1 makes any missing required value a hard error
# instead of falling back to a prompt. See docs/install-env-vars.md for
# the full env var manifest.
#
set -euo pipefail

# ── Env var prompt fallthrough ────────────────────────────────────────────────
# Helper: prompt for a value, but use the env var if set, and hard-fail
# in non-interactive mode if neither the env var nor a default is available.
YABBY_NONINTERACTIVE="${YABBY_NONINTERACTIVE:-}"

prompt_or_env() {
  # prompt_or_env <env_var_name> <prompt_text> <default_value> <output_var_name>
  local var="$1" prompt="$2" default="$3" out="$4"
  local value="${!var:-}"
  if [[ -n "$value" ]]; then
    printf -v "$out" '%s' "$value"
    return 0
  fi
  if [[ -n "$YABBY_NONINTERACTIVE" ]]; then
    if [[ -n "$default" ]]; then
      printf -v "$out" '%s' "$default"
      return 0
    fi
    die "$var is required in non-interactive mode (YABBY_NONINTERACTIVE=1) and no default is available."
  fi
  if [[ -n "$default" ]]; then
    printf "%s [%s]: " "$prompt" "$default"
  else
    printf "%s: " "$prompt"
  fi
  read -r value
  printf -v "$out" '%s' "${value:-$default}"
}

prompt_secret_or_env() {
  # Same as prompt_or_env but reads with -s (no echo) for secrets.
  local var="$1" prompt="$2" out="$3"
  local value="${!var:-}"
  if [[ -n "$value" ]]; then
    printf -v "$out" '%s' "$value"
    return 0
  fi
  if [[ -n "$YABBY_NONINTERACTIVE" ]]; then
    die "$var is required in non-interactive mode (YABBY_NONINTERACTIVE=1)."
  fi
  printf "%s: " "$prompt"
  read -rs value
  printf "\n"
  printf -v "$out" '%s' "$value"
}

REPO_URL="https://getyabby.com"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[ OK ]${RESET}  %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
section() { printf "\n${CYAN}${BOLD}── %s ──${RESET}\n" "$*"; }
pause()   { printf "${BOLD}%s${RESET} " "$*"; read -r _; }

printf "\n${BOLD}${CYAN}"
printf " ██████╗ ██████╗  ██████╗ ██████╗ ████████╗███████╗████████╗██████╗  █████╗ ██████╗ \n"
printf " ██╔══██╗██╔══██╗██╔═══██╗██╔══██╗╚══██╔══╝██╔════╝╚══██╔══╝██╔══██╗██╔══██╗██╔══██╗\n"
printf " ██████╔╝██║  ██║██║   ██║██████╔╝   ██║   ███████╗   ██║   ██████╔╝███████║██████╔╝\n"
printf " ██╔══██╗██║  ██║██║   ██║██╔═══╝    ██║   ╚════██║   ██║   ██╔══██╗██╔══██║██╔═══╝ \n"
printf " ██████╔╝██████╔╝╚██████╔╝██║        ██║   ███████║   ██║   ██║  ██║██║  ██║██║     \n"
printf " ╚═════╝ ╚═════╝  ╚═════╝ ╚═╝        ╚═╝   ╚══════╝   ╚═╝   ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     \n"
printf "${RESET}\n"
printf "${BOLD}Bootstrap${RESET} — run once at the keyboard; everything else runs from your MacBook\n\n"

# ── Preflight ─────────────────────────────────────────────────────────────────

[[ "$(uname)" == "Darwin" ]] || die "macOS only."

SW_VERS=$(sw_vers -productVersion)
MAJOR=$(echo "$SW_VERS" | cut -d. -f1)
[[ "$MAJOR" -ge 14 ]] || die "macOS 14 (Sonoma) or later required. Found: $SW_VERS"
ok "macOS $SW_VERS"

ARCH=$(uname -m)
if [[ "$ARCH" != "arm64" ]]; then
  warn "Intel Mac detected. yabby is optimised for Apple Silicon (MLX)."
  printf "Continue anyway? [y/N] "; read -r CONT
  [[ "${CONT,,}" == "y" ]] || { info "Aborted."; exit 0; }
fi

info "This script requires sudo for system-level settings."
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &
SUDO_PID=$!

BREWFILE_TMP=""
cleanup() {
  kill "$SUDO_PID" 2>/dev/null || true
  sudo -k 2>/dev/null || true  # revoke cached sudo credentials
  [[ -n "$BREWFILE_TMP" ]] && rm -f "$BREWFILE_TMP"
}
trap cleanup EXIT

CURRENT_USER="$(id -un)"
ok "Running as: $CURRENT_USER"

# ── Hostname ──────────────────────────────────────────────────────────────────
section "Hostname"

CURRENT_HOST=$(scutil --get HostName 2>/dev/null || hostname -s)
if [[ -z "${YABBY_HOSTNAME:-}" && -z "$YABBY_NONINTERACTIVE" ]]; then
  printf "This hostname becomes your Tailscale device name (e.g. 'claw').\n"
  printf "Current: %s\n" "$CURRENT_HOST"
fi
prompt_or_env YABBY_HOSTNAME "Enter desired hostname" "$CURRENT_HOST" NEW_HOST
if [[ "$NEW_HOST" != "$CURRENT_HOST" ]]; then
  sudo scutil --set HostName      "$NEW_HOST"
  sudo scutil --set LocalHostName "$NEW_HOST"
  sudo scutil --set ComputerName  "$NEW_HOST"
  ok "Hostname → $NEW_HOST"
else
  ok "Hostname: $CURRENT_HOST"
fi

# ── Timezone ──────────────────────────────────────────────────────────────────
section "Timezone"

CURRENT_TZ=$(systemsetup -gettimezone 2>/dev/null | awk '{print $NF}' || echo "UTC")
if [[ -z "${YABBY_TZ:-}" && -z "$YABBY_NONINTERACTIVE" ]]; then
  printf "Current: %s\n" "$CURRENT_TZ"
  printf "Examples: UTC  America/New_York  Australia/Sydney  Europe/London\n"
fi
prompt_or_env YABBY_TZ "Enter timezone" "$CURRENT_TZ" NEW_TZ
sudo systemsetup -settimezone "$NEW_TZ" 2>/dev/null \
  || warn "Could not set timezone — check: sudo systemsetup -listtimezones"
ok "Timezone → $NEW_TZ"

# ── macOS defaults ────────────────────────────────────────────────────────────
section "macOS Server Defaults"

sudo pmset -a sleep 0 disksleep 0 autorestart 1 womp 1 networkoversleep 1 tcpkeepalive 1
sudo pmset -a displaysleep 60
ok "Power: never sleep, auto-restart on failure, Wake on LAN"

sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on 2>/dev/null || true
ok "Firewall: enabled (stealth mode)"

defaults write com.apple.CrashReporter DialogType none
defaults write com.apple.SubmitDiagInfo AutoSubmit -bool false 2>/dev/null || true
defaults write com.apple.Siri SiriEnabled       -bool false 2>/dev/null || true
defaults write com.apple.Siri StatusMenuVisible -bool false 2>/dev/null || true
ok "Telemetry, crash reporter, Siri: disabled"

defaults write NSGlobalDomain NSAppSleepDisabled              -bool true
defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows        -bool false
defaults write NSGlobalDomain NSDisableAutomaticTermination   -bool true
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain NSScrollAnimationEnabled        -bool false
defaults write NSGlobalDomain KeyRepeat                       -int 1
defaults write NSGlobalDomain InitialKeyRepeat                -int 10
defaults write NSGlobalDomain ApplePressAndHoldEnabled        -bool false
defaults write com.apple.screensaver idleTime 0
defaults write com.apple.finder DisableAllAnimations -bool true
launchctl unload -w /System/Library/LaunchAgents/com.apple.notificationcenterui.plist 2>/dev/null || true
sudo defaults write /Library/Preferences/com.apple.mDNSResponder NoMulticastAdvertisements -bool true 2>/dev/null || true
ok "Performance: App Nap off, animations off, fast key repeat"

# ── GPU wired memory tuning ──────────────────────────────────────────────────
# Raise iogpu.wired_limit_mb so mlx-vlm can wire the full model + KV cache
# without competing with macOS's conservative default GPU memory ceiling.
# Reserve YABBY_GPU_RESERVE_GB (default 4) for macOS + Docker containers.
TOTAL_MEM_BYTES=$(sysctl -n hw.memsize)
TOTAL_MEM_MB=$(( TOTAL_MEM_BYTES / 1048576 ))
TOTAL_MEM_GB=$(( TOTAL_MEM_MB / 1024 ))

if (( TOTAL_MEM_GB < 16 )); then
  die "yabby requires at least 16 GB of unified memory. Found: ${TOTAL_MEM_GB} GB."
fi

GPU_RESERVE_GB="${YABBY_GPU_RESERVE_GB:-4}"
if ! [[ "$GPU_RESERVE_GB" =~ ^[0-9]+$ ]] || (( GPU_RESERVE_GB < 4 )); then
  die "YABBY_GPU_RESERVE_GB must be an integer >= 4. Got: ${GPU_RESERVE_GB}"
fi

WIRED_LIMIT_MB=$(( (TOTAL_MEM_GB - GPU_RESERVE_GB) * 1024 ))
if (( WIRED_LIMIT_MB < 12288 )); then
  die "Calculated iogpu.wired_limit_mb (${WIRED_LIMIT_MB} MB) is too low. Need at least 12 GB for the model. Check YABBY_GPU_RESERVE_GB (${GPU_RESERVE_GB})."
fi

info "Total memory: ${TOTAL_MEM_GB} GB, reserving ${GPU_RESERVE_GB} GB for macOS + containers"
sudo sysctl iogpu.wired_limit_mb="$WIRED_LIMIT_MB"
ok "iogpu.wired_limit_mb → ${WIRED_LIMIT_MB} MB (${TOTAL_MEM_GB} GB total − ${GPU_RESERVE_GB} GB reserve)"

# Persist across reboots via /etc/sysctl.conf (idempotent)
SYSCTL_CONF="/etc/sysctl.conf"
SYSCTL_LINE="iogpu.wired_limit_mb=${WIRED_LIMIT_MB}"
if [[ -f "$SYSCTL_CONF" ]] && grep -q '^iogpu\.wired_limit_mb=' "$SYSCTL_CONF"; then
  # Update existing entry
  sudo sed -i '' "s/^iogpu\.wired_limit_mb=.*/${SYSCTL_LINE}/" "$SYSCTL_CONF"
  ok "Updated existing iogpu.wired_limit_mb in ${SYSCTL_CONF}"
else
  echo "$SYSCTL_LINE" | sudo tee -a "$SYSCTL_CONF" >/dev/null
  ok "Appended iogpu.wired_limit_mb to ${SYSCTL_CONF}"
fi

# FileVault is MANDATORY — it provides the at-rest encryption for
# ~/.yabby/secrets.env. Without it, a powered-off disk leaks every
# secret the wizard wrote. Refuse to continue if it's not enabled.
FV_STATUS=$(fdesetup status 2>/dev/null | head -1 || echo "unknown")
if echo "$FV_STATUS" | grep -qi "FileVault is On"; then
  ok "FileVault: enabled"
else
  warn "FileVault is NOT enabled. yabby requires it for secrets.env at-rest encryption."
  # YABBY_FV controls behaviour when FileVault is off:
  #   auto / yes  → enable now (no prompt)
  #   skip        → continue without enabling (testing only — secrets are NOT
  #                 at-rest encrypted; do not use for a real deploy)
  #   prompt / unset → ask interactively (default for first-time users)
  FV_CHOICE="${YABBY_FV:-prompt}"
  if [[ "$FV_CHOICE" == "prompt" ]]; then
    if [[ -n "$YABBY_NONINTERACTIVE" ]]; then
      die "YABBY_FV must be set to 'auto', 'yes', or 'skip' in non-interactive mode."
    fi
    printf "Enable FileVault now? [y/N]: "; read -r FV_ENABLE
    case "$FV_ENABLE" in
      y|Y|yes|YES|Yes) FV_CHOICE="auto" ;;
      *)               FV_CHOICE="abort" ;;
    esac
  fi
  case "$FV_CHOICE" in
    auto|yes)
      sudo fdesetup enable -user "$CURRENT_USER" \
        || die "FileVault enable failed. Enable manually (System Settings → Privacy & Security → FileVault) and re-run."
      ok "FileVault: enabling (macOS will complete encryption in the background — the disk is NOT yet at-rest-encrypted)"
      warn "Background encryption can take hours on a populated disk. Do NOT power-cycle until 'fdesetup status' reports 'FileVault is On'."
      if [[ -z "$YABBY_NONINTERACTIVE" && "${YABBY_FV:-}" != "auto" && "${YABBY_FV:-}" != "yes" ]]; then
        printf "I understand FileVault encryption is running in the background and will let it finish [press Enter to continue]: "
        read -r _ack
      fi
      ;;
    skip)
      warn "YABBY_FV=skip — continuing without FileVault. This is INSECURE for a real deploy. Use only for testing."
      ;;
    *)
      die "FileVault is required. Enable it via System Settings → Privacy & Security → FileVault and re-run bootstrap.sh."
      ;;
  esac
fi

# ── Homebrew ──────────────────────────────────────────────────────────────────
# Homebrew's installer handles Xcode Command Line Tools automatically.
section "Homebrew"

if command -v brew &>/dev/null; then
  ok "Homebrew already installed: $(brew --version | head -1)"
else
  info "Installing Homebrew (will prompt for Xcode CLT if needed)..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

# Ensure brew is in PATH for the rest of this session
if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

command -v brew &>/dev/null || die "Homebrew not in PATH after install — open a new shell and re-run."
ok "Homebrew: $(brew --version | head -1)"

# ── Tailscale — join tailnet ASAP ─────────────────────────────────────────────
# Install and join before the full brew bundle so the device is on the
# tailnet while the rest of the dependencies download. From this point on,
# the MacBook can reach this machine via Tailscale MagicDNS.
section "Tailscale"

if ! command -v tailscale &>/dev/null; then
  info "Installing Tailscale..."
  brew install tailscale
fi

# Start the daemon (idempotent)
if ! sudo brew services list 2>/dev/null | grep -q "^tailscale.*started"; then
  info "Starting tailscaled..."
  sudo brew services start tailscale
  sleep 3
fi

# Check if already connected
TS_STATE=$(tailscale status --json 2>/dev/null \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState',''))" 2>/dev/null \
  || echo "")

if [[ "$TS_STATE" == "Running" ]]; then
  ok "Tailscale already connected"
else
  if [[ -z "${YABBY_TS_AUTHKEY:-}" && -z "$YABBY_NONINTERACTIVE" ]]; then
    printf "\nCreate a reusable auth key at:\n"
    printf "  ${CYAN}https://login.tailscale.com/admin/settings/keys${RESET}\n"
    printf "  (Reusable: yes  •  Expiry: 90 days  •  Tags: optional)\n\n"
  fi
  prompt_secret_or_env YABBY_TS_AUTHKEY "Tailscale auth key" TS_AUTH_KEY
  [[ -n "$TS_AUTH_KEY" ]] || die "Auth key required."

  tailscale up \
    --auth-key="$TS_AUTH_KEY" \
    --hostname="$NEW_HOST" \
    --advertise-exit-node \
    --accept-dns=true \
    --accept-routes=false
  unset TS_AUTH_KEY

  # Wait for the connection to establish
  for i in $(seq 1 15); do
    TS_STATE=$(tailscale status --json 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState',''))" 2>/dev/null \
      || echo "")
    [[ "$TS_STATE" == "Running" ]] && break
    sleep 2
  done
  [[ "$TS_STATE" == "Running" ]] || die "Tailscale did not connect — check the auth key and try again."
fi

TS_IP=$(tailscale ip -4 2>/dev/null | head -1 || echo "")
TS_SUFFIX=$(tailscale status --json 2>/dev/null \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('MagicDNSSuffix',''))" 2>/dev/null \
  || echo "")
TS_FQDN="${NEW_HOST}.${TS_SUFFIX}"

ok "Tailscale IP: $TS_IP"
ok "MagicDNS:     $TS_FQDN"

printf "\n${GREEN}${BOLD}✓ On the tailnet.${RESET} Your MacBook can now reach this machine at:\n"
printf "  ${BOLD}${CYAN}%s${RESET}\n\n" "$TS_FQDN"

# ── Dependencies (brew bundle) ────────────────────────────────────────────────
section "Dependencies"

# Use local Brewfile if running from a clone, otherwise download it
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "-" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || SCRIPT_DIR=""
fi

if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/Brewfile" ]]; then
  BREWFILE="${SCRIPT_DIR}/Brewfile"
  info "Using local Brewfile: $BREWFILE"
else
  BREWFILE_TMP="/tmp/yabby-Brewfile-$$"
  BREWFILE="$BREWFILE_TMP"
  info "Downloading Brewfile..."
  curl -fsSL "${REPO_URL}/Brewfile" -o "$BREWFILE"
fi

brew bundle --file="$BREWFILE" --no-lock
ok "All dependencies installed"

# ── OrbStack ──────────────────────────────────────────────────────────────────
section "OrbStack"

if [[ ! -d "/Applications/OrbStack.app" ]]; then
  die "OrbStack not found at /Applications/OrbStack.app. Install it from https://orbstack.dev (free for personal use) and re-run bootstrap.sh — the rest of the stack depends on Docker and will fail later if OrbStack isn't running."
fi

if docker info &>/dev/null 2>&1; then
  ok "OrbStack already running, Docker engine ready"
else
  # Boot OrbStack headlessly via the `orb` CLI rather than `open -a OrbStack`.
  # `orb start` brings the VM up without forcing the GUI window to focus and
  # without blocking on the first-run onboarding wizard.
  #
  # IMPORTANT: if a System Settings dialog appears on first launch asking to
  # "Allow OrbStack to install a privileged helper", you can safely click
  # DENY. Per https://docs.orbstack.dev/faq, the helper only buys the
  # /var/run/docker.sock symlink and the shell-CLI installation — yabby
  # uses neither. yabby talks to OrbStack via the canonical socket at
  # ${HOME}/.orbstack/run/docker.sock, which works regardless of admin
  # choice. Declining keeps the install GUI-click-free.
  info "Starting OrbStack via 'orb start' (headless)..."
  if ! command -v orb &>/dev/null; then
    warn "orb CLI not on PATH — falling back to 'open -a OrbStack'."
    open -a OrbStack
  else
    orb start 2>&1 | tail -5 || warn "orb start returned non-zero — engine may still come up"
  fi

  # Poll for the engine.
  for i in $(seq 1 15); do
    docker info &>/dev/null && break
    sleep 2
  done

  if docker info &>/dev/null; then
    ok "Docker engine ready"
  else
    warn "Docker engine did not come up within 30 s. If a System Settings dialog appeared"
    warn "asking to allow a privileged helper, click DENY (yabby doesn't need it) and"
    warn "re-run bootstrap.sh. If the OrbStack onboarding window is blocking, close it"
    warn "(your settings auto-save) and re-run."
    if [[ -z "$YABBY_NONINTERACTIVE" ]]; then
      pause "Press Enter to retry once OrbStack is ready:"
      docker info &>/dev/null \
        && ok "Docker engine ready" \
        || die "Docker engine still not responding — investigate manually."
    else
      die "Docker engine not responding in non-interactive mode."
    fi
  fi
fi

# Cap OrbStack VM memory so it doesn't compete with mlx-vlm for wired memory.
# 4 GB is enough for the Docker stack (gateway, Radicale, SearXNG, Blocky, etc.)
# but won't eat into the GPU wired limit we just set.
ORBSTACK_MEM_MB=4096
if command -v orb &>/dev/null; then
  if orb config set memory_limit_mb "$ORBSTACK_MEM_MB" 2>/dev/null; then
    ok "OrbStack VM memory cap → ${ORBSTACK_MEM_MB} MB"
  else
    warn "orb config set failed — set OrbStack memory limit to ${ORBSTACK_MEM_MB} MB manually"
    warn "  (OrbStack → Settings → Resource Limits → Memory, or edit ~/.orbstack/config/config.json)"
  fi
else
  warn "orb CLI not found — set OrbStack memory limit to ${ORBSTACK_MEM_MB} MB manually"
fi

# ── SSH (temporary password auth) ────────────────────────────────────────────
section "SSH Access"

sudo systemsetup -setremotelogin on 2>/dev/null || true
sudo launchctl enable system/com.openssh.sshd 2>/dev/null || true
sudo launchctl load -w /System/Library/LaunchDaemons/ssh.plist 2>/dev/null || true

sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add /usr/sbin/sshd 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp /usr/sbin/sshd 2>/dev/null || true

SSHD_BOOTSTRAP=/etc/ssh/sshd_config.d/100-yabby-bootstrap.conf
sudo mkdir -p /etc/ssh/sshd_config.d
sudo tee "$SSHD_BOOTSTRAP" > /dev/null << EOF
# yabby bootstrap — temporary password auth.
# Replaced by 200-yabby-hardened.conf at end of wizard.
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PermitRootLogin no
AllowUsers $CURRENT_USER
EOF
sudo chmod 644 "$SSHD_BOOTSTRAP"
sudo launchctl kickstart -k system/com.openssh.sshd 2>/dev/null || true
ok "SSH: enabled, temporary password auth, restricted to $CURRENT_USER"

# ── Screen Sharing (VNC over Tailscale) ───────────────────────────────────────
section "Screen Sharing"

# Enable Screen Sharing (VNC on port 5900). Accessible via Tailscale only —
# port 5900 is not forwarded in the router, so this is safe.
# Connect from macOS: open vnc://<tailscale-fqdn>  (uses macOS user credentials)
sudo launchctl enable system/com.apple.screensharing 2>/dev/null || true
sudo launchctl load -w /System/Library/LaunchDaemons/com.apple.screensharing.plist 2>/dev/null || true

sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --add "/System/Library/CoreServices/ScreensharingAgent.app" 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --unblockapp "/System/Library/CoreServices/ScreensharingAgent.app" 2>/dev/null || true

ok "Screen Sharing: enabled (port 5900, macOS credentials)"
ok "Connect: open vnc://${TS_FQDN}"

# ── Done ──────────────────────────────────────────────────────────────────────
section "Bootstrap Complete"

printf "\n${GREEN}${BOLD}Bootstrap complete.${RESET}\n\n"

printf "${BOLD}Summary:${RESET}\n"
printf "  ✓ Hostname:       %s\n" "$NEW_HOST"
printf "  ✓ Timezone:       %s\n" "$NEW_TZ"
printf "  ✓ Tailscale:      %s  (%s)\n" "$TS_FQDN" "$TS_IP"
printf "  ✓ GPU memory:     iogpu.wired_limit_mb=%s (persisted in /etc/sysctl.conf)\n" "$WIRED_LIMIT_MB"
printf "  ✓ OrbStack VM:    memory capped at %s MB\n" "$ORBSTACK_MEM_MB"
printf "  ✓ Dependencies:   Homebrew, Tailscale, OrbStack, restic, ...\n"
printf "  ✓ SSH:            enabled (temporary password auth)\n"
printf "  ✓ Screen Sharing: vnc://%s\n\n" "$TS_FQDN"

printf "${BOLD}${CYAN}Now, on your MacBook:${RESET}\n\n"
printf "  ${BOLD}curl -fsSL %s/install.sh | bash${RESET}\n\n" "$REPO_URL"
printf "install.sh will:\n"
printf "  • Create a dedicated SSH key (~/.ssh/yabby)\n"
printf "  • Deposit the key via one password-auth connection to %s\n" "$TS_FQDN"
printf "  • Reconnect immediately using key auth\n"
printf "  • Write ~/.ssh/config (claw + claw-ts entries)\n"
printf "  • Run the interactive wizard from your MacBook\n\n"

printf "${YELLOW}Keep this terminal open${RESET} until install.sh confirms the key deposit.\n"
printf "After that you can close it — everything else runs over Tailscale.\n\n"
