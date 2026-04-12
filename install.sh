#!/usr/bin/env bash
# install.sh — yabby installer.
#
# Run this on your MacBook AFTER bootstrap.sh has run on the Mac Mini.
# Drives the full installation remotely over Tailscale.
#
# Prerequisites (MacBook):
#   - Tailscale running and connected to the same tailnet as the Mini
#   - ssh, ssh-keygen, ssh-copy-id  (built into macOS)
#   - curl
#
# Usage (interactive — first-time users):
#   curl -fsSL https://getyabby.com/install.sh | bash
#   bash install.sh          # if already downloaded / in a clone
#
# Usage (non-interactive — automated/repeat installs):
#   YABBY_NONINTERACTIVE=1 \
#   YABBY_MINI_HOST=claw \
#   YABBY_MINI_USER=dave \
#   YABBY_REPO_DIR=$HOME/Code/yabby \
#   YABBY_SSH_PASSPHRASE='your-strong-passphrase' \
#   bash install.sh
#
# All YABBY_* env vars suppress the corresponding interactive prompt.
# YABBY_NONINTERACTIVE=1 makes any missing required value a hard error
# instead of falling back to a prompt. See docs/install-env-vars.md for
# the full env var manifest.
#
set -euo pipefail

# ── Env var prompt fallthrough ────────────────────────────────────────────────
# Each YABBY_* env var below suppresses the corresponding interactive prompt.
# Set YABBY_NONINTERACTIVE=1 to make any missing required value a hard error
# (useful for CI / automation). See docs/install-env-vars.md for the full
# manifest.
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

REPO_URL="https://getyabby.com"
REPO_HTTPS="https://github.com/gofastercloud/yabby.git"
SSH_KEY="$HOME/.ssh/yabby"
SSH_CONFIG="$HOME/.ssh/config"
DEFAULT_MINI_HOST="claw"
DEFAULT_MINI_USER="$(id -un)"
DEFAULT_REPO_DIR="$HOME/Code/yabby"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[ OK ]${RESET}  %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }
section() { printf "\n${CYAN}${BOLD}── %s ──${RESET}\n" "$*"; }

printf "\n${BOLD}${CYAN}"
printf "  ██████╗ ██████╗ ███████╗███╗   ██╗██████╗ ███████╗ ██████╗██╗      █████╗ ██╗    ██╗███████╗██████╗ \n"
printf " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██╔════╝██╔════╝██║     ██╔══██╗██║    ██║██╔════╝██╔══██╗\n"
printf " ██║   ██║██████╔╝█████╗  ██╔██╗ ██║██║  ██║█████╗  ██║     ██║     ███████║██║ █╗ ██║█████╗  ██║  ██║\n"
printf " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██║  ██║██╔══╝  ██║     ██║     ██╔══██║██║███╗██║██╔══╝  ██║  ██║\n"
printf " ╚██████╔╝██║     ███████╗██║ ╚████║██████╔╝███████╗╚██████╗███████╗██║  ██║╚███╔███╔╝███████╗██████╔╝\n"
printf "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═════╝ ╚══════╝ ╚═════╝╚══════╝╚═╝  ╚═╝ ╚══╝╚══╝ ╚══════╝╚═════╝ \n"
printf "${RESET}\n"
printf "${BOLD}MacBook installer${RESET} — drives the Mac Mini remotely over Tailscale\n\n"

# ── Prerequisites ─────────────────────────────────────────────────────────────
section "Prerequisites"

[[ "$(uname)" == "Darwin" ]] || die "Run this on your MacBook (macOS only)."

for tool in ssh ssh-keygen ssh-copy-id curl; do
  command -v "$tool" &>/dev/null || die "$tool not found. Install OpenSSH: brew install openssh"
done
ok "SSH tools available"

# Homebrew — needed to install Tailscale if missing
if ! command -v brew &>/dev/null; then
  info "Installing Homebrew..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  if [[ -x /opt/homebrew/bin/brew ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  elif [[ -x /usr/local/bin/brew ]]; then
    eval "$(/usr/local/bin/brew shellenv)"
  fi
fi

# Tailscale — install the GUI cask if missing (standard for a MacBook)
_find_tailscale() {
  for candidate in tailscale \
      "/Applications/Tailscale.app/Contents/MacOS/Tailscale" \
      "/opt/homebrew/bin/tailscale" \
      "/usr/local/bin/tailscale"; do
    if command -v "$candidate" &>/dev/null 2>&1 || [[ -x "$candidate" ]]; then
      echo "$candidate"; return 0
    fi
  done
  return 1
}

if ! TAILSCALE_CMD=$(_find_tailscale); then
  info "Installing Tailscale..."
  brew install --cask tailscale
  open -a Tailscale
  printf "\n${YELLOW}${BOLD}Action required:${RESET} Tailscale opened.\n"
  printf "Sign in with your Tailscale account in the menu bar popup, then\n"
  printf "allow the VPN configuration when macOS prompts.\n\n"
  printf "Press Enter once Tailscale is connected: "; read -r _
  TAILSCALE_CMD=$(_find_tailscale) \
    || die "Tailscale CLI not found after install — open a new shell and re-run."
fi
ok "Tailscale: $TAILSCALE_CMD"

# Connect if not already on the tailnet
TS_MACBOOK_STATE=$("$TAILSCALE_CMD" status --json 2>/dev/null \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState',''))" 2>/dev/null \
  || echo "")

if [[ "$TS_MACBOOK_STATE" != "Running" ]]; then
  info "Tailscale installed but not connected — running tailscale up..."
  "$TAILSCALE_CMD" up
  # Wait up to 30s for connection
  for i in $(seq 1 15); do
    TS_MACBOOK_STATE=$("$TAILSCALE_CMD" status --json 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('BackendState',''))" 2>/dev/null \
      || echo "")
    [[ "$TS_MACBOOK_STATE" == "Running" ]] && break
    sleep 2
  done
  [[ "$TS_MACBOOK_STATE" == "Running" ]] \
    || die "Tailscale did not connect. Check the menu bar icon and try again."
fi
ok "Tailscale: connected"

# Derive tailnet MagicDNS suffix from the MacBook's own Tailscale status
TS_SUFFIX=$("$TAILSCALE_CMD" status --json 2>/dev/null \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('MagicDNSSuffix',''))" 2>/dev/null \
  || echo "")
[[ -n "$TS_SUFFIX" ]] \
  || die "Could not determine tailnet MagicDNS suffix. Is MagicDNS enabled at https://login.tailscale.com/admin/dns ?"
ok "Tailnet: $TS_SUFFIX"

# uv — needed for the wizard. Use Homebrew (which verifies signatures and
# pins SHA256 in the formula) instead of `curl ... | sh` from astral.sh.
# uv is already declared in Brewfile, but the Brewfile install runs later
# so we install it explicitly here as a one-shot.
if ! command -v uv &>/dev/null; then
  info "Installing uv via Homebrew..."
  brew install uv \
    || die "brew install uv failed — install manually: brew install uv"
fi
command -v uv &>/dev/null || die "uv not on PATH after install"
ok "uv: $(uv --version)"

# mlx-vlm — the inference backend. We use mlx-vlm (not mlx-lm) because the
# text-only mlx_lm.server in v0.31.2 does NOT expose --kv-bits / --kv-quant-scheme
# flags, and without TurboQuant KV cache compression Qwen3.5 9B's fp16
# KV cache overflows the 24 GB wired-memory ceiling on our ~20k token agent
# prompts. mlx_vlm.server (0.4.4+ upstream, or a pinned fork) has --kv-bits
# 3 --kv-quant-scheme turboquant. Note: an earlier version of this script
# pinned "mlx-vlm==0.9.0" but upstream Blaizzy/mlx-vlm has no 0.9.0 release —
# uv silently resolved that to 0.4.4. Pin is now omitted so uv picks the
# latest compatible release; see docs/prompt-cache/ for a pinned-fork
# alternative that also adds prompt_cache_key support.
# --with torchvision: Qwen3.5 is a VLM architecture (Qwen3_5ForConditionalGeneration)
# and mlx_vlm requires torchvision for its Qwen3VLVideoProcessor even though
# we only use text inference.
# See tests/skill-bench/RECOMMENDATION-2026-04-10.md for the full write-up.
if ! command -v mlx_vlm.server &>/dev/null; then
  info "Installing mlx-vlm via uv tool install..."
  uv tool install mlx-vlm --with torchvision \
    || die "uv tool install mlx-vlm failed"
fi
command -v mlx_vlm.server &>/dev/null || die "mlx_vlm.server not on PATH after install"
ok "mlx-vlm installed"

# Apply local patches to mlx-lm and mlx-vlm that fix two upstream bugs:
#   1. mlx_lm/tool_parsers/gemma4.py raises ValueError on empty matches
#      instead of returning []. This propagates out of the HTTP handler
#      and drops the connection, manifesting as gateway timeouts.
#   2. mlx_vlm/server.py streaming path leaks raw <|tool_call>...<tool_call|>
#      markup as content deltas before emitting structured tool_calls at
#      the end. OpenAI-compatible clients (OpenClaw's gateway) end up with
#      both the raw text and parsed calls, and trust the wrong one.
# Both are applied by scripts/apply-mlx-patches.sh (idempotent).
#
# Locate the patch script in priority order:
#   1. PROJECT_DIR override (operator can point us at an explicit clone)
#   2. install.sh's own directory via BASH_SOURCE (works for `bash install.sh`
#      from a clone, but BASH_SOURCE is empty/`-` for `curl | bash`)
#   3. $(pwd) as the last-resort fallback
# In curl|bash mode none of these will resolve to a clone, so the patch
# step is skipped here and the wizard re-applies it during the SSH-driven
# Mini install — see scripts/wizard.py step_install_dir.
INSTALL_SH_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "-" ]]; then
  INSTALL_SH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || INSTALL_SH_DIR=""
fi
PATCH_DIR="${PROJECT_DIR:-${INSTALL_SH_DIR:-$(pwd)}}"
if [[ -f "${PATCH_DIR}/scripts/apply-mlx-patches.sh" ]]; then
  info "Applying local mlx-lm + mlx-vlm patches from ${PATCH_DIR}..."
  bash "${PATCH_DIR}/scripts/apply-mlx-patches.sh" \
    || warn "mlx patch application had issues — check output above"
else
  info "No local clone detected — wizard will apply mlx patches during the Mini install."
fi

# ── Mini connection details ───────────────────────────────────────────────────
section "Mac Mini Details"

if [[ -z "${YABBY_MINI_HOST:-}" && -z "$YABBY_NONINTERACTIVE" ]]; then
  printf "Hostname set in bootstrap.sh (the name you gave the Mac Mini).\n"
fi
prompt_or_env YABBY_MINI_HOST "Mini hostname" "$DEFAULT_MINI_HOST" MINI_HOST
prompt_or_env YABBY_MINI_USER "Username on the Mini" "$DEFAULT_MINI_USER" MINI_USER

MINI_FQDN="${MINI_HOST}.${TS_SUFFIX}"
ok "Will connect to: ${MINI_USER}@${MINI_FQDN}"

# Verify the Mini is reachable on the tailnet
info "Checking Mini is reachable at $MINI_FQDN ..."
for i in $(seq 1 12); do
  if "$TAILSCALE_CMD" ping --c 1 "$MINI_FQDN" &>/dev/null 2>&1; then
    ok "Mini is reachable via Tailscale"
    break
  fi
  [[ $i -lt 12 ]] && { info "Waiting for Mini on tailnet ($i/12)..."; sleep 5; } \
    || die "Cannot reach $MINI_FQDN via Tailscale. Ensure bootstrap.sh completed on the Mini."
done

# ── SSH key ───────────────────────────────────────────────────────────────────
section "SSH Key"

if [[ -f "${SSH_KEY}" ]]; then
  ok "Dedicated key already exists: $SSH_KEY"
else
  info "Creating dedicated SSH key for yabby..."
  # Passphrase: prefer YABBY_SSH_PASSPHRASE if set (automation path).
  # Otherwise, in interactive mode, ssh-keygen prompts the user. In
  # non-interactive mode without a passphrase env var, we hard-fail —
  # we never silently create a passphrase-less key, since this key is
  # the only way in once password auth is disabled.
  if [[ -n "${YABBY_SSH_PASSPHRASE:-}" ]]; then
    ssh-keygen \
      -t ed25519 \
      -a 100 \
      -C "yabby@$(scutil --get LocalHostName 2>/dev/null || hostname -s)" \
      -f "$SSH_KEY" \
      -N "$YABBY_SSH_PASSPHRASE"
  elif [[ -n "$YABBY_NONINTERACTIVE" ]]; then
    die "YABBY_SSH_PASSPHRASE is required in non-interactive mode. Set it to a strong passphrase, or to '' (empty) if you accept a passphrase-less key — but understand that anyone with read access to ${SSH_KEY} then has root on the Mini."
  else
    printf "\n${YELLOW}Choose a strong passphrase${RESET} — this key is the only way in once password auth is disabled.\n\n"
    ssh-keygen \
      -t ed25519 \
      -a 100 \
      -C "yabby@$(scutil --get LocalHostName 2>/dev/null || hostname -s)" \
      -f "$SSH_KEY"
  fi
  ok "Key created: $SSH_KEY"
  ok "  -t ed25519  : compact, fast, PQC-hybrid compatible"
  ok "  -a 100      : 100 KDF rounds (vs default 16)"
fi

# ── Deposit key via one password-auth connection ──────────────────────────────
section "Key Deposit"

# Check if key is already authorised (avoids redundant password prompt on re-runs)
if ssh -i "$SSH_KEY" \
    -o PasswordAuthentication=no \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    -o BatchMode=yes \
    "${MINI_USER}@${MINI_FQDN}" true 2>/dev/null; then
  ok "Key already authorised — skipping ssh-copy-id"
else
  printf "\nEnter the Mac Mini password once to deposit the SSH key:\n\n"
  ssh-copy-id \
    -i "${SSH_KEY}.pub" \
    -o StrictHostKeyChecking=accept-new \
    "${MINI_USER}@${MINI_FQDN}"

  # Verify key auth works immediately
  ssh -i "$SSH_KEY" \
    -o PasswordAuthentication=no \
    -o BatchMode=yes \
    -o ConnectTimeout=10 \
    "${MINI_USER}@${MINI_FQDN}" true \
    || die "Key auth test failed — check $SSH_KEY is correct and retry."
  ok "Key auth confirmed — password auth no longer needed"
fi

# ── Write SSH client config ───────────────────────────────────────────────────
section "SSH Config"

KEX="mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org"

# Resolve LAN IP for the claw (local) entry — best-effort, not required
LAN_IP=$(ssh -i "$SSH_KEY" \
  -o BatchMode=yes -o ConnectTimeout=10 \
  "${MINI_USER}@${MINI_FQDN}" \
  "ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo ''" \
  2>/dev/null || echo "")

SSH_BLOCK=""

# claw entry — LAN (fast, home-only)
if [[ -n "$LAN_IP" ]]; then
  SSH_BLOCK+="Host ${MINI_HOST}
    HostName ${LAN_IP}
    User ${MINI_USER}
    IdentityFile ${SSH_KEY}
    KexAlgorithms ${KEX}
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 5m
    ServerAliveInterval 60
    ServerAliveCountMax 3
    Compression yes
    ForwardAgent no
    StrictHostKeyChecking accept-new

"
fi

# claw-ts entry — Tailscale MagicDNS (works anywhere)
SSH_BLOCK+="Host ${MINI_HOST}-ts
    HostName ${MINI_FQDN}
    User ${MINI_USER}
    IdentityFile ${SSH_KEY}
    KexAlgorithms ${KEX}
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 5m
    ServerAliveInterval 60
    ServerAliveCountMax 3
    ForwardAgent no
    StrictHostKeyChecking accept-new

"

# Check if these Host entries already exist; only append if missing
if grep -q "^Host ${MINI_HOST}$" "$SSH_CONFIG" 2>/dev/null \
   || grep -q "^Host ${MINI_HOST}-ts$" "$SSH_CONFIG" 2>/dev/null; then
  warn "SSH config entries for ${MINI_HOST} / ${MINI_HOST}-ts already exist — skipping."
  warn "Edit $SSH_CONFIG manually to update them."
else
  touch "$SSH_CONFIG"
  chmod 600 "$SSH_CONFIG"
  printf "\n# yabby — added by install.sh\n%s" "$SSH_BLOCK" >> "$SSH_CONFIG"
  ok "SSH config written: $SSH_CONFIG"
  ok "  ssh ${MINI_HOST}      ← LAN (home only)"
  ok "  ssh ${MINI_HOST}-ts   ← Tailscale (anywhere)"
fi

# ── Clone repo on MacBook ─────────────────────────────────────────────────────
section "Repository"

# Detect if we're already inside a clone
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "-" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || SCRIPT_DIR=""
fi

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

# ── Launch wizard ─────────────────────────────────────────────────────────────
section "Starting Wizard"

printf "\n${GREEN}${BOLD}Connection established.${RESET}\n"
printf "  MacBook key: %s\n" "$SSH_KEY"
printf "  Mini:        %s@%s\n" "$MINI_USER" "$MINI_FQDN"
printf "  SSH aliases: ssh %s  /  ssh %s-ts\n\n" "$MINI_HOST" "$MINI_HOST"

printf "The wizard will collect your configuration here on the MacBook\n"
printf "(browser, clipboard, and 1Password all work normally),\n"
printf "then drive the Mac Mini setup remotely over Tailscale.\n\n"

export YABBY_MINI_HOST="$MINI_HOST"
export YABBY_MINI_USER="$MINI_USER"
export YABBY_MINI_FQDN="$MINI_FQDN"
export YABBY_SSH_KEY="$SSH_KEY"

exec uv run scripts/wizard.py "$@"
