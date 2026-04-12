#!/usr/bin/env bash
# scripts/scan-images.sh — Daily vulnerability scan of the SHA256-pinned
# Docker images referenced from docker-compose.yml and docker-compose.blog.yml.
#
# Supply-chain notes (read before editing):
#   - grype is installed via Homebrew (`brew "grype"` in Brewfile). The
#     Homebrew formula pins the source tarball by SHA256, so we trust
#     `brew install grype` as the ONLY install path. This script MUST NOT
#     bootstrap grype via `curl | sh`, download a release binary directly,
#     or auto-update grype. A newer version = a new Brewfile bump in a
#     reviewed PR.
#   - The vuln DB is fetched from Anchore's official listing (grype's
#     built-in default: https://grype.anchore.io/databases/...). We do
#     NOT override `GRYPE_DB_UPDATE_URL` or point at a third-party mirror.
#   - This script is read-only: it scans digests, it does NOT pull newer
#     tags, rewrite compose files, or touch the live stack. If findings
#     land, they are surfaced via Telegram + log — operator decides.
#
# Safety notes (read before editing):
#   - NEVER run this script under `bash -x` or `set -x`. It sources
#     ~/.yabby/secrets.env to pick up TELEGRAM_BOT_TOKEN — tracing
#     would dump that credential into the transcript/log. The standard
#     `set -a; source; set +a` pattern is used below, and that's the only
#     pattern that should ever touch secrets.env in this codebase.
#   - If grype is not installed, the script logs "grype not found, skipping"
#     and exits 0. The scheduled job is advisory and must degrade gracefully.
#
# Schedule: daily 03:30 local time via launchd (com.yabby.scan-images),
# sandwiched between backup :00 and the mlx-vlm kickstart at 04:00.
#
# Delta-mode (added task #32, v0.5.0):
#   By default the scanner compares the CURRENT scan to a baseline file
#   (~/.yabby/state/scan-images-baseline.json) and only raises a
#   Telegram alert when there are NEW critical CVEs — or when previously
#   seen criticals have been RESOLVED. The full scan is still written to
#   the log every run. Deduplication key is (image, cve), so one CVE
#   affecting ten packages in a single image counts as ONE vulnerability.
#
#   The baseline is auto-reset when the set of pinned image refs changes
#   (i.e. after a digest bump): rather than surface the entire new image's
#   pre-existing CVEs as "new", the scanner treats the new scan as the
#   baseline and waits for the next run to compute a delta. Operators can
#   also force-reset explicitly with --reset-baseline.
#
# Flags:
#   --force-alert     Bypass delta comparison; always alert if crit > 0.
#                     Use for first-run bootstrap or manual investigations.
#   --reset-baseline  Delete the baseline state file and exit 0 without
#                     scanning. Run this once after a digest bump if you
#                     want to skip the auto-reset-on-next-run path.
#
# Exit codes:
#   0 — no critical findings, no NEW criticals vs baseline, or grype unavailable
#   1 — NEW critical finding(s) vs baseline (or --force-alert and crit>0)
#   2 — scanner itself failed (grype db update broken, yq missing, etc.)
set -euo pipefail

FORCE_ALERT=0
RESET_BASELINE_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --force-alert)    FORCE_ALERT=1 ;;
    --reset-baseline) RESET_BASELINE_ONLY=1 ;;
    -h|--help)
      sed -n '1,40p' "$0"; exit 0 ;;
    *)
      printf 'unknown flag: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 2; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

# ── Logging ──────────────────────────────────────────────────────────────
# Detect container vs host: macOS has ~/Library/Logs, Linux containers don't.
if [[ -d "${HOME}/Library" ]]; then
  LOG_DIR="${HOME}/Library/Logs/yabby"
else
  LOG_DIR="/tmp/yabby-logs"
fi
LOG_FILE="${LOG_DIR}/scan-images.log"
mkdir -p "$LOG_DIR"
# Rotate >5 MB, matching the rss-summarize / check-advisories convention.
LOG_SIZE="$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)"
if [[ -f "$LOG_FILE" ]] && [[ "$LOG_SIZE" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== scan-images — $(date '+%Y-%m-%d %H:%M:%S %Z') ===${RESET}\n"

# ── Delta-mode state ─────────────────────────────────────────────────────
# Persistent baseline: the previous run's findings, JSON-shaped to match
# scripts/scan_images_helpers.py::parse_scan. Stored under
# ~/.yabby/state/ so it survives launchd restarts but can be
# trivially nuked via --reset-baseline (or manually by the operator).
STATE_DIR="${YABBY_STATE_DIR:-${HOME}/.yabby/state}"
BASELINE_FILE="${STATE_DIR}/scan-images-baseline.json"
mkdir -p "$STATE_DIR"

if (( RESET_BASELINE_ONLY )); then
  if [[ -f "$BASELINE_FILE" ]]; then
    rm -f "$BASELINE_FILE"
    ok "baseline removed: ${BASELINE_FILE}"
  else
    info "no baseline to remove at ${BASELINE_FILE}"
  fi
  exit 0
fi

# ── Graceful degradation: grype is not a hard dep of the main stack ──────
if ! command -v grype >/dev/null 2>&1; then
  warn "grype not found on PATH — skipping vulnerability scan"
  warn "install via 'brew bundle --file=${YABBY_DIR}/Brewfile' (DO NOT curl|sh)"
  # Write a "skipped" result so the agent knows the scan didn't run
  _TR="${YABBY_STATE_DIR:-${HOME}/.yabby}/tool-results/grype"
  mkdir -p "$_TR"
  printf '{"date":"%s","status":"skipped","reason":"grype not installed"}\n' "$(date '+%Y-%m-%d')" > "$_TR/$(date '+%Y-%m-%d').json"
  exit 0
fi

command -v yq   >/dev/null 2>&1 || die "yq is required (brew install yq)"
command -v jq   >/dev/null 2>&1 || die "jq is required (brew install jq)"
command -v curl >/dev/null 2>&1 || die "curl is required"

GRYPE_VERSION="$(grype version 2>/dev/null | awk '/^Version:/ {print $2}')"
info "grype version: ${GRYPE_VERSION:-unknown}"

# ── Secrets (Telegram) ───────────────────────────────────────────────────
# NEVER trace this block. See supply-chain/safety notes at the top.
SECRETS_FILE="${YABBY_SECRETS_FILE:-${HOME}/.yabby/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$SECRETS_FILE"
  set +a
fi
: "${TELEGRAM_BOT_TOKEN:=}"
: "${TELEGRAM_USER_ID:=}"

# ── Collect pinned images ────────────────────────────────────────────────
COMPOSE_FILES=(
  "${YABBY_DIR}/docker-compose.yml"
  "${YABBY_DIR}/docker-compose.blog.yml"
)

declare -a IMAGES=()
for cf in "${COMPOSE_FILES[@]}"; do
  if [[ ! -f "$cf" ]]; then
    warn "compose file not found: ${cf} — skipping"
    continue
  fi
  # `yq '.services[].image'` yields one image ref per line; strip nulls/blanks.
  while IFS= read -r ref; do
    [[ -z "$ref" || "$ref" == "null" || "$ref" == "---" ]] && continue
    # Skip locally-built yabby/* images: they're source-controlled
    # in this repo and reviewed per-commit, so the grype scan shape
    # (which targets published registry digests) doesn't apply. Vuln
    # scanning of OUR own Python code happens via the 14-day age-gated
    # dependency pins in pyproject.toml + trufflehog + CI, not via
    # grype. Added in v0.6.0 alongside the prompt-shield image.
    case "$ref" in
      yabby/*) continue ;;
    esac
    IMAGES+=("$ref")
  done < <(yq '.services[].image' "$cf" 2>/dev/null || true)
done

if (( ${#IMAGES[@]} == 0 )); then
  warn "no images extracted from compose files — nothing to scan"
  exit 0
fi

info "collected ${#IMAGES[@]} image reference(s):"
for ref in "${IMAGES[@]}"; do
  printf "   - %s\n" "$ref"
done

# ── Update grype's vuln DB (Anchore official; no third-party mirror) ─────
info "updating grype vuln DB (anchore official source)"
if ! grype db update; then
  die "grype db update failed — refusing to scan against a stale DB"
fi

# ── Scan loop ────────────────────────────────────────────────────────────
TMP_DIR="$(mktemp -d -t scan-images.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

declare -a CRITICAL_LINES=()     # "image|CVE|package|description"
declare -a SUMMARY_LINES=()
TOTAL_CRIT=0
TOTAL_HIGH=0
TOTAL_MED=0
TOTAL_LOW=0

# Accumulate per-image findings for delta-mode. We write a single JSON
# blob (shape: {schema, generated_at, images, findings}) at the end of
# the scan loop and hand it to scripts/scan_images_helpers.py.
CURRENT_SCAN="${TMP_DIR}/current-scan.json"
FINDINGS_JSONL="${TMP_DIR}/findings.jsonl"
: > "$FINDINGS_JSONL"

for ref in "${IMAGES[@]}"; do
  safe="$(printf '%s' "$ref" | tr '/:@' '___')"
  out="${TMP_DIR}/${safe}.json"
  info "scanning: ${ref}"

  # We do NOT use --fail-on here: we want the full JSON for aggregation,
  # and we compute the overall exit code ourselves at the end.
  #
  # We also do NOT pass --quiet. grype's --quiet flag suppresses progress
  # output AND error output, so on a failed scan the .err file ends up
  # empty and the operator gets a useless "scan failed" with no
  # diagnostics. Verified during the v0.7.2 dress rehearsal: stdout is
  # already redirected to $out (the JSON output file), so grype's
  # progress bars don't render anyway (they're TTY-aware). We just need
  # stderr captured to surface real errors when something goes wrong.
  if ! grype "$ref" -o json > "$out" 2> "${out}.err"; then
    warn "grype failed on ${ref}:"
    if [[ -s "${out}.err" ]]; then
      sed 's/^/    /' "${out}.err" | tail -20
    else
      printf "    (grype produced no error output — re-run 'grype %s' manually)\n" "$ref"
    fi
    SUMMARY_LINES+=("${ref}  [scan failed]")
    continue
  fi

  # Count severities from this image's report.
  counts_raw="$(jq -r '
    [.matches[]?.vulnerability.severity // "Unknown"]
    | group_by(.) | map({key: .[0], value: length}) | from_entries
  ' "$out" 2>/dev/null || echo '{}')"

  c_crit=$(jq -r '.Critical // 0' <<<"$counts_raw")
  c_high=$(jq -r '.High // 0'     <<<"$counts_raw")
  c_med=$(jq  -r '.Medium // 0'   <<<"$counts_raw")
  c_low=$(jq  -r '.Low // 0'      <<<"$counts_raw")

  TOTAL_CRIT=$(( TOTAL_CRIT + c_crit ))
  TOTAL_HIGH=$(( TOTAL_HIGH + c_high ))
  TOTAL_MED=$(( TOTAL_MED  + c_med  ))
  TOTAL_LOW=$(( TOTAL_LOW  + c_low  ))

  SUMMARY_LINES+=("$(printf '%s  crit=%s high=%s med=%s low=%s' \
    "$ref" "$c_crit" "$c_high" "$c_med" "$c_low")")

  if (( c_crit > 0 )); then
    # Pull the first few critical findings for the alert body.
    while IFS= read -r line; do
      CRITICAL_LINES+=("${ref}|${line}")
    done < <(jq -r '
      .matches[]?
      | select(.vulnerability.severity == "Critical")
      | "\(.vulnerability.id)|\(.artifact.name // "?")|\(.vulnerability.description // "" | gsub("[\r\n]+"; " ") | .[0:160])"
    ' "$out")
  fi

  # Append ALL findings (any severity) as JSONL for the delta helper.
  # Delta-mode filters to Critical itself, but persisting everything
  # keeps the baseline useful if we ever widen the delta scope.
  jq -c --arg image "$ref" '
    .matches[]?
    | {
        image: $image,
        cve: (.vulnerability.id // "UNKNOWN"),
        package: (.artifact.name // ""),
        version: (.artifact.version // ""),
        severity: (.vulnerability.severity // "Unknown")
      }
  ' "$out" >> "$FINDINGS_JSONL" || true
done

# ── Build the current-scan JSON blob for delta comparison ───────────────
{
  printf '{"schema":1,"generated_at":"%s","images":[' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  first=1
  for ref in "${IMAGES[@]}"; do
    if (( first )); then first=0; else printf ','; fi
    printf '%s' "$(jq -Rn --arg s "$ref" '$s')"
  done
  printf '],"findings":['
  # jq -s turns the JSONL stream into a JSON array literal.
  if [[ -s "$FINDINGS_JSONL" ]]; then
    jq -cs '.' "$FINDINGS_JSONL" | sed -e 's/^\[//' -e 's/\]$//'
  fi
  printf ']}\n'
} > "$CURRENT_SCAN"

# ── Emit the summary table to the log ────────────────────────────────────
printf "\n${BOLD}=== Scan summary ===${RESET}\n"
for line in "${SUMMARY_LINES[@]}"; do
  printf '  %s\n' "$line"
done
printf "${BOLD}Totals:${RESET} critical=%d high=%d medium=%d low=%d\n" \
  "$TOTAL_CRIT" "$TOTAL_HIGH" "$TOTAL_MED" "$TOTAL_LOW"

# ── Delta-mode: compare current scan to persistent baseline ─────────────
# The helper module handles missing/malformed baselines gracefully —
# it returns an empty scan, so a first run looks like "everything is new".
# After delta computation we ALWAYS rewrite the baseline so the next run
# compares to today's pinned-digest set.
DELTA_JSON=""
if command -v python3 >/dev/null 2>&1; then
  if DELTA_JSON=$(
    PYTHONPATH="${SCRIPT_DIR}" python3 -m scan_images_helpers diff \
      "$BASELINE_FILE" "$CURRENT_SCAN" 2>/dev/null
  ); then
    NEW_CRIT=$(jq -r '.new_count' <<<"$DELTA_JSON")
    RESOLVED_CRIT=$(jq -r '.resolved_count' <<<"$DELTA_JSON")
    IMAGES_CHANGED=$(jq -r '.images_changed' <<<"$DELTA_JSON")
    printf "${BOLD}Delta vs baseline:${RESET} new_crit=%s resolved_crit=%s images_changed=%s\n" \
      "$NEW_CRIT" "$RESOLVED_CRIT" "$IMAGES_CHANGED"
    if [[ "$IMAGES_CHANGED" == "true" ]]; then
      info "pinned image refs changed since last baseline — treating this scan as new baseline"
    fi
  else
    warn "delta helper failed — falling back to raw totals"
    NEW_CRIT="$TOTAL_CRIT"
    RESOLVED_CRIT=0
    IMAGES_CHANGED="true"
  fi
else
  warn "python3 not available — skipping delta computation"
  NEW_CRIT="$TOTAL_CRIT"
  RESOLVED_CRIT=0
  IMAGES_CHANGED="true"
fi

# Persist the new baseline for the NEXT run (regardless of alert outcome).
cp "$CURRENT_SCAN" "$BASELINE_FILE"
info "baseline updated: ${BASELINE_FILE}"

# ── Alert gating ─────────────────────────────────────────────────────────
# --force-alert: always alert if crit > 0 (bootstrap / manual).
# otherwise:     alert only on NEW criticals, OR on RESOLVED criticals
#                so the operator sees when upstream has shipped a fix.
#                A baseline reset (image set changed or first run against
#                empty baseline) does NOT alert — the full numbers are in
#                the log and will delta cleanly on the next run.
SHOULD_ALERT=0
ALERT_KIND="delta"
if (( FORCE_ALERT )); then
  if (( TOTAL_CRIT > 0 )); then
    SHOULD_ALERT=1
    ALERT_KIND="force"
  fi
elif [[ "$IMAGES_CHANGED" == "true" ]]; then
  info "baseline reset (image set changed) — suppressing alert this run"
elif (( NEW_CRIT > 0 )) || (( RESOLVED_CRIT > 0 )); then
  SHOULD_ALERT=1
fi

# ── Write structured results for agent consumption ──────────────────────
# Always write results regardless of alert status. The agent reads
# ~/.yabby/tool-results/grype/ (mounted read-only into the gateway
# container) to summarise and alert.
TOOL_RESULTS_DIR="${YABBY_STATE_DIR:-${HOME}/.yabby}/tool-results/grype"
mkdir -p "$TOOL_RESULTS_DIR"
RESULTS_DATE="$(date '+%Y-%m-%d')"
_img_changed="false"; [[ "$IMAGES_CHANGED" == "true" ]] && _img_changed="true"
_alerted="false"; (( SHOULD_ALERT )) && _alerted="true"
cat > "${TOOL_RESULTS_DIR}/${RESULTS_DATE}.json" <<RESULTS_EOF
{
  "date": "${RESULTS_DATE}",
  "host": "$(hostname -s)",
  "status": "completed",
  "total_criticals": ${TOTAL_CRIT},
  "total_high": ${TOTAL_HIGH},
  "total_medium": ${TOTAL_MED},
  "total_low": ${TOTAL_LOW},
  "new_criticals": ${NEW_CRIT},
  "resolved_criticals": ${RESOLVED_CRIT},
  "images_scanned": ${#IMAGES[@]},
  "images_changed": ${_img_changed},
  "alerted": ${_alerted},
  "grype_version": "${GRYPE_VERSION:-unknown}"
}
RESULTS_EOF
info "results written to ${TOOL_RESULTS_DIR}/${RESULTS_DATE}.json"

if (( ! SHOULD_ALERT )); then
  if (( TOTAL_CRIT == 0 )); then
    ok "no critical findings across ${#IMAGES[@]} image(s)"
  else
    ok "${TOTAL_CRIT} critical(s) present but unchanged vs baseline — no alert"
  fi
  exit 0
fi

warn "${TOTAL_CRIT} total crit / new=${NEW_CRIT} resolved=${RESOLVED_CRIT} — alerting (${ALERT_KIND})"

# Build a message capped at ~3500 chars (Telegram ceiling is 4096).
header="yabby: container vuln scan — ${ALERT_KIND} alert
host: $(hostname -s) | $(date '+%Y-%m-%d %H:%M %Z')
totals: crit=${TOTAL_CRIT} high=${TOTAL_HIGH} med=${TOTAL_MED} low=${TOTAL_LOW}
delta:  new_crit=${NEW_CRIT} resolved_crit=${RESOLVED_CRIT}

affected:"

body=""
for line in "${CRITICAL_LINES[@]}"; do
  # line is "image|CVE|package|description"
  IFS='|' read -r img cve pkg desc <<<"$line"
  # Shorten the image ref to registry/repo@sha256:12chars for readability.
  short_img="${img%@sha256:*}"
  digest="${img##*@sha256:}"
  if [[ "$digest" != "$img" ]]; then
    short_img="${short_img}@${digest:0:12}"
  fi
  entry="- ${cve}  ${pkg}  [${short_img}]"
  [[ -n "$desc" ]] && entry+=$'\n'"    ${desc}"
  candidate="${body}${entry}"$'\n'
  # Stop appending once we'd blow past the cap (leave room for header+footer).
  if (( ${#candidate} + ${#header} > 3400 )); then
    body+=$'\n'"… (truncated — see ${LOG_FILE})"
    break
  fi
  body="$candidate"
done

message="${header}
${body}
log: ${LOG_FILE}"

if [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_USER_ID" ]]; then
  if curl -sf -m 15 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
       -d "chat_id=${TELEGRAM_USER_ID}" \
       --data-urlencode "text=${message}" \
       >/dev/null; then
    ok "telegram alert delivered"
  else
    warn "telegram alert delivery failed (non-fatal)"
  fi
else
  warn "telegram credentials missing — skipping alert"
fi

# Exit 1 only when there's actually something new to escalate. A resolved-
# only delta (no new criticals) emits a Telegram "good news" alert but
# exits 0 so launchd's failure logic ignores it.
if (( NEW_CRIT > 0 )) || (( FORCE_ALERT && TOTAL_CRIT > 0 )); then
  exit 1
fi
exit 0
