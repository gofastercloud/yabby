#!/usr/bin/env bash
# scripts/ollama-tune-brew.sh — Align the Homebrew-managed Ollama launchd plist
# with OpenDeclawed's desired env vars.
#
# Why this exists: on macOS, `brew install ollama` installs a launchd plist at
#   /opt/homebrew/opt/ollama/homebrew.mxcl.ollama.plist
# which `brew services start ollama` copies into
#   ~/Library/LaunchAgents/homebrew.mxcl.ollama.plist
# and whose EnvironmentVariables dict takes precedence over `launchctl setenv`
# AND over anything in ~/.opendeclawed/.env. The upstream formula defaults
# `OLLAMA_KV_CACHE_TYPE=q8_0`, but we want `q4_0` (measured ~9% faster on
# gemma4:26b Q4_K_M and lighter on VRAM — see docs/performance.md).
#
# This script edits both plists in-place, bounces the service, and verifies
# the new env vars are picked up. Must be re-run after every `brew upgrade ollama`.
#
# Idempotent. Safe to run repeatedly.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; RESET='\033[0m'
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SRC_PLIST="/opt/homebrew/opt/ollama/homebrew.mxcl.ollama.plist"
DST_PLIST="${HOME}/Library/LaunchAgents/homebrew.mxcl.ollama.plist"

command -v brew &>/dev/null || die "Homebrew not found on PATH"
[[ -f "${SRC_PLIST}" ]] || die "Missing ${SRC_PLIST} — is ollama installed via brew?"

# Desired env vars. Keep in sync with scripts/start.sh and .env.example.
declare -a DESIRED=(
  "OLLAMA_FLASH_ATTENTION=1"
  "OLLAMA_KV_CACHE_TYPE=q4_0"
  "OLLAMA_KEEP_ALIVE=-1"
  "OLLAMA_NUM_PARALLEL=1"
  "OLLAMA_MAX_LOADED_MODELS=1"
)

info "Patching ${SRC_PLIST}"

# Build the EnvironmentVariables <dict> block fresh — easier than surgical edits.
ENV_BLOCK=""
for kv in "${DESIRED[@]}"; do
  key="${kv%%=*}"
  val="${kv#*=}"
  ENV_BLOCK+=$'\t\t<key>'"${key}"$'</key>\n'
  ENV_BLOCK+=$'\t\t<string>'"${val}"$'</string>\n'
done

# Use Python (via uv run) for a robust plist rewrite: parses the XML, replaces
# the EnvironmentVariables dict, writes it back. Pure-shell sed gymnastics on
# plists is a foot-cannon.
uv run --no-project python - "$SRC_PLIST" "${DESIRED[@]}" <<'PY'
import plistlib
import sys
from pathlib import Path

path = Path(sys.argv[1])
kvs  = [x.split("=", 1) for x in sys.argv[2:]]

with path.open("rb") as f:
    data = plistlib.load(f)

data.setdefault("EnvironmentVariables", {})
data["EnvironmentVariables"].update({k: v for k, v in kvs})

tmp = path.with_suffix(path.suffix + ".tmp")
with tmp.open("wb") as f:
    plistlib.dump(data, f)
tmp.replace(path)
print(f"wrote {path} with env: {data['EnvironmentVariables']}")
PY

# Copy to LaunchAgents so the running service picks it up on next start.
install -m 644 "${SRC_PLIST}" "${DST_PLIST}"
ok "Copied to ${DST_PLIST}"

info "Restarting ollama service"
brew services stop ollama >/dev/null 2>&1 || true
# Kill any orphaned `ollama serve` still bound to the port.
pkill -9 -f 'ollama serve' 2>/dev/null || true
sleep 1
brew services start ollama >/dev/null
sleep 3

# Verify the new process has the desired env.
PID="$(pgrep -f 'ollama serve' | head -1 || true)"
[[ -n "${PID}" ]] || die "ollama serve did not start"

FAIL=0
for kv in "${DESIRED[@]}"; do
  if ! ps eww "${PID}" 2>/dev/null | tr ' ' '\n' | grep -qx "${kv}"; then
    warn "pid ${PID} missing env ${kv}"
    FAIL=1
  fi
done
[[ "${FAIL}" -eq 0 ]] || die "Ollama restarted but env vars did not apply"

# Probe the API so we know the version too.
VERSION="$(curl -sf http://127.0.0.1:11434/api/version 2>/dev/null || echo '{}')"
ok "ollama tuned: pid=${PID} version=${VERSION}"
