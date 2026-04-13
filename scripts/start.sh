#!/usr/bin/env bash
# scripts/start.sh — Idempotent startup for the yabby stack.
# Starts OrbStack, mlx-lm.server (via launchd), and all Docker sidecar
# containers. Designed to run headlessly (launchd, SSH, or manual).
set -euo pipefail

# Bash 5+ required. macOS system bash 3.2 has a known parser bug with
# heredocs inside $(...) command substitution and is missing modern features
# this script and its callees rely on.
if (( BASH_VERSINFO[0] < 5 )); then
  printf "ERROR: this script requires bash 5 or newer. You're running: %s\n" "$BASH_VERSION" >&2
  printf "Install it with: brew install bash\n" >&2
  printf "And ensure /opt/homebrew/bin is ahead of /bin in PATH.\n" >&2
  exit 1
fi

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()      { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()    { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()     { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

# Resolve project dir from the script's own location — no hardcoded paths.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

# Allow override from a persistent config file (written by the setup wizard).
CONFIG_FILE="${HOME}/.yabby/config"

# Read a single key=value pair from the config file. Never source the file.
# Sourcing would allow arbitrary code execution if the agent were manipulated
# into writing shell code into ~/.yabby/config (Threat 2 in threat model).
#
# Returns the empty string (and exit 0) when the file or key is missing —
# under bash 5.3 + set -o pipefail a "no match" grep propagates non-zero
# through `$(...)` and trips set -e at the call site.
config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return 0; }
  local line
  line="$(grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null || true)"
  [[ -z "$line" ]] && { printf ""; return 0; }
  printf '%s' "${line#*=}" | tr -d "\"'"
}

# YABBY_DIR may be overridden by config; fall back to script-relative.
# bash 5.3 tightened `set -e` behaviour around `&&` chains where the left side
# fails — use a plain `if` so an empty override doesn't kill the script.
_dir_override="$(config_get YABBY_DIR)"
if [[ -n "$_dir_override" ]]; then
  YABBY_DIR="$_dir_override"
fi
YABBY_DIR="${YABBY_DIR:-$(dirname "$SCRIPT_DIR")}"

printf "\n${BOLD}=== yabby — Starting Stack ===${RESET}\n\n"

# ── Early secrets + env load ──────────────────────────────────────────────────
# The workspace-seeding + envsubst pass below depends on OWNER_EMAIL /
# ASSISTANT_EMAIL / DOMAIN / AGENT_NAME / OPENCLAW_AGENT_NAME being in the
# environment. Previously we sourced secrets.env only in section 2 (below
# OrbStack check) — which meant every envsubst call above ran with an
# empty environment and wrote things like
# `readonly ALLOWED_RECIPIENT=""` into send-email.sh, disabling outbound
# mail silently on every fresh install.
#
# Load .env (non-secret config) and secrets.env (external API keys + agent
# name) up front. The hard permission check + OrbStack liveness check in
# section 2 below still fire — this is purely earlier availability of the
# values, not a replacement of the later checks.
if [[ -f "${HOME}/.yabby/.env" ]]; then
  set -a; source "${HOME}/.yabby/.env"; set +a
fi
_EARLY_SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
if [[ -f "$_EARLY_SECRETS_FILE" ]]; then
  _EARLY_PERMS="$(stat -f '%OLp' "$_EARLY_SECRETS_FILE" 2>/dev/null || stat -c '%a' "$_EARLY_SECRETS_FILE" 2>/dev/null)"
  if [[ "$_EARLY_PERMS" == "600" ]]; then
    set -a; source "$_EARLY_SECRETS_FILE"; set +a
  fi
  # A wrong-perms file is caught by the hard check later; don't die here.
fi

# ── Concurrency lock ──────────────────────────────────────────────────────────
# start.sh can legitimately be invoked from multiple paths simultaneously:
#   - the `com.yabby.start` launchd plist (RunAtLoad=true)
#   - the wizard's step_start_stack via tmux_run_job
#   - a manual invocation by the operator
# Without a lock the parallel runs race on `docker compose down/up`, and
# whichever instance loses the race fails with "container name already in
# use". Pattern copied from scripts/resend-inbound-poll.sh:58 (H2 concurrency
# guard), but with a wait loop instead of immediate exit because the wizard
# expects start.sh to return only after the stack is actually up.
mkdir -p "${HOME}/.yabby"
LOCK_DIR="${HOME}/.yabby/start.sh.lock.d"
MAX_WAIT=300  # 5 minutes
WAITED=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
  if [[ -f "${LOCK_DIR}/pid" ]] && ! kill -0 "$(cat "${LOCK_DIR}/pid" 2>/dev/null)" 2>/dev/null; then
    warn "Stale start.sh lock (owner dead) — reclaiming"
    rm -rf "$LOCK_DIR"
    continue
  fi
  if (( WAITED >= MAX_WAIT )); then
    die "Another start.sh instance has held the lock for ${MAX_WAIT}s — giving up"
  fi
  if (( WAITED == 0 )); then
    info "Another start.sh instance is running; waiting for it to finish..."
  fi
  sleep 5
  WAITED=$((WAITED + 5))
done
echo "$$" > "${LOCK_DIR}/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

# If we waited for another instance, it likely just brought the stack up.
# Rather than bounce it uselessly, check liveness and exit early on success.
if (( WAITED > 0 )); then
  info "Lock acquired after ${WAITED}s wait — verifying stack state..."
  if curl -sf -m 5 http://127.0.0.1:${MLX_TOOL_PORT:-11435}/v1/models >/dev/null 2>&1 \
     && docker ps --format '{{.Names}}' | grep -q 'yabby-openclaw-gateway-1'; then
    ok "Stack already running (brought up by the other start.sh) — exiting cleanly"
    exit 0
  fi
  info "Stack not fully up — proceeding with start.sh work"
fi

# Ensure wiki directory exists (created on first start, populated by wiki-compile.sh)
mkdir -p "${HOME}/.yabby/wiki"/{threats,vulnerabilities,actors,concepts,context}

# ── Seed workspace skills (idempotent) ────────────────────────────────────────
# OpenClaw looks for skills in <workspace>/skills/ (highest precedence per
# the skill lookup order). Copy the canonical skill definitions from the repo
# into the workspace on every start so updates pulled via `git pull` flow to
# the workspace without a wizard re-run. The workspace is bind-mounted into
# the gateway container at /home/node/.openclaw/workspace.
WORKSPACE_DIR="${HOME}/.yabby/workspace"
mkdir -p "$WORKSPACE_DIR/skills"
if [[ -d "${YABBY_DIR}/openclaw/skills" ]]; then
  # rsync would be ideal but isn't guaranteed on every Mac — use cp -R with
  # per-file overwrite. Skills are small so the extra work is negligible.
  for skill_dir in "${YABBY_DIR}/openclaw/skills"/*/; do
    [[ -d "$skill_dir" ]] || continue
    skill_name="$(basename "$skill_dir")"
    mkdir -p "$WORKSPACE_DIR/skills/$skill_name"
    cp -R "$skill_dir"/. "$WORKSPACE_DIR/skills/$skill_name/"
  done
fi
# Seed every workspace markdown (TOOLS.md, AGENTS.md, SOUL.md, HEARTBEAT.md, …)
# from the repo on every start so `git pull` updates flow through. SOUL.md
# contains ${OPENCLAW_AGENT_NAME} placeholders, so envsubst it explicitly —
# any other ${...} tokens are left alone (envsubst with an explicit allowlist).
if [[ -d "${YABBY_DIR}/openclaw/workspace" ]]; then
  for ws_file in "${YABBY_DIR}/openclaw/workspace"/*.md; do
    [[ -f "$ws_file" ]] || continue
    base="$(basename "$ws_file")"
    envsubst '${OPENCLAW_AGENT_NAME} ${OWNER_EMAIL} ${ASSISTANT_EMAIL} ${DOMAIN}' \
      < "$ws_file" > "$WORKSPACE_DIR/$base"
  done
fi

# Skill scripts may contain ${OWNER_EMAIL} placeholders (e.g. send-email.sh
# pins ALLOWED_RECIPIENT at install time so the agent cannot override the
# destination at runtime). Re-render every .sh in skills/ with envsubst,
# allowlisted to a small set of vars so literal ${foo} tokens elsewhere
# survive untouched.
while IFS= read -r -d '' src; do
  rel="${src#${YABBY_DIR}/openclaw/skills/}"
  dst="$WORKSPACE_DIR/skills/$rel"
  mkdir -p "$(dirname "$dst")"
  envsubst '${OWNER_EMAIL} ${ASSISTANT_EMAIL} ${DOMAIN} ${AGENT_NAME}' \
    < "$src" > "$dst"
  chmod +x "$dst"
done < <(find "${YABBY_DIR}/openclaw/skills" -type f -name '*.sh' -print0 2>/dev/null)

# ── 1. OrbStack ───────────────────────────────────────────────────────────────
info "Checking OrbStack..."
if ! pgrep -q "OrbStack"; then
  warn "OrbStack not running — launching..."
  open -a OrbStack
  # Wait up to 30s for the Docker socket to appear
  for i in $(seq 1 30); do
    if docker info &>/dev/null; then break; fi
    sleep 1
  done
fi
docker info &>/dev/null || die "OrbStack failed to start — Docker socket not available"
ok "OrbStack running"

# ── 2. Load secrets from ~/.yabby/secrets.env ──────────────────────────
# Secrets are stored in a 0600 file, owned by the user. FileVault provides
# at-rest encryption (verified by install.sh). The wizard populates this file.
SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
info "Loading secrets from ${SECRETS_FILE}..."

if [[ ! -f "$SECRETS_FILE" ]]; then
  die "Secrets file not found: ${SECRETS_FILE}. Run the wizard (scripts/wizard.py) first."
fi

# Hard permission check — refuse to proceed if the file is world/group readable.
PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
if [[ "$PERMS" != "600" ]]; then
  die "Secrets file permissions are ${PERMS}, expected 600. Run: chmod 600 ${SECRETS_FILE}"
fi

# Auto-export all assignments, then source, then turn off auto-export.
set -a
# shellcheck disable=SC1090
source "$SECRETS_FILE"
set +a

# Sensible defaults for non-secret values that may be absent.
# LIFE_FIREWALL_ENV is deliberately gone: Stalwart has been replaced by Radicale
# and Resend, neither of which needs a smarthost relay env file.
export OPENCLAW_AGENT_NAME="${OPENCLAW_AGENT_NAME:-Yabby}"
export OPENCLAW_ENV_FILE="${OPENCLAW_ENV_FILE:-${HOME}/.yabby/.env}"

# Specialist tokens are now plain env vars in secrets.env (SPECIALIST_*_TOKEN).
# The wizard appends them at register-specialist time; `set -a; source` above
# already exports them for docker compose substitution.

ok "Secrets loaded from ${SECRETS_FILE}"

# ── 3. mlx-lm.server (dual model) ─────────────────────────────────────────────
# Dual-model architecture: tool model (Qwen3-8B) on port 11435 for gateway/
# agent tool calls, reasoning model (Qwen3.5-9B) on port 11436 for host-side
# generation scripts (blog, wiki, ghost-setup). Both use TurboQuant 3-bit KV
# cache compression to stay under the 24 GB wired-memory ceiling.
# See tests/skill-bench/RECOMMENDATION-2026-04-10.md for the full story.

MLX_TOOL_MODEL="${MLX_TOOL_MODEL:-mlx-community/Qwen3-8B-4bit}"
MLX_REASON_MODEL="${MLX_REASON_MODEL:-mlx-community/Qwen3.5-9B-4bit}"
MLX_HOST="${MLX_HOST:-127.0.0.1}"
MLX_TOOL_PORT="${MLX_TOOL_PORT:-11435}"
MLX_REASON_PORT="${MLX_REASON_PORT:-11436}"
MLX_KV_BITS="${MLX_KV_BITS:-3}"
MLX_KV_SCHEME="${MLX_KV_SCHEME:-turboquant}"
MLX_TOOL_LOG="${HOME}/Library/Logs/yabby/mlx-tool.log"
MLX_REASON_LOG="${HOME}/Library/Logs/yabby/mlx-reason.log"
mkdir -p "$(dirname "$MLX_TOOL_LOG")"

info "Checking mlx-lm.server..."
if ! command -v mlx_lm.server &>/dev/null; then
  die "mlx_lm.server not on PATH. Run: uv tool install mlx-lm"
fi

# ── 3a. Tool model (port ${MLX_TOOL_PORT}) ────────────────────────────────────
if curl -sf "http://${MLX_HOST}:${MLX_TOOL_PORT}/v1/models" &>/dev/null; then
  ok "mlx-lm.server (tool) already running on port ${MLX_TOOL_PORT}"
else
  if launchctl list 2>/dev/null | grep -q com.yabby.mlx-tool; then
    info "mlx-lm.server (tool) not running — kickstarting launchd service..."
    launchctl kickstart "gui/$(id -u)/com.yabby.mlx-tool" 2>/dev/null \
      || warn "launchctl kickstart failed — check ${MLX_TOOL_LOG}"
  else
    warn "com.yabby.mlx-tool launchd service not installed yet."
    warn "Falling back to one-shot nohup launch — run scripts/install-launchd.sh to supervise."
    MLX_PREFILL_STEP_SIZE_ARGS=()
    if [[ -n "${MLX_PREFILL_STEP_SIZE:-}" ]]; then
      MLX_PREFILL_STEP_SIZE_ARGS=(--prefill-step-size "$MLX_PREFILL_STEP_SIZE")
    fi
    nohup mlx_lm.server \
      --model "$MLX_TOOL_MODEL" \
      --host "$MLX_HOST" --port "$MLX_TOOL_PORT" \
      --kv-bits "$MLX_KV_BITS" --kv-quant-scheme "$MLX_KV_SCHEME" \
      "${MLX_PREFILL_STEP_SIZE_ARGS[@]}" \
      >> "$MLX_TOOL_LOG" 2>&1 &
    disown
    info "mlx-lm.server (tool) pid=$! (log: $MLX_TOOL_LOG)"
  fi
fi

# ── 3b. Reasoning model (port ${MLX_REASON_PORT}) ────────────────────────────
if curl -sf "http://${MLX_HOST}:${MLX_REASON_PORT}/v1/models" &>/dev/null; then
  ok "mlx-lm.server (reasoning) already running on port ${MLX_REASON_PORT}"
else
  if launchctl list 2>/dev/null | grep -q com.yabby.mlx-reason; then
    info "mlx-lm.server (reasoning) not running — kickstarting launchd service..."
    launchctl kickstart "gui/$(id -u)/com.yabby.mlx-reason" 2>/dev/null \
      || warn "launchctl kickstart failed — check ${MLX_REASON_LOG}"
  else
    warn "com.yabby.mlx-reason launchd service not installed yet."
    warn "Falling back to one-shot nohup launch — run scripts/install-launchd.sh to supervise."
    MLX_PREFILL_STEP_SIZE_ARGS=()
    if [[ -n "${MLX_PREFILL_STEP_SIZE:-}" ]]; then
      MLX_PREFILL_STEP_SIZE_ARGS=(--prefill-step-size "$MLX_PREFILL_STEP_SIZE")
    fi
    nohup mlx_lm.server \
      --model "$MLX_REASON_MODEL" \
      --host "$MLX_HOST" --port "$MLX_REASON_PORT" \
      --kv-bits "$MLX_KV_BITS" --kv-quant-scheme "$MLX_KV_SCHEME" \
      "${MLX_PREFILL_STEP_SIZE_ARGS[@]}" \
      >> "$MLX_REASON_LOG" 2>&1 &
    disown
    info "mlx-lm.server (reasoning) pid=$! (log: $MLX_REASON_LOG)"
  fi
fi

# ── 4. Wait for mlx-lm health (both models) ──────────────────────────────────
info "Waiting for mlx-lm tool model on port ${MLX_TOOL_PORT}..."
for i in $(seq 1 90); do
  if curl -sf "http://${MLX_HOST}:${MLX_TOOL_PORT}/v1/models" &>/dev/null; then
    break
  fi
  if [[ $i -eq 90 ]]; then
    die "mlx-lm.server (tool) failed to respond after 90s — check $MLX_TOOL_LOG"
  fi
  sleep 1
done
ok "mlx-lm.server (tool) healthy"

info "Waiting for mlx-lm reasoning model on port ${MLX_REASON_PORT}..."
for i in $(seq 1 90); do
  if curl -sf "http://${MLX_HOST}:${MLX_REASON_PORT}/v1/models" &>/dev/null; then
    break
  fi
  if [[ $i -eq 90 ]]; then
    die "mlx-lm.server (reasoning) failed to respond after 90s — check $MLX_REASON_LOG"
  fi
  sleep 1
done
ok "mlx-lm.server (reasoning) healthy"

# ── 5. Verify the configured models are loaded ──────────────────────────────
if curl -sf "http://${MLX_HOST}:${MLX_TOOL_PORT}/v1/models" 2>/dev/null \
    | grep -q "$MLX_TOOL_MODEL"; then
  ok "${MLX_TOOL_MODEL} loaded (tool)"
else
  warn "${MLX_TOOL_MODEL} not in /v1/models — check $MLX_TOOL_LOG"
fi

if curl -sf "http://${MLX_HOST}:${MLX_REASON_PORT}/v1/models" 2>/dev/null \
    | grep -q "$MLX_REASON_MODEL"; then
  ok "${MLX_REASON_MODEL} loaded (reasoning)"
else
  warn "${MLX_REASON_MODEL} not in /v1/models — check $MLX_REASON_LOG"
fi

# ── 6. Grype scan (non-blocking background) ───────────────────────────────────
if command -v grype &>/dev/null; then
  info "Running Grype vulnerability scan in background..."
  LOG_DIR="${HOME}/Library/Logs/yabby"
  mkdir -p "$LOG_DIR"
  (
    cd "$YABBY_DIR"
    grep -E '^\s+image:' docker-compose.yml \
      | awk '{print $2}' \
      | while read -r img; do
          grype "$img" --fail-on critical \
            >> "${LOG_DIR}/grype.log" 2>&1 || \
            warn "Grype found critical CVEs in ${img} — check ${LOG_DIR}/grype.log"
        done
  ) &
  disown
else
  warn "grype not installed — skipping image scan (brew install grype)"
fi

# ── 7. Docker Compose up ──────────────────────────────────────────────────────
# openclaw-gateway has a nested-mount situation: ~/.yabby is mounted
# read-only at /home/node/.yabby, and the openclaw-data named volume is
# mounted on top at /home/node/.yabby/state. Docker cannot create the
# state/ directory inside the read-only parent at runtime, so it must already
# exist on the host before `docker compose up`. Pre-create it here.
mkdir -p "${HOME}/.yabby/state"

info "Starting Docker sidecar stack..."
cd "$YABBY_DIR"

# Conditionally include the blog compose file. Detect deployment by the
# presence of GHOST_URL in secrets.env (set by the wizard's blog step).
COMPOSE_ARGS=(-f docker-compose.yml)
if [[ -f "$SECRETS_FILE" ]] && grep -q '^GHOST_URL=' "$SECRETS_FILE" \
   && [[ -f "${YABBY_DIR}/docker-compose.blog.yml" ]]; then
  COMPOSE_ARGS+=(-f docker-compose.blog.yml)
  info "Blog stack enabled (GHOST_URL set) — including docker-compose.blog.yml"
fi

# Pre-down: sweep any stale containers / networks from a prior crashed run
# BEFORE trying `up -d`. Without this, a crashed wizard run leaves half-
# created containers (`Created` but not `Started`) behind, and the next
# `up -d` fails with "container name already in use" because docker refuses
# to silently replace a named container that already exists for the same
# service. `--remove-orphans` doesn't help here — it only removes containers
# for services NOT in the compose file, not stale containers for services
# that ARE. `down` is idempotent on a healthy running stack (brief bounce)
# and a no-op on a truly clean host. We skip --volumes to keep Ghost's
# blog data and any other named volumes intact.
info "Sweeping any stale containers / networks from prior runs..."
docker compose "${COMPOSE_ARGS[@]}" down --remove-orphans 2>&1 \
  | grep -vE "^time=|^$" || true

docker compose "${COMPOSE_ARGS[@]}" up -d --remove-orphans
ok "docker compose up -d complete"

# ── 8. Wait for all containers healthy ───────────────────────────────────────
info "Waiting for containers to become healthy..."
DEADLINE=$(( $(date +%s) + 120 ))
while true; do
  UNHEALTHY=$(docker compose "${COMPOSE_ARGS[@]}" ps --format json 2>/dev/null \
    | python3 -c "
import sys, json
data = sys.stdin.read().strip()
lines = [l for l in data.splitlines() if l.strip()]
bad = 0
for line in lines:
    try:
        c = json.loads(line)
    except Exception:
        continue
    state  = c.get('State', '')
    health = c.get('Health', '')
    if health == '':
        # No healthcheck — just require running state
        if state != 'running':
            bad += 1
    elif health not in ('healthy',):
        bad += 1
print(bad)
" 2>/dev/null || echo "99")

  if [[ "$UNHEALTHY" -eq 0 ]]; then
    ok "All containers healthy"
    break
  fi

  if [[ $(date +%s) -ge $DEADLINE ]]; then
    warn "Timed out waiting for containers — check: docker compose ps"
    docker compose "${COMPOSE_ARGS[@]}" ps
    break
  fi
  sleep 3
done

# ── 9. Tailscale serve for Dozzle ─────────────────────────────────────────────
# Conditional on TAILSCALE_EXIT_NODE=true (set in ~/.yabby/config or Keychain).
TAILSCALE_EXIT_NODE="${TAILSCALE_EXIT_NODE:-$(config_get TAILSCALE_EXIT_NODE)}"
TAILSCALE_EXIT_NODE="${TAILSCALE_EXIT_NODE:-false}"
if [[ "${TAILSCALE_EXIT_NODE}" == "true" ]] && command -v tailscale &>/dev/null; then
  info "Configuring Tailscale serve for Dozzle..."
  # --bg is idempotent — safe to re-run
  tailscale serve --bg http://127.0.0.1:9999 2>/dev/null || \
    warn "tailscale serve failed — Dozzle may not be reachable on Tailscale"
  ok "Tailscale serve configured for Dozzle"
elif ! command -v tailscale &>/dev/null; then
  warn "tailscale not on PATH — skipping Dozzle expose"
else
  info "Tailscale exit node not enabled (TAILSCALE_EXIT_NODE != true) — skipping serve"
fi

# ── 10. Status summary ────────────────────────────────────────────────────────
TAILSCALE_IP="$(tailscale ip -4 2>/dev/null || echo 'unavailable')"

printf "\n${BOLD}=== Stack Status ===${RESET}\n"
docker compose "${COMPOSE_ARGS[@]}" ps --format "table {{.Name}}\t{{.State}}\t{{.Health}}\t{{.Ports}}" 2>/dev/null || \
  docker compose "${COMPOSE_ARGS[@]}" ps

printf "\n${BOLD}Service URLs:${RESET}\n"
printf "  mlx-lm (tool)   http://${MLX_HOST}:${MLX_TOOL_PORT}/v1 (${MLX_TOOL_MODEL})\n"
printf "  mlx-lm (reason) http://${MLX_HOST}:${MLX_REASON_PORT}/v1 (${MLX_REASON_MODEL})\n"
printf "  OpenClaw        http://127.0.0.1:18789\n"
printf "  Dozzle (local)  http://127.0.0.1:9999\n"
if [[ "${TAILSCALE_EXIT_NODE}" == "true" ]]; then
  printf "  Dozzle (TS)     https://%s:9999  (via tailscale serve)\n" "$TAILSCALE_IP"
fi
printf "  SearXNG         http://127.0.0.1:8888\n"
printf "  Radicale CalDAV http://127.0.0.1:5232\n"

# ── 11. Persistent tmux monitoring session ────────────────────────────────────
# Services run under launchd/Docker (proper crash recovery). The tmux session
# provides a named dashboard you can attach to from any SSH session:
#   ssh claw-ts -t 'tmux attach -t yabby'
if command -v tmux &>/dev/null; then
  SESSION="yabby"
  if ! tmux has-session -t "$SESSION" 2>/dev/null; then
    # logs window — live container log stream
    tmux new-session -d -s "$SESSION" -n "logs" \
      "cd ${YABBY_DIR} && docker compose logs -f; exec bash"
    # health window — watch health check every 60s
    tmux new-window -t "${SESSION}:" -n "health" \
      "watch -n 60 bash ${YABBY_DIR}/scripts/health-check.sh 2>&1; exec bash"
    # shell window — interactive shell, selected by default
    tmux new-window -t "${SESSION}:" -n "shell"
    tmux select-window -t "${SESSION}:shell"
    ok "tmux session '${SESSION}' created"
    ok "  logs   — docker compose logs -f"
    ok "  health — watch health-check.sh (60s)"
    ok "  shell  — interactive"
  else
    # Session exists — refresh the logs window (stack may have restarted)
    tmux send-keys -t "${SESSION}:logs" "" Enter 2>/dev/null || true
    ok "tmux session '${SESSION}' already running"
  fi
  info "Attach: ssh claw-ts -t 'tmux attach -t ${SESSION}'"
else
  warn "tmux not found — skipping monitoring session (brew install tmux)"
fi

printf "\n${GREEN}${BOLD}yabby started successfully.${RESET}\n\n"
