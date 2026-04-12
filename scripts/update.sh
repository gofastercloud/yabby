#!/usr/bin/env bash
# scripts/update.sh — Update yabby in-place.
#
# 1. Pulls latest git (fast-forward only — never rebases or force-pushes)
# 2. Re-pins all Docker image digests in docker-compose.yml
# 3. Pulls updated images and does a rolling restart via docker compose up -d
# 4. Upgrades mlx-vlm, re-applies local patches, and kickstarts the mlx-vlm launchd service
# 5. Runs the health check
#
# Run manually:  bash scripts/update.sh
# Scheduled via launchd (weekly):  install-launchd.sh creates the plist
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

# check_upstream_mlx_prs — drift-prevention for our local mlx patches.
#
# We carry two local patches in scripts/apply-mlx-patches.sh for upstream bugs
# that now have open PRs. When either merges and ships in a release, the local
# patch becomes redundant and will eventually fail to apply against drifted
# upstream code. This function queries each PR's state via `gh` and warns if
# it has merged, so the user knows to bump the mlx-vlm pin and retire the
# corresponding patch.
#
# Informational only — never fails the update run, never hard-depends on gh.
check_upstream_mlx_prs() {
  if ! command -v gh &>/dev/null; then
    info "Skipping upstream PR drift check (gh not available)"
    return 0
  fi
  # Probe auth/network cheaply. `gh auth status` exits non-zero on either
  # unauthenticated or no-network; both map to the same skip path.
  if ! gh auth status &>/dev/null; then
    info "Skipping upstream PR drift check (gh not authenticated or offline)"
    return 0
  fi

  # Two tracked PRs: bug_id|repo|number|description
  local prs=(
    "1|ml-explore/mlx-lm|1142|mlx-lm gemma4 tool parser (empty match ValueError)"
    "2|Blaizzy/mlx-vlm|974|mlx-vlm streaming tool-call markup leak"
  )

  local entry bug_id repo num desc json state merged_at
  for entry in "${prs[@]}"; do
    IFS='|' read -r bug_id repo num desc <<<"$entry"
    if ! json="$(gh pr view "$num" --repo "$repo" --json state,mergedAt 2>/dev/null)"; then
      warn "Upstream PR ${repo}#${num} returned 404 — may have been closed, manual check required (bug #${bug_id}: ${desc})"
      continue
    fi
    state="$(printf '%s' "$json" | grep -o '"state":"[^"]*"' | head -1 | cut -d'"' -f4)"
    merged_at="$(printf '%s' "$json" | grep -o '"mergedAt":"[^"]*"' | head -1 | cut -d'"' -f4)"
    if [[ "$state" == "MERGED" ]]; then
      local merged_day="${merged_at%%T*}"
      warn "Upstream fix for ${desc} has merged (${repo}#${num}, merged ${merged_day:-unknown}). Bump mlx-vlm pin in install.sh and retire the bug #${bug_id} patch in scripts/apply-mlx-patches.sh"
    fi
  done
  return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

# Allow override from a persistent config file (written by the setup wizard).
CONFIG_FILE="${HOME}/.yabby/config"

# Read a single key=value pair from the config file. Never source the file.
# Sourcing would allow arbitrary code execution if the agent were manipulated
# into writing shell code into ~/.yabby/config (Threat 2 in threat model).
config_get() {
  [[ -f "$CONFIG_FILE" ]] || { printf ""; return; }
  grep -m1 "^${1}=" "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'"
}

# YABBY_DIR may be overridden by config; fall back to script-relative.
_dir_override="$(config_get YABBY_DIR)"
[[ -n "$_dir_override" ]] && YABBY_DIR="$_dir_override"
YABBY_DIR="${YABBY_DIR:-$(dirname "$SCRIPT_DIR")}"

printf "\n${BOLD}=== yabby — Update ===${RESET}\n\n"

# ── 1. Git pull ────────────────────────────────────────────────────────────────
info "Pulling latest from git..."
cd "$YABBY_DIR"

git fetch origin

LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse @{u} 2>/dev/null || echo "")

if [[ -z "$REMOTE" ]]; then
  warn "No upstream tracking branch — skipping git pull"
elif [[ "$LOCAL" == "$REMOTE" ]]; then
  ok "Already up to date ($(git rev-parse --short HEAD))"
else
  git merge --ff-only origin/main \
    || die "git merge --ff-only failed — local commits present. Resolve manually."
  ok "Updated to $(git rev-parse --short HEAD)"
fi

# ── 2. Re-pin Docker image digests ───────────────────────────────────────────
info "Re-pinning Docker image digests..."

COMPOSE_FILE="${YABBY_DIR}/docker-compose.yml"
CHANGED=0

docker info &>/dev/null || die "Docker not running — start OrbStack first"

# Extract image references (base image without existing digest).
# Bash 3.2 compatible: while-read loop (no `mapfile`). Include "library/" prefix
# for Docker Hub official images like `alpine` that have no namespace.
grep -E '^\s+image:' "$COMPOSE_FILE" \
  | awk '{print $2}' \
  | sed 's/@sha256:[0-9a-f]*//' \
  | while read -r IMAGE; do
  [[ -z "$IMAGE" ]] && continue
  info "Updating ${IMAGE}..."

  # Pull latest
  if ! docker pull "$IMAGE" 2>&1; then
    warn "Failed to pull ${IMAGE} — keeping existing digest"
    continue
  fi

  # Get new digest
  DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "$IMAGE" 2>/dev/null || echo "")
  if [[ -z "$DIGEST" || "$DIGEST" != *"@sha256:"* ]]; then
    warn "No digest for ${IMAGE} — skipping pin"
    continue
  fi

  NEW_DIGEST="${DIGEST##*@}"
  # BASE_IMAGE comes from the compose file (short form), not from the
  # RepoDigests which may include "docker.io/library/" prefixes that don't
  # match what's in docker-compose.yml.
  BASE_IMAGE="${IMAGE}"

  # Update in docker-compose.yml
  # Replace existing pinned or unpinned reference with newly pinned one
  if grep -qF "${BASE_IMAGE}" "$COMPOSE_FILE"; then
    sed -i '' -E \
      "s|image: ${BASE_IMAGE}(@sha256:[0-9a-f]*)?|image: ${BASE_IMAGE}@${NEW_DIGEST}|g" \
      "$COMPOSE_FILE" 2>/dev/null || \
    sed -i -E \
      "s|image: ${BASE_IMAGE}(@sha256:[0-9a-f]*)?|image: ${BASE_IMAGE}@${NEW_DIGEST}|g" \
      "$COMPOSE_FILE"
    ok "  Pinned: ${BASE_IMAGE##*/} → ${NEW_DIGEST:0:20}..."
    CHANGED=1
  fi
done

if [[ $CHANGED -eq 1 ]]; then
  git diff --stat "$COMPOSE_FILE" 2>/dev/null || true
  ok "docker-compose.yml updated with new digests"
else
  ok "All image digests unchanged"
fi

# ── 3. Build locally-built images + rolling restart ──────────────────────────
# Services with `build:` directives (openclaw-gateway slim rebuild,
# prompt-shield) must be rebuilt from the freshly-pulled git checkout before
# `up -d`. `--build` only rebuilds services that have a build context;
# registry-pinned services are unaffected.
info "Rebuilding locally-built images..."
cd "$YABBY_DIR"
docker compose build --pull 2>&1 || warn "docker compose build failed — continuing with existing images"
info "Applying update — rolling docker compose up -d..."
docker compose up -d
ok "docker compose up -d complete"

# Brief wait for containers to settle
sleep 5

# ── 4. mlx-vlm upgrade + re-apply local patches ──────────────────────────────
# The inference backend is mlx_vlm.server installed via `uv tool install`.
# We upgrade it in place, re-apply our two local upstream-bug patches (see
# scripts/apply-mlx-patches.sh), and kickstart the supervised launchd job
# so the new binary is picked up. A failure in any step only warns — the
# main Docker stack is already up from step 3, so we don't want to fail
# the whole update run on a backend hiccup.
info "Upgrading mlx-vlm via uv tool..."
if command -v uv &>/dev/null; then
  if uv tool upgrade mlx-vlm 2>&1; then
    ok "mlx-vlm upgraded (or already latest)"
  else
    warn "uv tool upgrade mlx-vlm failed — continuing with existing version"
  fi

  # Drift check: warn if either upstream PR has merged and our local patches
  # may now be redundant. Never fails the update run.
  check_upstream_mlx_prs

  PATCH_SCRIPT="${SCRIPT_DIR}/apply-mlx-patches.sh"
  if [[ -x "$PATCH_SCRIPT" || -f "$PATCH_SCRIPT" ]]; then
    info "Re-applying local mlx patches..."
    if bash "$PATCH_SCRIPT"; then
      ok "mlx patches re-applied"
    else
      warn "apply-mlx-patches.sh returned non-zero — check output above"
    fi
  else
    warn "apply-mlx-patches.sh not found at ${PATCH_SCRIPT} — skipping patch re-apply"
  fi

  # Kickstart the supervised mlx-vlm launchd service so the new binary is
  # picked up. If the user hasn't installed launchd agents yet (fresh
  # install / dev box), the service won't exist — warn rather than fail.
  MLX_LABEL="com.yabby.mlx-vlm"
  MLX_TARGET="gui/$(id -u)/${MLX_LABEL}"
  if launchctl print "$MLX_TARGET" &>/dev/null; then
    info "Kickstarting ${MLX_LABEL}..."
    if launchctl kickstart -k "$MLX_TARGET" 2>&1; then
      ok "mlx-vlm service kicked"
    else
      warn "launchctl kickstart ${MLX_LABEL} failed"
    fi
  else
    warn "${MLX_LABEL} not loaded — run scripts/install-launchd.sh to install it"
  fi
else
  warn "uv not on PATH — skipping mlx-vlm upgrade"
fi

# ── 5. Health check ───────────────────────────────────────────────────────────
info "Running health check..."
if bash "${SCRIPT_DIR}/health-check.sh"; then
  ok "Health check passed"
else
  warn "Some health checks failed — check output above"
fi

printf "\n${GREEN}${BOLD}Update complete.${RESET}\n\n"
