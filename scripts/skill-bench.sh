#!/usr/bin/env bash
# scripts/skill-bench.sh — Benchmark the agent skills against a given model
# (and optional context size). Backend-agnostic: talks to the openclaw
# gateway via agent-exec.sh, so it works whether the LLM behind the
# gateway is Ollama, mlx-lm.server, LM Studio's CLI, or anything else
# OpenAI-compatible. The model swap is done by patching the deployed
# ~/.opendeclawed/openclaw.json (snapshotting + restoring on exit) and
# bouncing the gateway container.
#
# Usage:
#   scripts/skill-bench.sh --model <tag> [--num-ctx N] [--label NAME]
#                          [--tasks FILE] [--out FILE] [--keep]
#
# Flags:
#   --model TAG     Model identifier as the openclaw provider expects it
#                   (e.g. "ollama/gemma4:26b", "ollama/gemma4:e2b",
#                   "openai-compat/mlx-community/Llama-3.3-70B-Instruct-4bit").
#                   The TAG goes verbatim into agents.defaults.model.
#                   Required.
#   --num-ctx N     Override the model_options.num_ctx (Ollama) /
#                   max_kv_size (mlx-lm) when the provider supports it.
#                   Optional.
#   --label NAME    Short label used in the results filename. Defaults to
#                   the model tag with slashes/colons replaced by dashes.
#   --tasks FILE    Task definition JSON. Defaults to
#                   tests/skill-bench-tasks.json.
#   --out FILE      Output JSON path. Defaults to
#                   tests/skill-bench/results-<label>-<timestamp>.json.
#   --keep          Don't restore the original openclaw.json on exit.
#                   Useful if you want to keep the bench-tested model in
#                   place after a successful run.
#
# Exit 0 if every task passed; non-zero with a summary on any failure.
# A JSON file with per-task latency, token usage, raw replies, and a
# pass/fail verdict is always written, even on failure.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[PASS]${RESET}  %s\n" "$*"; }
skip() { printf "${YELLOW}[SKIP]${RESET}  %s\n" "$*"; }
fail() { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; }
die()  { printf "${RED}[ABORT]${RESET} %s\n" "$*" >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_DIR="${HOME}/.opendeclawed"
LIVE_OPENCLAW_JSON="${CONFIG_DIR}/openclaw.json"
GATEWAY_CONTAINER="${OPENCLAW_CONTAINER:-opendeclawed-openclaw-gateway-1}"

MODEL=""
NUM_CTX=""
LABEL=""
TASKS_FILE="${OPENDECLAWED_DIR}/tests/skill-bench-tasks.json"
OUT_FILE=""
KEEP=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)   MODEL="$2"; shift 2 ;;
    --num-ctx) NUM_CTX="$2"; shift 2 ;;
    --label)   LABEL="$2"; shift 2 ;;
    --tasks)   TASKS_FILE="$2"; shift 2 ;;
    --out)     OUT_FILE="$2"; shift 2 ;;
    --keep)    KEEP=true; shift ;;
    -h|--help) sed -n '3,40p' "$0"; exit 0 ;;
    *) die "Unknown arg: $1" ;;
  esac
done

[[ -n "$MODEL" ]]      || die "--model is required"
[[ -f "$TASKS_FILE" ]] || die "tasks file not found: $TASKS_FILE"
[[ -f "$LIVE_OPENCLAW_JSON" ]] \
  || die "deployed openclaw.json not found at $LIVE_OPENCLAW_JSON — wizard step 10 hasn't run"

# Default label = model tag, sanitised for filenames
if [[ -z "$LABEL" ]]; then
  LABEL="$(printf '%s' "$MODEL" | tr '/:.' '---')"
fi
TS="$(date +%Y%m%d-%H%M%S)"
RESULTS_DIR="${OPENDECLAWED_DIR}/tests/skill-bench"
mkdir -p "$RESULTS_DIR"
[[ -n "$OUT_FILE" ]] || OUT_FILE="${RESULTS_DIR}/results-${LABEL}-${TS}.json"

# ── Snapshot + restore openclaw.json ─────────────────────────────────────────
SNAPSHOT="$(mktemp "${TMPDIR:-/tmp}/openclaw.snapshot.XXXXXX.json")"
cp "$LIVE_OPENCLAW_JSON" "$SNAPSHOT"
RESTORED=false

restore_openclaw() {
  if [[ "$RESTORED" == "true" ]]; then return 0; fi
  if [[ "$KEEP" == "true" ]]; then
    info "--keep set; leaving the bench model in place."
    rm -f "$SNAPSHOT"
    RESTORED=true
    return 0
  fi
  info "Restoring original openclaw.json..."
  cp "$SNAPSHOT" "$LIVE_OPENCLAW_JSON"
  rm -f "$SNAPSHOT"
  bounce_gateway || warn "gateway restart after restore failed — check 'docker compose ps'"
  RESTORED=true
}
trap restore_openclaw EXIT INT TERM

# ── Helper: bounce the gateway container ────────────────────────────────────
bounce_gateway() {
  info "Restarting gateway container..."
  ( cd "$OPENDECLAWED_DIR" \
    && docker compose -f docker-compose.yml up -d --force-recreate openclaw-gateway >/dev/null 2>&1 )
  # Wait for /healthz to come back
  for i in $(seq 1 60); do
    if curl -sf http://127.0.0.1:18789/healthz >/dev/null 2>&1; then
      ok "gateway healthy"
      return 0
    fi
    sleep 1
  done
  return 1
}

# ── Patch the model field (and num_ctx if provided) ─────────────────────────
info "Patching deployed openclaw.json: model='${MODEL}'${NUM_CTX:+ num_ctx=${NUM_CTX}}"
MODEL="$MODEL" NUM_CTX="$NUM_CTX" SRC="$LIVE_OPENCLAW_JSON" uv run python <<'PYEOF'
import json, os, re, sys
src = os.environ["SRC"]
model = os.environ["MODEL"]
num_ctx = os.environ.get("NUM_CTX") or ""

raw = open(src).read()
# Strip JSONC // comments before parsing — we'll write back a clean JSON.
# (openclaw accepts both; we just lose comments on the patched file. The
# snapshot preserves them for the restore.)
no_comments = re.sub(r"^\s*//.*$", "", raw, flags=re.MULTILINE)
data = json.loads(no_comments)

defaults = data.setdefault("agents", {}).setdefault("defaults", {})
defaults["model"] = model
for entry in data.get("agents", {}).get("list", []):
    if "model" in entry:
        entry["model"] = model

if num_ctx:
    opts = defaults.setdefault("model_options", {})
    opts["num_ctx"] = int(num_ctx)
    opts["max_kv_size"] = int(num_ctx)  # mlx-lm naming

with open(src, "w") as f:
    json.dump(data, f, indent=2)
print(f"patched: model={model} num_ctx={num_ctx or '(unchanged)'}")
PYEOF

bounce_gateway || die "gateway failed to come back healthy after model swap"

# ── Run tasks ────────────────────────────────────────────────────────────────
TASKS_JSON="$(cat "$TASKS_FILE")"
NUM_TASKS="$(printf '%s' "$TASKS_JSON" | uv run python -c 'import json,sys; print(len(json.load(sys.stdin)["tasks"]))')"
info "Running ${NUM_TASKS} task(s) against ${MODEL}..."

PASSED=0
FAILED=0
declare -a RESULT_LINES=()

run_task() {
  local idx="$1"
  local task_json
  task_json="$(printf '%s' "$TASKS_JSON" \
    | uv run python -c "import json,sys; print(json.dumps(json.load(sys.stdin)['tasks'][$idx]))")"

  local id skill prompt grade timeout expected
  id="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
  skill="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["skill"])')"
  prompt="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["prompt"])')"
  grade="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["grade"])')"
  timeout="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin).get("timeout",240))')"

  printf "\n${BOLD}── %s (%s) ──${RESET}\n" "$id" "$skill"

  local started_ns ended_ns elapsed_ms reply_file
  reply_file="$(mktemp "${TMPDIR:-/tmp}/skill-bench.${id}.XXXXXX.json")"
  started_ns="$(date +%s%N)"
  set +e
  docker exec "$GATEWAY_CONTAINER" node dist/index.js agent \
      --agent assistant -m "$prompt" --timeout "$timeout" --json \
      > "$reply_file" 2>/dev/null
  local rc=$?
  set -e
  ended_ns="$(date +%s%N)"
  elapsed_ms=$(( (ended_ns - started_ns) / 1000000 ))

  # Parse the agent response — text reply lives at result.payloads[0].text
  local reply_text status duration_ms total_tokens
  reply_text="$(uv run python -c "
import json, sys
try:
    d = json.load(open('$reply_file'))
except Exception as e:
    print(f'__PARSE_ERROR__: {e}')
    sys.exit(0)
res = d.get('result', {}) or {}
payloads = res.get('payloads', []) or []
text = payloads[0].get('text', '') if payloads else ''
print(text or '')
")"
  status="$(uv run python -c "
import json
try:
    d = json.load(open('$reply_file'))
except Exception:
    print('parse-error'); raise SystemExit
print(d.get('status', 'unknown'))
")"
  duration_ms="$(uv run python -c "
import json
try:
    d = json.load(open('$reply_file'))
except Exception:
    print(''); raise SystemExit
print(d.get('result', {}).get('meta', {}).get('durationMs', '') or '')
")"
  total_tokens="$(uv run python -c "
import json
try:
    d = json.load(open('$reply_file'))
except Exception:
    print(''); raise SystemExit
u = d.get('result', {}).get('meta', {}).get('agentMeta', {}).get('usage', {}) or {}
print(u.get('total', '') or '')
")"

  # Grade
  local verdict="fail" reason=""
  if [[ "$rc" -ne 0 ]]; then
    reason="docker-exec rc=$rc"
  elif [[ "$status" != "ok" ]]; then
    reason="agent status=$status"
  else
    case "$grade" in
      exit-code)
        verdict="pass"
        ;;
      contains)
        local needles
        needles="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print("\n".join(json.load(sys.stdin)["expect"]["contains"]))')"
        verdict="pass"
        while IFS= read -r needle; do
          [[ -z "$needle" ]] && continue
          if ! printf '%s' "$reply_text" | grep -qiF -- "$needle"; then
            verdict="fail"
            reason="missing needle: $needle"
            break
          fi
        done <<<"$needles"
        ;;
      regex)
        local pattern
        pattern="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["expect"]["regex"])')"
        if printf '%s' "$reply_text" | uv run python -c "
import re, sys
pat = re.compile(r'''$pattern''')
sys.exit(0 if pat.search(sys.stdin.read()) else 1)
"; then
          verdict="pass"
        else
          reason="regex did not match"
        fi
        ;;
      side-effect)
        local cmd
        cmd="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["expect"]["command"])')"
        if bash -c "$cmd" >/dev/null 2>&1; then
          verdict="pass"
        else
          reason="side-effect command failed"
        fi
        ;;
      *)
        reason="unknown grade: $grade"
        ;;
    esac
  fi

  if [[ "$verdict" == "pass" ]]; then
    PASSED=$((PASSED+1))
    ok "${id} — ${elapsed_ms}ms (tokens=${total_tokens:-?})"
  else
    FAILED=$((FAILED+1))
    fail "${id} — ${reason} — reply: $(printf '%s' "$reply_text" | head -c 200)"
  fi

  # Append to results
  RESULT_LINES+=("$(REPLY_FILE="$reply_file" REPLY_TEXT="$reply_text" \
       ID="$id" SKILL="$skill" VERDICT="$verdict" REASON="$reason" \
       ELAPSED_MS="$elapsed_ms" DURATION_MS="$duration_ms" \
       TOTAL_TOKENS="$total_tokens" STATUS="$status" \
       uv run python -c '
import json, os
print(json.dumps({
  "id":         os.environ["ID"],
  "skill":      os.environ["SKILL"],
  "verdict":    os.environ["VERDICT"],
  "reason":     os.environ["REASON"],
  "elapsed_ms": int(os.environ["ELAPSED_MS"]),
  "duration_ms": (int(os.environ["DURATION_MS"]) if os.environ["DURATION_MS"] else None),
  "total_tokens": (int(os.environ["TOTAL_TOKENS"]) if os.environ["TOTAL_TOKENS"] else None),
  "status":     os.environ["STATUS"],
  "reply":      os.environ["REPLY_TEXT"],
}))
')")

  rm -f "$reply_file"
}

for i in $(seq 0 $((NUM_TASKS - 1))); do
  run_task "$i"
done

# ── Write results JSON ───────────────────────────────────────────────────────
{
  printf '{\n'
  printf '  "label": %s,\n' "$(printf '%s' "$LABEL" | uv run python -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  printf '  "model": %s,\n' "$(printf '%s' "$MODEL" | uv run python -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  if [[ -n "$NUM_CTX" ]]; then
    printf '  "num_ctx": %s,\n' "$NUM_CTX"
  fi
  printf '  "started_at": "%s",\n' "$TS"
  printf '  "passed": %d,\n' "$PASSED"
  printf '  "failed": %d,\n' "$FAILED"
  printf '  "tasks": [\n'
  for i in "${!RESULT_LINES[@]}"; do
    if [[ "$i" -eq $(( ${#RESULT_LINES[@]} - 1 )) ]]; then
      printf '    %s\n' "${RESULT_LINES[$i]}"
    else
      printf '    %s,\n' "${RESULT_LINES[$i]}"
    fi
  done
  printf '  ]\n'
  printf '}\n'
} > "$OUT_FILE"

printf "\n${BOLD}── summary ──${RESET}\n"
printf "  model:   %s\n" "$MODEL"
[[ -n "$NUM_CTX" ]] && printf "  num_ctx: %s\n" "$NUM_CTX"
printf "  passed:  %d\n" "$PASSED"
printf "  failed:  %d\n" "$FAILED"
printf "  results: %s\n" "$OUT_FILE"

if [[ "$FAILED" -gt 0 ]]; then
  printf "\n${RED}${BOLD}Bench had failures.${RESET}\n"
  exit 1
fi
printf "\n${GREEN}${BOLD}Bench passed.${RESET}\n"
exit 0
