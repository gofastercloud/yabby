#!/usr/bin/env bash
# scripts/context-bench.sh — Context window stress test for mlx-vlm models.
#
# Tests increasing prompt sizes until Metal OOM or timeout. Reports the
# maximum sustainable context length for each model, along with prefill
# speed, generation speed, and peak memory.
#
# Usage:
#   bash scripts/context-bench.sh                              # test current running model
#   bash scripts/context-bench.sh --model mlx-community/Qwen3.5-35B-A3B-4bit
#   bash scripts/context-bench.sh --all                        # test all candidate models
#
# The harness starts mlx_vlm.server for each model, runs prefill tests
# at 4k, 8k, 16k, 24k, 32k, 48k, 64k tokens, and reports results.
set -euo pipefail

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
RED='\033[0;31m'; BOLD='\033[1m'; RESET='\033[0m'

MLX_HOST="127.0.0.1"
MLX_PORT="${MLX_PORT:-11435}"
MLX_BASE="http://${MLX_HOST}:${MLX_PORT}"
RESULTS_DIR="/tmp/context-bench-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RESULTS_DIR"

# Models to test
CANDIDATES=(
  "mlx-community/gemma-4-26b-a4b-it-4bit"
  "mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit"
  "mlx-community/Qwen3.5-35B-A3B-4bit"
)

# Context sizes to test (in tokens, ascending)
CONTEXT_SIZES=(4096 8192 16384 24576 32768 49152 65536)

# Generate a prompt of approximately N tokens (1 token ≈ 4 chars)
generate_prompt() {
  local target_tokens="$1"
  local chars=$((target_tokens * 4))
  uv run python3 -c "
import sys
n = int(sys.argv[1])
# Use a repeating pattern that tokenises predictably
# 'The quick brown fox jumps over the lazy dog. ' = ~12 tokens
pattern = 'The quick brown fox jumps over the lazy dog. '
text = (pattern * (n // len(pattern) + 1))[:n]
# Wrap in a system message + user message
sys.stdout.write(text)
" "$chars"
}

# Test a single context size. Returns 0 on success, 1 on OOM/timeout.
test_context() {
  local model="$1"
  local tokens="$2"
  local result_file="$3"

  printf "  %6d tokens: " "$tokens"

  # Generate the prompt
  local prompt
  prompt=$(generate_prompt "$tokens")
  local prompt_chars=${#prompt}

  # Build the request JSON
  local payload
  payload=$(uv run python3 -c "
import json, sys
prompt = sys.stdin.read()
d = {
    'model': '$model',
    'messages': [
        {'role': 'system', 'content': 'You are a helpful assistant. Reply very briefly.'},
        {'role': 'user', 'content': prompt + ' Reply with OK.'}
    ],
    'max_tokens': 16,
    'temperature': 0
}
json.dump(d, sys.stdout)
" <<< "$prompt")

  # Time the request (120s timeout for large prefills)
  local start_time
  start_time=$(date +%s%3N 2>/dev/null || python3 -c 'import time;print(int(time.time()*1000))')

  local response
  response=$(curl -sS --max-time 300 "${MLX_BASE}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "$payload" 2>&1) || true

  local end_time
  end_time=$(date +%s%3N 2>/dev/null || python3 -c 'import time;print(int(time.time()*1000))')
  local elapsed_ms=$(( end_time - start_time ))

  # Check if mlx-vlm crashed (OOM)
  if ! curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
    printf "${RED}OOM (server crashed after %d ms)${RESET}\n" "$elapsed_ms"
    echo "${tokens},OOM,${elapsed_ms},,," >> "$result_file"
    return 1
  fi

  # Parse the response
  local content tok_in tok_out gen_tps peak_mem
  eval "$(uv run python3 -c "
import json, sys
try:
    r = json.loads('''$response'''.replace(\"'''\", ''))
except:
    try:
        r = json.loads(sys.stdin.read())
    except:
        print('content=\"parse_error\"')
        sys.exit(0)
u = r.get('usage', {})
c = r.get('choices', [{}])[0].get('message', {}).get('content', '')
print(f'content=\"{c[:30]}\"')
print(f'tok_in={u.get(\"input_tokens\", u.get(\"prompt_tokens\", 0))}')
print(f'tok_out={u.get(\"output_tokens\", u.get(\"completion_tokens\", 0))}')
print(f'gen_tps={u.get(\"generation_tps\", 0):.1f}')
print(f'peak_mem={u.get(\"peak_memory\", 0):.2f}')
" <<< "$response" 2>/dev/null)"

  if [[ "$content" == "parse_error" ]] || [[ -z "$tok_in" ]] || [[ "$tok_in" == "0" ]]; then
    printf "${YELLOW}FAIL (empty response, %d ms)${RESET}\n" "$elapsed_ms"
    echo "${tokens},FAIL,${elapsed_ms},,," >> "$result_file"
    return 1
  fi

  local prefill_tps
  if [[ $elapsed_ms -gt 0 && $tok_in -gt 0 ]]; then
    prefill_tps=$(( tok_in * 1000 / elapsed_ms ))
  else
    prefill_tps=0
  fi

  printf "${GREEN}OK${RESET} — %d ms, %s input tok, %.1f gen tok/s, %.2f GB peak\n" \
    "$elapsed_ms" "$tok_in" "$gen_tps" "$peak_mem"
  echo "${tokens},OK,${elapsed_ms},${tok_in},${gen_tps},${peak_mem}" >> "$result_file"
  return 0
}

# Start mlx_vlm.server for a given model
start_server() {
  local model="$1"
  local extra_args="${2:-}"

  pkill -f mlx_vlm.server 2>/dev/null || true
  sleep 3

  printf "  Starting mlx_vlm.server for %s...\n" "$model"
  nohup mlx_vlm.server \
    --model "$model" \
    --host "$MLX_HOST" \
    --port "$MLX_PORT" \
    --kv-bits 3 \
    --kv-quant-scheme turboquant \
    --prefill-step-size 2048 \
    $extra_args \
    > /tmp/mlx-vlm-bench.log 2>&1 &

  # Wait for startup (model load can take 30-60s for large models)
  local ready=0
  for i in $(seq 1 30); do
    if curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
      ready=1
      break
    fi
    sleep 3
  done

  if [[ $ready -eq 0 ]]; then
    printf "  ${RED}Server failed to start within 90s${RESET}\n"
    return 1
  fi
  printf "  ${GREEN}Server ready${RESET}\n"
  return 0
}

# Bench a single model
bench_model() {
  local model="$1"
  local model_short="${model##*/}"
  local result_file="${RESULTS_DIR}/${model_short}.csv"

  printf "\n${BOLD}${BLUE}=== Benchmarking: %s ===${RESET}\n" "$model"

  # Check if model is downloaded
  if ! uv run python3 -c "
from huggingface_hub import scan_cache_dir
cache = scan_cache_dir()
repos = [r.repo_id for r in cache.repos]
exit(0 if '$model' in repos else 1)
" 2>/dev/null; then
    printf "  ${YELLOW}Model not downloaded — skipping${RESET}\n"
    echo "NOT_DOWNLOADED" > "$result_file"
    return 0
  fi

  # Start server
  if ! start_server "$model"; then
    echo "SERVER_FAIL" > "$result_file"
    return 0
  fi

  # Header
  echo "tokens,status,elapsed_ms,input_tokens,gen_tps,peak_memory_gb" > "$result_file"

  # Test each context size
  local max_ok=0
  for size in "${CONTEXT_SIZES[@]}"; do
    if test_context "$model" "$size" "$result_file"; then
      max_ok=$size
    else
      # Server crashed — restart for next test or stop
      if ! curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
        printf "  ${RED}Server crashed at %d tokens. Restarting...${RESET}\n" "$size"
        if ! start_server "$model"; then
          printf "  ${RED}Cannot restart — stopping bench for this model${RESET}\n"
          break
        fi
      else
        # Server survived but response was empty — try next size anyway
        continue
      fi
    fi
  done

  printf "\n  ${BOLD}Max sustainable context: %d tokens${RESET}\n" "$max_ok"
  echo "MAX_OK,${max_ok}" >> "$result_file"

  # Stop server
  pkill -f mlx_vlm.server 2>/dev/null || true
  sleep 3
}

# ── Main ──────────────────────────────────────────────────────────────────────

MODE="current"
SPECIFIC_MODEL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all) MODE="all"; shift ;;
    --model) SPECIFIC_MODEL="$2"; MODE="specific"; shift 2 ;;
    *) echo "Usage: $0 [--all | --model <hf-repo>]"; exit 1 ;;
  esac
done

printf "${BOLD}${BLUE}╔══════════════════════════════════════════════════╗${RESET}\n"
printf "${BOLD}${BLUE}║  yabby context-bench — MLX model stress test    ║${RESET}\n"
printf "${BOLD}${BLUE}╚══════════════════════════════════════════════════╝${RESET}\n"
printf "  Results: %s\n" "$RESULTS_DIR"
printf "  iogpu.wired_limit_mb: %s\n" "$(sysctl -n iogpu.wired_limit_mb 2>/dev/null || echo 'default')"
printf "  OrbStack memory_mib: %s\n" "$(orb config get memory_mib 2>/dev/null | grep memory_mib | awk '{print $2}' || echo '?')"
printf "  Hardware: %s, %d GB\n" "$(sysctl -n machdep.cpu.brand_string)" "$(($(sysctl -n hw.memsize) / 1073741824))"
echo

case "$MODE" in
  current)
    # Test whatever model is currently running
    CURRENT=$(curl -sf "${MLX_BASE}/v1/models" 2>/dev/null | uv run python3 -c "import json,sys;d=json.load(sys.stdin);print(d['data'][0]['id'])" 2>/dev/null || echo "")
    if [[ -z "$CURRENT" ]]; then
      echo "No model currently running on ${MLX_BASE}. Use --model to specify one."
      exit 1
    fi
    bench_model "$CURRENT"
    ;;
  specific)
    bench_model "$SPECIFIC_MODEL"
    ;;
  all)
    for model in "${CANDIDATES[@]}"; do
      bench_model "$model"
    done
    ;;
esac

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}${BLUE}=== SUMMARY ===${RESET}\n"
printf "%-45s %s\n" "Model" "Max Context"
printf "%s\n" "$(printf '%.0s-' {1..60})"
for f in "${RESULTS_DIR}"/*.csv; do
  model=$(basename "$f" .csv)
  if grep -q "NOT_DOWNLOADED" "$f" 2>/dev/null; then
    printf "%-45s ${YELLOW}not downloaded${RESET}\n" "$model"
  elif grep -q "SERVER_FAIL" "$f" 2>/dev/null; then
    printf "%-45s ${RED}server failed${RESET}\n" "$model"
  else
    max=$(grep "^MAX_OK" "$f" 2>/dev/null | cut -d, -f2)
    printf "%-45s ${GREEN}%s tokens${RESET}\n" "$model" "${max:-?}"
  fi
done
printf "\nFull results: %s\n" "$RESULTS_DIR"
