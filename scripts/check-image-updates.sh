#!/usr/bin/env bash
# scripts/check-image-updates.sh — Check pinned container images for upstream updates.
#
# Compares SHA256-pinned digests in docker-compose.yml against the upstream
# registry's :latest tag. Reports which images have newer versions available.
# Does NOT pull, restart, or modify anything — monitor-only.
#
# Results written to ~/.yabby/tool-results/image-updates/<date>.json for the
# agent to read and alert on. The script also Telegrams directly when
# updates are found.
#
# Usage:
#   bash scripts/check-image-updates.sh        # normal run
#   bash scripts/check-image-updates.sh --dry   # skip Telegram, just write results
#
# Requirements: docker (with manifest inspect), yq, bash 5+.
# Runs on the host via launchd (com.yabby.check-image-updates).
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 2; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

DRY_RUN=0
[[ "${1:-}" == "--dry" ]] && DRY_RUN=1

# ── Secrets ─────────────────────────────────────────────────────────────
SECRETS_FILE="${HOME}/.yabby/secrets.env"
if [[ -f "$SECRETS_FILE" ]]; then
  set -a; source "$SECRETS_FILE"; set +a
fi

# ── Logging ─────────────────────────────────────────────────────────────
if [[ -d "${HOME}/Library" ]]; then
  LOG_DIR="${HOME}/Library/Logs/yabby"
else
  LOG_DIR="/tmp/yabby-logs"
fi
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/check-image-updates.log"
LOG_SIZE="$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)"
if [[ -f "$LOG_FILE" ]] && [[ "$LOG_SIZE" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== check-image-updates — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Prerequisites ───────────────────────────────────────────────────────
command -v docker >/dev/null 2>&1 || die "docker not found"
command -v yq     >/dev/null 2>&1 || die "yq not found (brew install yq)"

# ── Extract pinned images from compose files ────────────────────────────
COMPOSE_FILES=("${YABBY_DIR}/docker-compose.yml")
[[ -f "${YABBY_DIR}/docker-compose.blog.yml" ]] && COMPOSE_FILES+=("${YABBY_DIR}/docker-compose.blog.yml")

declare -A PINNED_IMAGES=()  # image_base → pinned_digest

for cf in "${COMPOSE_FILES[@]}"; do
  while IFS= read -r img; do
    [[ -z "$img" ]] && continue
    # Skip locally-built images (yabby/*)
    [[ "$img" == yabby/* ]] && continue
    if [[ "$img" == *"@sha256:"* ]]; then
      base="${img%%@sha256:*}"
      digest="${img##*@sha256:}"
      PINNED_IMAGES["$base"]="sha256:${digest}"
    fi
  done < <(yq '.services[].image' "$cf" 2>/dev/null)
done

if [[ ${#PINNED_IMAGES[@]} -eq 0 ]]; then
  warn "no SHA256-pinned images found in compose files"
  exit 0
fi

info "checking ${#PINNED_IMAGES[@]} pinned images for upstream updates..."

# ── Check each image ───────────────────────────────────────────────────
UPDATES_AVAILABLE=()
CHECKED=0
ERRORS=0

for base in "${!PINNED_IMAGES[@]}"; do
  pinned="${PINNED_IMAGES[$base]}"
  short_digest="${pinned:7:12}"  # first 12 chars of digest

  # Determine the tag to check — use :latest unless image has a specific tag
  if [[ "$base" == *:* ]]; then
    check_ref="$base"
  else
    check_ref="${base}:latest"
  fi

  # Get upstream digest
  upstream_digest="$(docker manifest inspect "$check_ref" 2>/dev/null \
    | python3 -c "
import json, sys, hashlib
try:
    m = json.load(sys.stdin)
    # Multi-arch: look for arm64 manifest
    if 'manifests' in m:
        for entry in m['manifests']:
            p = entry.get('platform', {})
            if p.get('architecture') == 'arm64' and p.get('os') == 'linux':
                print(entry['digest'])
                sys.exit(0)
        # Fallback: first manifest
        print(m['manifests'][0]['digest'])
    else:
        # Single manifest — hash the raw canonical form
        print('sha256:' + hashlib.sha256(json.dumps(m, sort_keys=True).encode()).hexdigest())
except Exception:
    pass
" 2>/dev/null)" || true

  if [[ -z "$upstream_digest" ]]; then
    warn "${base}: failed to inspect upstream — skipping"
    ERRORS=$((ERRORS + 1))
    continue
  fi

  CHECKED=$((CHECKED + 1))

  if [[ "$upstream_digest" != "$pinned" ]]; then
    info "${base}: UPDATE AVAILABLE"
    info "  pinned:   ${short_digest}"
    info "  upstream: ${upstream_digest:7:12}"
    UPDATES_AVAILABLE+=("${base}|${pinned}|${upstream_digest}")
  else
    ok "${base}: up to date (${short_digest})"
  fi
done

# ── Write results ───────────────────────────────────────────────────────
RESULTS_DIR="${HOME}/.yabby/tool-results/image-updates"
mkdir -p "$RESULTS_DIR"
RESULTS_DATE="$(date '+%Y-%m-%d')"

updates_json="[]"
if [[ ${#UPDATES_AVAILABLE[@]} -gt 0 ]]; then
  updates_json="["
  first=true
  for entry in "${UPDATES_AVAILABLE[@]}"; do
    IFS='|' read -r img pinned upstream <<<"$entry"
    $first || updates_json+=","
    updates_json+="$(printf '{"image":"%s","pinned":"%s","upstream":"%s"}' "$img" "$pinned" "$upstream")"
    first=false
  done
  updates_json+="]"
fi

cat > "${RESULTS_DIR}/${RESULTS_DATE}.json" <<RESULTS_EOF
{
  "date": "${RESULTS_DATE}",
  "host": "$(hostname -s)",
  "images_checked": ${CHECKED},
  "images_with_updates": ${#UPDATES_AVAILABLE[@]},
  "errors": ${ERRORS},
  "updates": ${updates_json}
}
RESULTS_EOF

info "results written to ${RESULTS_DIR}/${RESULTS_DATE}.json"

# ── Summary + Telegram ──────────────────────────────────────────────────
if [[ ${#UPDATES_AVAILABLE[@]} -eq 0 ]]; then
  ok "all ${CHECKED} pinned images are up to date"
  exit 0
fi

warn "${#UPDATES_AVAILABLE[@]} image(s) have upstream updates available"

if (( DRY_RUN )); then
  info "dry run — skipping Telegram"
  exit 0
fi

# Telegram alert
if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && -n "${TELEGRAM_USER_ID:-}" ]]; then
  msg="yabby: ${#UPDATES_AVAILABLE[@]} container image update(s) available

Checked ${CHECKED} pinned images. Updates:
"
  for entry in "${UPDATES_AVAILABLE[@]}"; do
    IFS='|' read -r img pinned upstream <<<"$entry"
    msg+="- ${img} (${pinned:7:12} -> ${upstream:7:12})
"
  done
  msg+="
Run scripts/update.sh to review and apply."

  if curl -sf -m 15 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
       -d "chat_id=${TELEGRAM_USER_ID}" \
       --data-urlencode "text=${msg}" \
       >/dev/null; then
    ok "telegram alert delivered"
  else
    warn "telegram delivery failed (non-fatal)"
  fi
fi

exit 0
