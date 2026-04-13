#!/usr/bin/env bash
# install.sh — yabby one-command installer.
#
# Run this ONCE, sitting at the Mac Mini (keyboard + display attached).
# It installs all dependencies, joins your Tailscale tailnet, starts the
# Docker stack, and guides you through the full setup wizard — all on this
# machine. When the wizard finishes it emails you device-agnostic connection
# instructions (Tailscale, VNC, Telegram) so you can unplug the keyboard and
# display and access everything from any device.
#
# Usage (interactive — first-time users):
#   curl -fsSL https://getyabby.com/install.sh | bash
#   bash install.sh          # if already downloaded
#
# Usage (non-interactive — automated/repeat installs):
#   YABBY_NONINTERACTIVE=1 \
#   YABBY_HOSTNAME=claw \
#   YABBY_TZ=Australia/Sydney \
#   YABBY_TS_AUTHKEY=tskey-... \
#   YABBY_FV=auto \
#   YABBY_GPU_RESERVE_GB=4 \
#   bash install.sh
#
# All YABBY_* env vars suppress the corresponding interactive prompt.
# YABBY_NONINTERACTIVE=1 makes any missing required value a hard error
# instead of falling back to a prompt. See docs/install-env-vars.md for
# the full env var manifest.
#
set -euo pipefail

# ── Env var prompt fallthrough ────────────────────────────────────────────────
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
REPO_HTTPS="https://github.com/gofastercloud/yabby.git"
DEFAULT_REPO_DIR="$HOME/Code/yabby"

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
printf "${BOLD}Install${RESET} — run once at the keyboard; when done, unplug and go\n\n"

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
  sudo -k 2>/dev/null || true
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
# Raise iogpu.wired_limit_mb so mlx-lm can wire the full models + KV caches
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
  die "Calculated iogpu.wired_limit_mb (${WIRED_LIMIT_MB} MB) is too low. Need at least 12 GB for the models. Check YABBY_GPU_RESERVE_GB (${GPU_RESERVE_GB})."
fi

info "Total memory: ${TOTAL_MEM_GB} GB, reserving ${GPU_RESERVE_GB} GB for macOS + containers"
sudo sysctl iogpu.wired_limit_mb="$WIRED_LIMIT_MB"
ok "iogpu.wired_limit_mb → ${WIRED_LIMIT_MB} MB (${TOTAL_MEM_GB} GB total − ${GPU_RESERVE_GB} GB reserve)"

# Persist across reboots via /etc/sysctl.conf (idempotent)
SYSCTL_CONF="/etc/sysctl.conf"
SYSCTL_LINE="iogpu.wired_limit_mb=${WIRED_LIMIT_MB}"
if [[ -f "$SYSCTL_CONF" ]] && grep -q '^iogpu\.wired_limit_mb=' "$SYSCTL_CONF"; then
  sudo sed -i '' "s/^iogpu\.wired_limit_mb=.*/${SYSCTL_LINE}/" "$SYSCTL_CONF"
  ok "Updated existing iogpu.wired_limit_mb in ${SYSCTL_CONF}"
else
  echo "$SYSCTL_LINE" | sudo tee -a "$SYSCTL_CONF" >/dev/null
  ok "Appended iogpu.wired_limit_mb to ${SYSCTL_CONF}"
fi

# ── FileVault ─────────────────────────────────────────────────────────────────
# FileVault is MANDATORY — it provides the at-rest encryption for
# ~/.yabby/secrets.env. Without it, a powered-off disk leaks every
# secret the wizard wrote. Refuse to continue if it's not enabled.
FV_STATUS=$(fdesetup status 2>/dev/null | head -1 || echo "unknown")
if echo "$FV_STATUS" | grep -qi "FileVault is On"; then
  ok "FileVault: enabled"
else
  warn "FileVault is NOT enabled. yabby requires it for secrets.env at-rest encryption."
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
      die "FileVault is required. Enable it via System Settings → Privacy & Security → FileVault and re-run install.sh."
      ;;
  esac
fi

# ── Homebrew ──────────────────────────────────────────────────────────────────
section "Homebrew"

if command -v brew &>/dev/null; then
  ok "Homebrew already installed: $(brew --version | head -1)"
else
  info "Installing Homebrew (will prompt for Xcode CLT if needed)..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

command -v brew &>/dev/null || die "Homebrew not in PATH after install — open a new shell and re-run."
ok "Homebrew: $(brew --version | head -1)"

# ── Tailscale — join tailnet ASAP ─────────────────────────────────────────────
# Install and join before the full brew bundle so the device is on the
# tailnet while the rest of the dependencies download.
section "Tailscale"

if ! command -v tailscale &>/dev/null; then
  info "Installing Tailscale..."
  brew install tailscale
fi

if ! sudo brew services list 2>/dev/null | grep -q "^tailscale.*started"; then
  info "Starting tailscaled..."
  sudo brew services start tailscale
  sleep 3
fi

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

# ── Dependencies (brew bundle) ────────────────────────────────────────────────
section "Dependencies"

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
  die "OrbStack not found at /Applications/OrbStack.app. Install it from https://orbstack.dev (free for personal use) and re-run install.sh — the rest of the stack depends on Docker and will fail later if OrbStack isn't running."
fi

if docker info &>/dev/null 2>&1; then
  ok "OrbStack already running, Docker engine ready"
else
  info "Starting OrbStack via 'orb start' (headless)..."
  if ! command -v orb &>/dev/null; then
    warn "orb CLI not on PATH — falling back to 'open -a OrbStack'."
    open -a OrbStack
  else
    orb start 2>&1 | tail -5 || warn "orb start returned non-zero — engine may still come up"
  fi

  for i in $(seq 1 15); do
    docker info &>/dev/null && break
    sleep 2
  done

  if docker info &>/dev/null; then
    ok "Docker engine ready"
  else
    warn "Docker engine did not come up within 30 s. If a System Settings dialog appeared"
    warn "asking to allow a privileged helper, click DENY (yabby doesn't need it) and"
    warn "re-run install.sh. If the OrbStack onboarding window is blocking, close it"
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

# ORBSTACK_MEM_MB is set here for the summary but applied AFTER the
# openclaw-gateway image build (see below). The Docker VM must have its full
# memory allocation while pnpm builds the image; 4 GB is insufficient.
ORBSTACK_MEM_MB=4096

# ── SSH ───────────────────────────────────────────────────────────────────────
# Enable SSH so you can connect from other devices over Tailscale.
# Password auth is on by default — Tailscale provides the network-layer
# access control. To switch to key-only: add your public key to
# ~/.ssh/authorized_keys and set PasswordAuthentication no in the config
# below, then restart sshd.
section "SSH Access"

sudo systemsetup -setremotelogin on 2>/dev/null || true
sudo launchctl enable system/com.openssh.sshd 2>/dev/null || true
sudo launchctl load -w /System/Library/LaunchDaemons/ssh.plist 2>/dev/null || true

sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add /usr/sbin/sshd 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp /usr/sbin/sshd 2>/dev/null || true

SSHD_CONF=/etc/ssh/sshd_config.d/100-yabby.conf
sudo mkdir -p /etc/ssh/sshd_config.d
sudo tee "$SSHD_CONF" > /dev/null << EOF
# yabby — SSH config. Tailscale provides network-layer access control.
# To harden: add your public key to ~/.ssh/authorized_keys, then set
# PasswordAuthentication no here and run:
#   sudo launchctl kickstart -k system/com.openssh.sshd
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PermitRootLogin no
AllowUsers $CURRENT_USER
EOF
sudo chmod 644 "$SSHD_CONF"
sudo launchctl kickstart -k system/com.openssh.sshd 2>/dev/null || true
ok "SSH: enabled (password auth, Tailscale-protected, restricted to $CURRENT_USER)"
ok "Connect (once you're on Tailscale): ssh ${CURRENT_USER}@${TS_FQDN}"

# ── Screen Sharing (VNC over Tailscale) ───────────────────────────────────────
section "Screen Sharing"

sudo launchctl enable system/com.apple.screensharing 2>/dev/null || true
sudo launchctl load -w /System/Library/LaunchDaemons/com.apple.screensharing.plist 2>/dev/null || true

sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --add "/System/Library/CoreServices/ScreensharingAgent.app" 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw \
  --unblockapp "/System/Library/CoreServices/ScreensharingAgent.app" 2>/dev/null || true

ok "Screen Sharing: enabled (port 5900, macOS credentials)"
ok "Connect: vnc://${TS_FQDN}  (macOS Finder: Command+K)"

# ── uv ────────────────────────────────────────────────────────────────────────
section "Python (uv)"

# uv is declared in Brewfile; this is a belt-and-braces check.
if ! command -v uv &>/dev/null; then
  info "Installing uv via Homebrew..."
  brew install uv \
    || die "brew install uv failed — install manually: brew install uv"
fi
command -v uv &>/dev/null || die "uv not on PATH after install"
ok "uv: $(uv --version)"

# ── mlx-lm ───────────────────────────────────────────────────────────────────
# Dual-model inference backend (v0.8.0):
#   Port 11435: Qwen3-8B (tool calling, 86% accuracy, 4.3 GB)
#   Port 11436: Qwen3.5-9B (reasoning/generation, 5.6 GB)
# Both run mlx_lm.server with --kv-bits 3 for KV cache quantization.
# The --kv-bits flag is exposed by scripts/apply-mlx-patches.sh (local patch,
# ~30 lines). Upstream PR pending.
section "mlx-lm (inference backend)"

if ! command -v mlx_lm.server &>/dev/null; then
  info "Installing mlx-lm via uv tool install..."
  uv tool install mlx-lm \
    || die "uv tool install mlx-lm failed"
fi
command -v mlx_lm.server &>/dev/null || die "mlx_lm.server not on PATH after install"
ok "mlx-lm installed"

# Apply local patch: expose --kv-bits on mlx_lm.server CLI.
PATCH_DIR="${PROJECT_DIR:-${SCRIPT_DIR:-$(pwd)}}"
if [[ -f "${PATCH_DIR}/scripts/apply-mlx-patches.sh" ]]; then
  info "Applying local mlx-lm patches..."
  bash "${PATCH_DIR}/scripts/apply-mlx-patches.sh" \
    || warn "mlx patch application had issues — check output above"
else
  info "No local clone detected — wizard will apply mlx patches during setup."
fi

# ── Repository ────────────────────────────────────────────────────────────────
section "Repository"

# Detect if we're already running from a clone
if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/scripts/wizard.py" ]]; then
  REPO_DIR="$SCRIPT_DIR"
  ok "Using existing clone: $REPO_DIR"
else
  prompt_or_env YABBY_REPO_DIR "Where to clone the repo" "$DEFAULT_REPO_DIR" REPO_DIR

  if [[ -d "$REPO_DIR/.git" ]]; then
    ok "Repo already cloned at $REPO_DIR — pulling latest"
    git -C "$REPO_DIR" pull --ff-only
  else
    info "Cloning into $REPO_DIR ..."
    git clone "$REPO_HTTPS" "$REPO_DIR"
  fi
fi

cd "$REPO_DIR"
info "Installing Python dependencies..."
uv sync --quiet
ok "Dependencies ready"

# Re-apply patches now that we have the repo (handles curl|bash where SCRIPT_DIR
# was empty during the earlier patch attempt above).
if [[ -f "scripts/apply-mlx-patches.sh" ]]; then
  bash "scripts/apply-mlx-patches.sh" \
    || warn "mlx patch re-application had issues — check output above"
fi

# ── openclaw-gateway slim image ───────────────────────────────────────────────
# Build BEFORE applying the OrbStack memory cap and BEFORE the wizard starts
# the Docker stack. The pnpm build needs more than 4 GB Docker VM RAM. We also
# build before mlx-lm servers are running (they don't consume Docker VM RAM,
# but keeping them out reduces Metal pressure on the same unified-memory pool).
section "openclaw-gateway image"

OPENCLAW_SLIM_IMAGE="yabby/openclaw-gateway:slim"
if docker image inspect "$OPENCLAW_SLIM_IMAGE" &>/dev/null 2>&1; then
  ok "${OPENCLAW_SLIM_IMAGE} already in local cache — skipping build"
else
  info "Building ${OPENCLAW_SLIM_IMAGE} (pnpm build, ~3–5 min on first run)..."
  if bash "scripts/build-openclaw-slim.sh"; then
    ok "${OPENCLAW_SLIM_IMAGE} built successfully"
  else
    warn "build-openclaw-slim.sh failed — falling back to pinned upstream image"
    OPENCLAW_SHA="sha256:dd11fba81ea21ba405c2ca8479610f968e5d3a56455ed173c434aff15fbd615f"
    OPENCLAW_UPSTREAM="ghcr.io/openclaw/openclaw@${OPENCLAW_SHA}"
    info "Pulling ${OPENCLAW_UPSTREAM}..."
    if docker pull "$OPENCLAW_UPSTREAM"; then
      docker tag "$OPENCLAW_UPSTREAM" "$OPENCLAW_SLIM_IMAGE"
      ok "Upstream image pulled and tagged as ${OPENCLAW_SLIM_IMAGE}"
      warn "NOTE: upstream image has known CVEs. Run scripts/build-openclaw-slim.sh manually."
    else
      die "Could not build or pull ${OPENCLAW_SLIM_IMAGE}. Cannot continue."
    fi
  fi
fi

# Apply OrbStack memory cap NOW — after the image build, before docker compose
# up (which the wizard triggers). 4 GB is enough for the running containers;
# it was too small for the pnpm build.
if command -v orb &>/dev/null; then
  if orb config set memory_limit_mb "$ORBSTACK_MEM_MB" 2>/dev/null; then
    ok "OrbStack VM memory cap → ${ORBSTACK_MEM_MB} MB"
  else
    warn "orb config set failed — set OrbStack memory limit to ${ORBSTACK_MEM_MB} MB manually"
    warn "  (OrbStack → Settings → Resource Limits → Memory)"
  fi
else
  warn "orb CLI not found — set OrbStack memory limit to ${ORBSTACK_MEM_MB} MB manually"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
section "Pre-wizard Summary"

printf "\n${GREEN}${BOLD}Hardware ready.${RESET}\n\n"
printf "${BOLD}Summary:${RESET}\n"
printf "  ✓ Hostname:       %s\n" "$NEW_HOST"
printf "  ✓ Timezone:       %s\n" "$NEW_TZ"
printf "  ✓ Tailscale:      %s  (%s)\n" "$TS_FQDN" "$TS_IP"
printf "  ✓ GPU memory:     iogpu.wired_limit_mb=%s\n" "$WIRED_LIMIT_MB"
printf "  ✓ OrbStack VM:    memory capped at %s MB\n" "$ORBSTACK_MEM_MB"
printf "  ✓ SSH:            enabled — ssh %s@%s\n" "$CURRENT_USER" "$TS_FQDN"
printf "  ✓ Screen Sharing: vnc://%s\n\n" "$TS_FQDN"

printf "${BOLD}${CYAN}Starting setup wizard...${RESET}\n"
printf "The wizard will collect your configuration (domain, API keys, etc.)\n"
printf "and finish setting up the stack. When it's done it will email you\n"
printf "instructions for connecting from any of your other devices.\n\n"
printf "${YELLOW}Tip:${RESET} Once setup is complete and you've confirmed access over\n"
printf "Tailscale, unplug the keyboard and display. Pick up a ${BOLD}dummy HDMI plug${RESET}\n"
printf "(search that term — around US\$10) to keep macOS graphics acceleration\n"
printf "active when running headless.\n\n"

# ── Launch wizard ─────────────────────────────────────────────────────────────
# Wizard runs locally (LOCAL_MODE auto-detects when YABBY_MINI_FQDN is unset).
exec uv run scripts/wizard.py "$@"
