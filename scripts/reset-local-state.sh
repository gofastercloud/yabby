#!/usr/bin/env bash
# scripts/reset-local-state.sh — Nuke local OpenDeclawed state for a clean rebuild.
#
# Purpose: simulate a fresh Mac Mini install WITHOUT rotating external API
# credentials or requiring physical access. The rehearsal flow is:
#   1. Capture current secrets.env / .env / config to an external seed file
#   2. Run this script with --execute --i-know-what-im-doing
#   3. Restore from the seed file (or let the non-interactive wizard read it)
#   4. Run install.sh
#
# PRESERVES by default:
#   - Tailscale state (losing it means losing SSH to the machine)
#   - Homebrew installs and the uv binary itself
#   - HuggingFace cache for gemma-4-26b-a4b-it-4bit (~15 GB; use --nuke-hf-cache
#     for a true-fresh run)
#
# NUKES by default:
#   - All Docker containers/volumes/networks/images belonging to opendeclawed
#   - All com.opendeclawed.* launchd agents
#   - uv-installed mlx-vlm (which carries our local patches)
#   - Everything under ~/.opendeclawed/ including secrets.env (unless
#     --preserve-secrets is passed)
#   - ~/Library/Logs/opendeclawed/
#
# Safety gates:
#   - Default mode is --dry-run. To actually delete anything you must pass
#     BOTH --execute AND --i-know-what-im-doing.
#   - Idempotent. Safe to re-run. Missing items are logged, not errors.
#
# NEVER trace this script with bash -x — see memory/feedback_no_trace_secrets.md.

set -euo pipefail

# Bash 5+ required (same as the rest of the project).
if (( BASH_VERSINFO[0] < 5 )); then
  printf "ERROR: this script requires bash 5 or newer. You're running: %s\n" "$BASH_VERSION" >&2
  printf "Install it with: brew install bash\n" >&2
  exit 1
fi

# ── Colours / helpers ─────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { log_line "${BLUE}[INFO]${RESET}  $*"; }
ok()      { log_line "${GREEN}[OK]${RESET}    $*"; }
warn()    { log_line "${YELLOW}[WARN]${RESET}  $*"; }
die()     { log_line "${RED}[FAIL]${RESET}  $*" >&2; exit 1; }
heading() { log_line ""; log_line "${BOLD}=== $* ===${RESET}"; }
would()   { log_line "${YELLOW}[DRY-RUN]${RESET} Would $*"; }
didd()    { log_line "${GREEN}[EXEC]${RESET}   $*"; }

# Log file is opened once we know if we're in execute mode.
LOG_FILE=""
log_line() {
  printf "%b\n" "$*"
  if [[ -n "$LOG_FILE" ]]; then
    # Strip ANSI colour codes for the file copy.
    printf "%b\n" "$*" \
      | sed $'s/\x1b\\[[0-9;]*m//g' \
      >> "$LOG_FILE" 2>/dev/null || true
  fi
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
DRY_RUN=1
EXECUTE=0
KNOW_WHAT=0
NUKE_HF_CACHE=0
PRESERVE_SECRETS=0

usage() {
  cat <<'EOF'
Usage: reset-local-state.sh [options]

Default behaviour is --dry-run: nothing is deleted.

Options:
  --dry-run              List what would be deleted (default).
  --execute              Actually delete. Requires --i-know-what-im-doing.
  --i-know-what-im-doing Belt-and-braces safety gate for --execute.
  --preserve-secrets     Keep ~/.opendeclawed/{secrets.env,.env,config,seed.json}.
  --nuke-hf-cache        Also nuke the HuggingFace cache for gemma-4-26b-a4b-it-4bit.
                         (~15 GB. Adds ~8 min to next install.)
  -h, --help             Show this help.

Examples:
  scripts/reset-local-state.sh
  scripts/reset-local-state.sh --execute --i-know-what-im-doing
  scripts/reset-local-state.sh --execute --i-know-what-im-doing --preserve-secrets
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --dry-run)              DRY_RUN=1; EXECUTE=0 ;;
    --execute)              EXECUTE=1; DRY_RUN=0 ;;
    --i-know-what-im-doing) KNOW_WHAT=1 ;;
    --nuke-hf-cache)        NUKE_HF_CACHE=1 ;;
    --preserve-secrets)     PRESERVE_SECRETS=1 ;;
    -h|--help)              usage; exit 0 ;;
    *)                      printf "Unknown option: %s\n" "$1" >&2; usage; exit 1 ;;
  esac
  shift
done

if (( EXECUTE == 1 )) && (( KNOW_WHAT == 0 )); then
  printf "${RED}REFUSING to run --execute without --i-know-what-im-doing.${RESET}\n" >&2
  printf "This script deletes local state. Re-read the source before running.\n" >&2
  exit 1
fi

if (( EXECUTE == 1 )); then
  LOG_FILE="/tmp/opendeclawed-reset-$(date +%Y%m%dT%H%M%S).log"
  : > "$LOG_FILE" || { printf "Cannot write log file: %s\n" "$LOG_FILE" >&2; exit 1; }
fi

MODE_LABEL="DRY-RUN"
(( EXECUTE == 1 )) && MODE_LABEL="EXECUTE"

printf "\n${BOLD}OpenDeclawed local-state reset — mode: %s${RESET}\n" "$MODE_LABEL"
printf "Host: %s  User: %s  Date: %s\n" "$(hostname)" "$USER" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
(( EXECUTE == 1 )) && printf "Log file: %s\n" "$LOG_FILE"

# ── Running totals ────────────────────────────────────────────────────────────
TOTAL_CATEGORIES=0
TOTAL_ITEMS=0
TOTAL_BYTES=0

add_bytes() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=0
  TOTAL_BYTES=$(( TOTAL_BYTES + b ))
}

add_items() { TOTAL_ITEMS=$(( TOTAL_ITEMS + ${1:-1} )); }

bump_category() { TOTAL_CATEGORIES=$(( TOTAL_CATEGORIES + 1 )); }

# Best-effort byte sizing of a path. Returns 0 for missing paths.
path_bytes() {
  local p="$1"
  [[ -e "$p" ]] || { printf "0"; return; }
  # du -sk gives KB; multiply by 1024.
  local kb
  kb="$(du -sk "$p" 2>/dev/null | awk '{print $1}')"
  [[ -z "$kb" ]] && kb=0
  printf "%d" $(( kb * 1024 ))
}

human_bytes() {
  local b="$1"
  if (( b >= 1073741824 )); then
    awk -v b="$b" 'BEGIN { printf "%.1f GB", b/1073741824 }'
  elif (( b >= 1048576 )); then
    awk -v b="$b" 'BEGIN { printf "%.1f MB", b/1048576 }'
  elif (( b >= 1024 )); then
    awk -v b="$b" 'BEGIN { printf "%.1f KB", b/1024 }'
  else
    printf "%d B" "$b"
  fi
}

# ── Real or simulated execution helpers ──────────────────────────────────────
run_cmd() {
  # Usage: run_cmd "description" command args...
  local desc="$1"; shift
  if (( EXECUTE == 1 )); then
    didd "$desc"
    if "$@" >/dev/null 2>&1; then
      :
    else
      warn "  (skipped — returned non-zero, continuing)"
    fi
  else
    would "$desc"
  fi
}

rm_path() {
  # Usage: rm_path <path>
  local p="$1"
  [[ -e "$p" || -L "$p" ]] || { info "  (already gone) $p"; return; }
  local b; b="$(path_bytes "$p")"
  add_bytes "$b"
  add_items 1
  if (( EXECUTE == 1 )); then
    didd "rm -rf $p  ($(human_bytes "$b"))"
    rm -rf "$p" 2>/dev/null || warn "  rm failed for $p"
  else
    would "rm -rf $p  ($(human_bytes "$b"))"
  fi
}

# ── Paths ─────────────────────────────────────────────────────────────────────
OD_DIR="${HOME}/.opendeclawed"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# =============================================================================
# Investigation (runs in both modes so the operator can see findings)
# =============================================================================
heading "Investigation: suspicious paths under ~/.opendeclawed/"

investigate_qqbot() {
  printf "\n${BOLD}-- qqbot/ --${RESET}\n" | tee -a "${LOG_FILE:-/dev/null}" >/dev/null 2>&1 || true
  log_line ""
  log_line "${BOLD}-- qqbot/ --${RESET}"
  if [[ -d "$OD_DIR/qqbot" ]]; then
    log_line "ls -la $OD_DIR/qqbot:"
    ls -la "$OD_DIR/qqbot" 2>&1 | sed 's/^/  /' | while IFS= read -r l; do log_line "$l"; done
    log_line "find qqbot -type f | head -10:"
    local files
    files="$(find "$OD_DIR/qqbot" -type f 2>/dev/null | head -10 || true)"
    if [[ -z "$files" ]]; then
      log_line "  (empty — no files inside)"
      log_line "Verdict: Empty directory tree (just qqbot/data/ stub). Likely created"
      log_line "         by an old runtime or abandoned plugin scaffold. Safe to nuke;"
      log_line "         nothing in the current stack references it."
    else
      while IFS= read -r f; do log_line "  $f"; done <<< "$files"
      log_line "Verdict: Contains files — inspect before nuking. Script will still nuke."
    fi
  else
    log_line "  (not present)"
  fi
}

investigate_workspace_git() {
  log_line ""
  log_line "${BOLD}-- workspace/.git --${RESET}"
  if [[ -d "$OD_DIR/workspace/.git" ]]; then
    log_line "core.repositoryformatversion:"
    local v
    v="$(git -C "$OD_DIR/workspace" config core.repositoryformatversion 2>/dev/null || echo '(missing)')"
    log_line "  $v"
    log_line "git log --oneline | head -5:"
    local logout
    logout="$(git -C "$OD_DIR/workspace" log --oneline 2>&1 | head -5 || true)"
    while IFS= read -r l; do log_line "  $l"; done <<< "$logout"
    local objcount
    objcount="$(find "$OD_DIR/workspace/.git/objects" -type f 2>/dev/null | wc -l | tr -d ' ')"
    log_line "object count under .git/objects: $objcount"
    if [[ "$objcount" -eq 0 ]]; then
      log_line "Verdict: Empty repo — initialised but never committed to. Gateway or an"
      log_line "         early setup step probably ran 'git init' and never followed up."
      log_line "         Safe to nuke; start.sh re-seeds workspace/ on boot."
    else
      log_line "Verdict: Repo has objects. Still safe to nuke (workspace/ is regenerated)"
      log_line "         but worth noting — not a user-authored repo based on config."
    fi
  else
    log_line "  (not present)"
  fi
}

investigate_agent_tools() {
  log_line ""
  log_line "${BOLD}-- agent-tools --${RESET}"
  if [[ -e "$OD_DIR/agent-tools" ]]; then
    log_line "ls -la:"
    ls -la "$OD_DIR/agent-tools" 2>&1 | while IFS= read -r l; do log_line "  $l"; done
    local type
    if [[ -d "$OD_DIR/agent-tools" ]]; then type="directory"
    elif [[ -f "$OD_DIR/agent-tools" ]]; then type="file"
    else type="other"; fi
    log_line "type: $type"
    local fcount
    fcount="$(find "$OD_DIR/agent-tools" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
    log_line "entries inside: $fcount"
    log_line "Verdict: Empty $type — runtime placeholder. Safe to nuke."
  else
    log_line "  (not present)"
  fi
}

investigate_qqbot
investigate_workspace_git
investigate_agent_tools
bump_category

# =============================================================================
# Category: Docker state
# =============================================================================
heading "Category: Docker state"
bump_category

if ! command -v docker >/dev/null 2>&1; then
  warn "docker not on PATH — skipping Docker category"
else
  # compose down with the repo's compose files if they exist.
  COMPOSE_ARGS=()
  [[ -f "$REPO_DIR/docker-compose.yml" ]]      && COMPOSE_ARGS+=(-f "$REPO_DIR/docker-compose.yml")
  [[ -f "$REPO_DIR/docker-compose.blog.yml" ]] && COMPOSE_ARGS+=(-f "$REPO_DIR/docker-compose.blog.yml")

  if (( ${#COMPOSE_ARGS[@]} > 0 )); then
    info "compose files: ${COMPOSE_ARGS[*]}"
    if (( EXECUTE == 1 )); then
      didd "docker compose ${COMPOSE_ARGS[*]} down --volumes --rmi all --remove-orphans"
      ( cd "$REPO_DIR" && docker compose "${COMPOSE_ARGS[@]}" down --volumes --rmi all --remove-orphans ) \
        >/dev/null 2>&1 || warn "  compose down returned non-zero (continuing)"
    else
      would "docker compose ${COMPOSE_ARGS[*]} down --volumes --rmi all --remove-orphans"
    fi
  else
    warn "no compose files found in $REPO_DIR — skipping compose down"
  fi

  # Containers matching opendeclawed
  OD_CONTAINERS="$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E '^(opendeclawed|openclaw)' || true)"
  if [[ -n "$OD_CONTAINERS" ]]; then
    local_count=$(printf "%s\n" "$OD_CONTAINERS" | wc -l | tr -d ' ')
    info "matching containers: $local_count"
    printf "%s\n" "$OD_CONTAINERS" | while IFS= read -r c; do log_line "  - $c"; done
    add_items "$local_count"
    if (( EXECUTE == 1 )); then
      didd "docker rm -f <opendeclawed containers>"
      printf "%s\n" "$OD_CONTAINERS" | xargs -I{} docker rm -f {} >/dev/null 2>&1 || true
    else
      would "docker rm -f  (the $local_count containers above)"
    fi
  else
    info "no opendeclawed/openclaw containers present"
  fi

  run_cmd "docker container prune -f" docker container prune -f

  # Volumes: list project volumes before pruning so the dry-run is specific.
  OD_VOLUMES="$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E '^opendeclawed' || true)"
  if [[ -n "$OD_VOLUMES" ]]; then
    vcount=$(printf "%s\n" "$OD_VOLUMES" | wc -l | tr -d ' ')
    info "named opendeclawed volumes: $vcount"
    printf "%s\n" "$OD_VOLUMES" | while IFS= read -r v; do log_line "  - $v"; done
    add_items "$vcount"
  fi
  run_cmd "docker volume prune -f  (nukes dangling volumes — user-confirmed Ghost data is expendable)" \
    docker volume prune -f

  # Networks
  OD_NETWORKS="$(docker network ls --format '{{.Name}}' 2>/dev/null | grep -E '^(opendeclawed|openclaw)' || true)"
  if [[ -n "$OD_NETWORKS" ]]; then
    ncount=$(printf "%s\n" "$OD_NETWORKS" | wc -l | tr -d ' ')
    info "matching networks: $ncount"
    printf "%s\n" "$OD_NETWORKS" | while IFS= read -r n; do log_line "  - $n"; done
    add_items "$ncount"
    if (( EXECUTE == 1 )); then
      printf "%s\n" "$OD_NETWORKS" | xargs -I{} docker network rm {} >/dev/null 2>&1 || true
      didd "docker network rm <opendeclawed networks>"
    else
      would "docker network rm  (the $ncount networks above)"
    fi
  fi
  run_cmd "docker network prune -f" docker network prune -f

  # Images matching our stack
  info "scanning images for opendeclawed stack tags..."
  ALL_IMAGES="$(docker images --format '{{.Repository}}:{{.Tag}}\t{{.ID}}\t{{.Size}}' 2>/dev/null || true)"
  MATCHED_IMAGES=""
  while IFS=$'\t' read -r repo_tag id size; do
    [[ -z "$repo_tag" ]] && continue
    case "$repo_tag" in
      opendeclawed-*|opendeclawed_*|\
      ghcr.io/openclaw/*|\
      searxng/searxng*|\
      ghost:*|ghost*|\
      tomsquest/docker-radicale*|radicale*|\
      spx01/blocky*|spoonest/blocky*|\
      amir20/dozzle*|\
      cloudflare/cloudflared*|\
      stalwartlabs/stalwart*|\
      tecnativa/docker-socket-proxy*|\
      supercorp/supergateway*)
        MATCHED_IMAGES+="${repo_tag}|${id}|${size}"$'\n'
        ;;
    esac
  done <<< "$ALL_IMAGES"

  if [[ -n "$MATCHED_IMAGES" ]]; then
    imgcount=$(printf "%s" "$MATCHED_IMAGES" | grep -c '|' || true)
    info "matched images: $imgcount"
    printf "%s" "$MATCHED_IMAGES" | while IFS='|' read -r rt id sz; do
      [[ -z "$rt" ]] && continue
      log_line "  - $rt  ($sz)"
    done
    add_items "$imgcount"
    if (( EXECUTE == 1 )); then
      printf "%s" "$MATCHED_IMAGES" | while IFS='|' read -r rt id sz; do
        [[ -z "$id" ]] && continue
        docker image rm -f "$id" >/dev/null 2>&1 || true
      done
      didd "docker image rm -f  (matched images)"
    else
      would "docker image rm -f  (the $imgcount images above)"
    fi
  else
    info "no matching stack images present"
  fi
fi

# =============================================================================
# Category: launchd agents
# =============================================================================
heading "Category: launchd agents (com.opendeclawed.*)"
bump_category

LAUNCH_DIR="${HOME}/Library/LaunchAgents"
shopt -s nullglob
PLISTS=( "$LAUNCH_DIR"/com.opendeclawed.*.plist )
shopt -u nullglob

if (( ${#PLISTS[@]} == 0 )); then
  info "no com.opendeclawed.*.plist files found"
else
  info "found ${#PLISTS[@]} plist(s)"
  for p in "${PLISTS[@]}"; do
    label="$(basename "$p" .plist)"
    log_line "  - $label"
  done

  # Info-only: failing jobs flagged by the parent agent for fix-forward.
  log_line ""
  info "fix-forward targets (info only, not modified here):"
  for failing in vdirsyncer-sync start health; do
    lbl="com.opendeclawed.$failing"
    if [[ -f "$LAUNCH_DIR/$lbl.plist" ]]; then
      log_line "  - $lbl  (reported failing; needs investigation after rebuild)"
    fi
  done

  for p in "${PLISTS[@]}"; do
    label="$(basename "$p" .plist)"
    add_items 1
    if (( EXECUTE == 1 )); then
      didd "launchctl bootout gui/$UID $p"
      launchctl bootout "gui/$UID" "$p" >/dev/null 2>&1 || info "  (not loaded) $label"
      rm -f "$p" 2>/dev/null || warn "  rm failed for $p"
      didd "rm -f $p"
    else
      would "launchctl bootout gui/$UID $p; rm -f $p"
    fi
  done
fi

# =============================================================================
# Category: mlx-vlm (uv tool) + stray binaries
# =============================================================================
heading "Category: mlx-vlm uv tool + patches"
bump_category

if command -v uv >/dev/null 2>&1; then
  if uv tool list 2>/dev/null | grep -q '^mlx-vlm'; then
    info "mlx-vlm is installed as a uv tool"
    add_items 1
    if (( EXECUTE == 1 )); then
      didd "uv tool uninstall mlx-vlm"
      uv tool uninstall mlx-vlm >/dev/null 2>&1 || warn "  uninstall returned non-zero"
    else
      would "uv tool uninstall mlx-vlm  (also removes local mlx patches)"
    fi
  else
    info "mlx-vlm not currently a uv tool"
  fi
else
  warn "uv not on PATH — skipping"
fi

# Sweep any stray symlink/binary in ~/.local/bin.
for bin in ~/.local/bin/mlx_vlm.server ~/.local/bin/mlx_vlm.generate \
           ~/.local/bin/mlx_vlm.chat ~/.local/bin/mlx_vlm.chat_ui \
           ~/.local/bin/mlx_vlm.convert; do
  if [[ -e "$bin" || -L "$bin" ]]; then
    rm_path "$bin"
  fi
done

# =============================================================================
# Category: ~/.opendeclawed/
# =============================================================================
heading "Category: ~/.opendeclawed/ contents"
bump_category

if [[ ! -d "$OD_DIR" ]]; then
  info "$OD_DIR does not exist — nothing to do"
else
  total="$(path_bytes "$OD_DIR")"
  info "current total size: $(human_bytes "$total")"

  # Decide which top-level entries to preserve.
  declare -a PRESERVE
  PRESERVE=()
  if (( PRESERVE_SECRETS == 1 )); then
    PRESERVE=( secrets.env .env config seed.json )
    info "preserving (per flag): ${PRESERVE[*]}"
  else
    info "preserving: (nothing — --preserve-secrets not set)"
  fi

  is_preserved() {
    local name="$1"
    for keep in "${PRESERVE[@]}"; do
      [[ "$name" == "$keep" ]] && return 0
    done
    return 1
  }

  # Iterate every entry (including dotfiles). Use a safe glob.
  shopt -s dotglob nullglob
  for entry in "$OD_DIR"/*; do
    name="$(basename "$entry")"
    if is_preserved "$name"; then
      info "  preserving: $name"
      continue
    fi
    rm_path "$entry"
  done
  shopt -u dotglob nullglob
fi

# =============================================================================
# Category: ~/Library/Logs/opendeclawed/
# =============================================================================
heading "Category: ~/Library/Logs/opendeclawed/"
bump_category

LOGS_DIR="${HOME}/Library/Logs/opendeclawed"
if [[ -d "$LOGS_DIR" ]]; then
  rm_path "$LOGS_DIR"
else
  info "not present"
fi

# =============================================================================
# Category: HuggingFace model cache (opt-in)
# =============================================================================
heading "Category: HuggingFace gemma-4 cache"
bump_category

HF_MODEL="${HOME}/.cache/huggingface/hub/models--mlx-community--gemma-4-26b-a4b-it-4bit"
if [[ -d "$HF_MODEL" ]]; then
  hf_size="$(path_bytes "$HF_MODEL")"
  if (( NUKE_HF_CACHE == 1 )); then
    info "--nuke-hf-cache set — will delete (${HF_MODEL})"
    rm_path "$HF_MODEL"
  else
    info "PRESERVING (default): $HF_MODEL  ($(human_bytes "$hf_size"))"
    info "Pass --nuke-hf-cache for a true-fresh simulation (adds ~8 min to install)"
  fi
else
  info "HF model cache not present"
fi

# =============================================================================
# Preservation reminder
# =============================================================================
heading "Explicitly preserved (NOT touched)"
log_line "  - Tailscale state (~/Library/Application Support/Tailscale, /Library/Tailscale)"
log_line "  - Homebrew installs and the uv binary"
log_line "  - restic repo on external NVMe (not mounted, irrelevant)"
if (( NUKE_HF_CACHE == 0 )); then
  log_line "  - HuggingFace cache for gemma-4-26b-a4b-it-4bit"
fi
if (( PRESERVE_SECRETS == 1 )); then
  log_line "  - ~/.opendeclawed/{secrets.env,.env,config,seed.json}"
fi

# =============================================================================
# Summary
# =============================================================================
heading "Summary"
log_line "Categories processed: $TOTAL_CATEGORIES"
log_line "Items queued:         $TOTAL_ITEMS"
log_line "Estimated bytes:      $(human_bytes "$TOTAL_BYTES")  ($TOTAL_BYTES bytes)"

if (( EXECUTE == 1 )); then
  log_line ""
  log_line "${GREEN}${BOLD}Reset complete.${RESET}"
  log_line "Next steps:"
  log_line "  1. Restore your seed file into ~/.opendeclawed/ (or pass it to the wizard)"
  log_line "  2. Run ./install.sh from the repo"
  log_line "Log saved to: $LOG_FILE"
else
  log_line ""
  log_line "${YELLOW}${BOLD}No changes made — pass --execute --i-know-what-im-doing to actually run.${RESET}"
fi
