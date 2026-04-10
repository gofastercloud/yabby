#!/usr/bin/env bash
# docs/prompt-cache/verify-prompt-cache.sh
#
# ┌───────────────────────────────────────────────────────────────────────┐
# │  DRAFT — NOT VERIFIED. Exercises prompt_cache_key end-to-end through  │
# │  mlx-vlm directly (bypasses the gateway). Gateway-side verification   │
# │  is a follow-up once the bundle patch is applied.                     │
# └───────────────────────────────────────────────────────────────────────┘
#
# Sends two identical /v1/responses requests with the same prompt_cache_key
# and asserts the second request's prefill time is at least 5x faster.
#
# This hits the mlx-vlm server directly on :11435 — it does NOT test the
# gateway's forwarding of the key. That's a separate verification step
# once docker-compose.override.yml is in place.

set -euo pipefail

MLX_URL="${MLX_URL:-http://127.0.0.1:11435/v1/responses}"
MODEL="${MODEL:-mlx-community/gemma-3-27b-it-4bit}"
CACHE_KEY="verify-prompt-cache-$(date +%s)"

# Build a ~20k-token system prompt so the prefill time is large enough to
# measure cleanly. Repeating a short paragraph is fine for cache-hit purposes.
PARAGRAPH="You are a careful assistant. You answer concisely and cite sources. "
SYSTEM_PROMPT=""
for _ in $(seq 1 400); do SYSTEM_PROMPT+="$PARAGRAPH"; done

jq_payload() {
  jq -n \
    --arg model "$MODEL" \
    --arg sys "$SYSTEM_PROMPT" \
    --arg key "$CACHE_KEY" \
    '{
      model: $model,
      input: [
        {role: "system", content: $sys},
        {role: "user", content: "Reply with the single word: pong"}
      ],
      max_output_tokens: 4,
      prompt_cache_key: $key,
      stream: false
    }'
}

probe() {
  local label="$1"
  local start end elapsed
  start=$(python3 -c 'import time; print(time.time())')
  local resp
  resp=$(curl -sS -X POST "$MLX_URL" \
    -H 'Content-Type: application/json' \
    -d "$(jq_payload)")
  end=$(python3 -c 'import time; print(time.time())')
  elapsed=$(python3 -c "print(f'{$end - $start:.2f}')")
  local cached
  cached=$(echo "$resp" | jq -r '.usage.input_tokens_details.cached_tokens // 0' 2>/dev/null || echo 0)
  echo "[${label}] elapsed=${elapsed}s cached_tokens=${cached}"
  echo "$elapsed $cached"
}

echo "[INFO] cache_key=$CACHE_KEY"
echo "[INFO] system prompt: ~$(echo -n "$SYSTEM_PROMPT" | wc -c) chars"

COLD_RESULT=$(probe "COLD")
COLD_ELAPSED=$(echo "$COLD_RESULT" | tail -1 | awk '{print $1}')

# Tiny delay to avoid any server-side debouncing
sleep 1

WARM_RESULT=$(probe "WARM")
WARM_ELAPSED=$(echo "$WARM_RESULT" | tail -1 | awk '{print $1}')
WARM_CACHED=$(echo "$WARM_RESULT" | tail -1 | awk '{print $2}')

echo
echo "[RESULT] cold=${COLD_ELAPSED}s warm=${WARM_ELAPSED}s warm_cached_tokens=${WARM_CACHED}"

python3 - "$COLD_ELAPSED" "$WARM_ELAPSED" "$WARM_CACHED" <<'PY'
import sys
cold, warm, cached = float(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3])
if cold <= 0:
    print("FAIL: cold elapsed was 0")
    sys.exit(1)
ratio = cold / warm if warm > 0 else float("inf")
print(f"[RATIO] cold/warm = {ratio:.2f}x")
if ratio < 5.0:
    print(f"FAIL: expected >=5x speedup, got {ratio:.2f}x")
    sys.exit(1)
if cached <= 0:
    print("WARN: warm response did not report cached_tokens > 0 — ratio is suspicious, cache may not be routing")
    sys.exit(1)
print("OK: prompt_cache_key is working")
PY
