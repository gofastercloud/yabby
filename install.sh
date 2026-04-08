#!/usr/bin/env bash
# install.sh — OpenDeclawed zero-to-running installer.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/opendeclawed/opendeclawed/main/install.sh | bash
#   ./install.sh
#   ./install.sh --specialist      # specialist node setup (stub)
#
# Supports running from a local clone or via curl pipe.
# Re-entrant: safe to run again after partial completion.
set -euo pipefail

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[ OK ]${RESET}  %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
step()    { printf "\n${CYAN}${BOLD}── %s${RESET}\n" "$*"; }

# ── Banner ────────────────────────────────────────────────────────────────────
print_banner() {
  printf "\n"
  printf "${BOLD}${CYAN}"
  printf "  ██████╗ ██████╗ ███████╗███╗   ██╗██████╗ ███████╗ ██████╗██╗      █████╗ ██╗    ██╗███████╗██████╗ \n"
  printf " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██╔════╝██╔════╝██║     ██╔══██╗██║    ██║██╔════╝██╔══██╗\n"
  printf " ██║   ██║██████╔╝█████╗  ██╔██╗ ██║██║  ██║█████╗  ██║     ██║     ███████║██║ █╗ ██║█████╗  ██║  ██║\n"
  printf " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██║  ██║██╔══╝  ██║     ██║     ██╔══██║██║███╗██║██╔══╝  ██║  ██║\n"
  printf " ╚██████╔╝██║     ███████╗██║ ╚████║██████╔╝███████╗╚██████╗███████╗██║  ██║╚███╔███╔╝███████╗██████╔╝\n"
  printf "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═════╝ ╚══════╝ ╚═════╝╚══════╝╚═╝  ╚═╝ ╚══╝╚══╝ ╚══════╝╚═════╝ \n"
  printf "${RESET}\n"
  printf "${BOLD}  Hardened local AI agent for Apple Silicon — 100%% on-device, no cloud${RESET}\n"
  printf "  https://github.com/opendeclawed/opendeclawed\n\n"
}

# ── Args ──────────────────────────────────────────────────────────────────────
SPECIALIST=false
for arg in "$@"; do
  case "$arg" in
    --specialist) SPECIALIST=true ;;
    --help|-h)
      print_banner
      printf "Usage: %s [--specialist]\n\n" "$0"
      printf "  (no flags)      Full setup wizard — recommended for new installs\n"
      printf "  --specialist    Specialist node setup (see docs/specialist-nodes.md)\n"
      exit 0
      ;;
  esac
done

print_banner

# ── Specialist stub ───────────────────────────────────────────────────────────
if [[ "$SPECIALIST" == "true" ]]; then
  printf "${BOLD}Specialist Node Setup${RESET}\n\n"
  printf "Specialist node support is planned but not yet fully automated.\n"
  printf "A specialist node is a secondary OpenClaw instance (e.g. Raspberry Pi 5, old MacBook)\n"
  printf "that the primary agent can delegate tasks to over Tailscale.\n\n"
  printf "Design spec and manual setup instructions:\n"
  printf "  ${CYAN}docs/specialist-nodes.md${RESET}\n\n"
  printf "Until the automated installer is ready:\n"
  printf "  1. Clone this repo on the specialist device\n"
  printf "  2. Follow docs/specialist-nodes.md for manual configuration\n"
  printf "  3. Connect it to your Tailscale network\n"
  printf "  4. Point it at your primary Mac's Ollama: OLLAMA_HOST=<primary-ts-ip>:11434\n\n"
  printf "Track progress: https://github.com/opendeclawed/opendeclawed/issues\n\n"
  exit 0
fi

# ── Resolve script directory ──────────────────────────────────────────────────
# Works whether run via `./install.sh`, `bash install.sh`, or piped from curl.
# When piped from curl, BASH_SOURCE[0] is /dev/stdin — fall back to current dir.
if [[ "${BASH_SOURCE[0]}" == "/dev/stdin" ]] || [[ "${BASH_SOURCE[0]}" == "bash" ]]; then
  # Piped from curl — we need to clone the repo first.
  SCRIPT_DIR="$(pwd)"
  PIPED=true
else
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  PIPED=false
fi

# ── Step 1: macOS version check ───────────────────────────────────────────────
step "1/9  System checks"

MACOS_VERSION="$(sw_vers -productVersion)"
MACOS_MAJOR="$(echo "$MACOS_VERSION" | cut -d. -f1)"
MACOS_MINOR="$(echo "$MACOS_VERSION" | cut -d. -f2)"

if [[ "$MACOS_MAJOR" -lt 14 ]]; then
  die "macOS 14 (Sonoma) or later required. Current: ${MACOS_VERSION}"
fi

ok "macOS ${MACOS_VERSION}"

# Apple Containers (macOS 26+) note
if [[ "$MACOS_MAJOR" -lt 26 ]]; then
  info "Note: macOS 26+ will support Apple Containers as an alternative to OrbStack."
  info "For now, OrbStack is used as the container runtime."
fi

# ── Step 2: Apple Silicon check ───────────────────────────────────────────────
ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" ]]; then
  warn "OpenDeclawed is designed for Apple Silicon (M1+). Intel Macs are not supported."
  warn "Ollama's MLX backend requires Apple Silicon. Things will be slow or broken."
  printf "Continue anyway? [y/N] "
  read -r REPLY
  [[ "$REPLY" =~ ^[Yy]$ ]] || exit 1
fi
ok "Apple Silicon (${ARCH})"

# ── Step 3: Xcode Command Line Tools ─────────────────────────────────────────
if ! xcode-select -p &>/dev/null; then
  info "Xcode Command Line Tools not installed — installing..."
  xcode-select --install
  printf "\nA dialog has appeared to install Xcode Command Line Tools.\n"
  printf "Please complete the installation, then press Enter to continue: "
  read -r _
  # Verify
  xcode-select -p &>/dev/null || die "Xcode CLT still not found after install."
fi
ok "Xcode Command Line Tools"

# ── Step 4: Homebrew ──────────────────────────────────────────────────────────
step "2/9  Homebrew"

if ! command -v brew &>/dev/null; then
  info "Homebrew not found — installing..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

  # Add Homebrew to PATH for the rest of this session
  if [[ -f "/opt/homebrew/bin/brew" ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  elif [[ -f "/usr/local/bin/brew" ]]; then
    eval "$(/usr/local/bin/brew shellenv)"
  fi
fi

command -v brew &>/dev/null || die "Homebrew install failed — brew not on PATH"
ok "Homebrew $(brew --version | head -1 | awk '{print $2}')"

# ── Step 5: If piped from curl, clone the repo ────────────────────────────────
if [[ "$PIPED" == "true" ]]; then
  step "3/9  Clone repository"
  DEFAULT_CLONE_DIR="${HOME}/opendeclawed"
  printf "Where should OpenDeclawed be cloned? [%s] " "$DEFAULT_CLONE_DIR"
  read -r CLONE_DIR
  CLONE_DIR="${CLONE_DIR:-$DEFAULT_CLONE_DIR}"

  if [[ -d "$CLONE_DIR/.git" ]]; then
    info "Repo already cloned at ${CLONE_DIR} — pulling latest..."
    git -C "$CLONE_DIR" pull --ff-only
  else
    if [[ -d "$CLONE_DIR" ]]; then
      die "Directory exists but is not a git repo: ${CLONE_DIR}"
    fi
    info "Cloning into ${CLONE_DIR}..."
    git clone https://github.com/opendeclawed/opendeclawed.git "$CLONE_DIR"
  fi

  SCRIPT_DIR="$CLONE_DIR"
  ok "Repository at ${SCRIPT_DIR}"
fi

# ── Step 6: brew bundle ───────────────────────────────────────────────────────
BREWFILE_STEP=$( [[ "$PIPED" == "true" ]] && echo "4" || echo "3" )
step "${BREWFILE_STEP}/9  Install dependencies (Brewfile)"

BREWFILE="${SCRIPT_DIR}/Brewfile"
if [[ ! -f "$BREWFILE" ]]; then
  die "Brewfile not found at ${BREWFILE}"
fi

info "Running: brew bundle --no-lock --file=${BREWFILE}"
brew bundle --no-lock --file="$BREWFILE"
ok "Homebrew dependencies installed"

# ── Step 7: uv ────────────────────────────────────────────────────────────────
UV_STEP=$( [[ "$PIPED" == "true" ]] && echo "5" || echo "4" )
step "${UV_STEP}/9  Python environment (uv)"

if ! command -v uv &>/dev/null; then
  info "uv not found — installing via Homebrew..."
  brew install uv
fi
ok "uv $(uv --version | awk '{print $2}')"

# ── Step 8: Create config directory ──────────────────────────────────────────
CONFDIR_STEP=$( [[ "$PIPED" == "true" ]] && echo "6" || echo "5" )
step "${CONFDIR_STEP}/9  Config directory"

mkdir -p "${HOME}/.opendeclawed"
ok "~/.opendeclawed ready"

# ── Step 9: uv sync ───────────────────────────────────────────────────────────
SYNC_STEP=$( [[ "$PIPED" == "true" ]] && echo "7" || echo "6" )
step "${SYNC_STEP}/9  Python dependencies (uv sync)"

cd "$SCRIPT_DIR"
uv sync
ok "Python dependencies installed"

# ── Hand off to wizard ────────────────────────────────────────────────────────
WIZARD_STEP=$( [[ "$PIPED" == "true" ]] && echo "8" || echo "7" )
step "${WIZARD_STEP}/9  Starting setup wizard"

printf "\n${BOLD}Handing off to the interactive setup wizard...${RESET}\n"
printf "This will guide you through the remaining configuration.\n"
printf "Estimated time: ~15 minutes + model download.\n\n"

exec uv run "${SCRIPT_DIR}/scripts/wizard.py" "$@"
