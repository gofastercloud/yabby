#!/usr/bin/env bash
# scripts/detect-model.sh — Detect the best Ollama model for available RAM.
# Outputs just the model tag to stdout (suitable for command substitution).
# Usage: MODEL=$(scripts/detect-model.sh)
#
# Model tags are native Ollama tags — pulled directly with `ollama pull`.
set -euo pipefail

# Detect total RAM in bytes
TOTAL_BYTES="$(sysctl -n hw.memsize)"
# Convert to GiB (integer, floor)
TOTAL_GIB=$(( TOTAL_BYTES / 1073741824 ))

# Detect chip for context (informational, not currently branching on this)
CHIP="$(sysctl -n machdep.cpu.brand_string 2>/dev/null \
  || system_profiler SPHardwareDataType 2>/dev/null \
     | awk '/Chip:/{print $2, $3, $4}' \
  || echo "unknown")"

# Select model based on GiB tiers
if   [[ $TOTAL_GIB -le 16 ]]; then
  MODEL="gemma4:e4b"          # 4.5B dense, ~3.5 GB VRAM
elif [[ $TOTAL_GIB -le 24 ]]; then
  MODEL="gemma4:26b"          # 25.8B MoE, ~18 GB — default for M4 Pro 24 GB
elif [[ $TOTAL_GIB -le 32 ]]; then
  MODEL="gemma4:31b"          # 30.7B dense, ~20 GB
elif [[ $TOTAL_GIB -le 48 ]]; then
  MODEL="gemma4:31b"          # Run Q8 at this tier
elif [[ $TOTAL_GIB -le 64 ]]; then
  MODEL="qwen3.5:72b"
elif [[ $TOTAL_GIB -le 96 ]]; then
  MODEL="qwen3.5:72b"
elif [[ $TOTAL_GIB -le 128 ]]; then
  MODEL="qwen3.5:122b"
else
  MODEL="qwen3.5:235b"
fi

# ── Safety warning for gemma4:31b ─────────────────────────────────────────────
# OLLAMA_FLASH_ATTENTION=1 is UNSAFE with gemma4:31b — causes hangs.
# See: https://github.com/ollama/ollama/issues/15368
if [[ "$MODEL" == "gemma4:31b" ]]; then
  printf "[WARN] gemma4:31b selected. OLLAMA_FLASH_ATTENTION=1 is UNSAFE with this model\n" >&2
  printf "[WARN] See https://github.com/ollama/ollama/issues/15368 — disable flash attention\n" >&2
  printf "[WARN] Use: OLLAMA_FLASH_ATTENTION=0 in your Ollama environment\n" >&2
fi

# ── Informational stderr output ───────────────────────────────────────────────
printf "[detect-model] RAM: %d GiB  |  Chip: %s  |  Selected: %s\n" \
  "$TOTAL_GIB" "$CHIP" "$MODEL" >&2

# Output just the tag to stdout — clean for $() substitution
printf "%s\n" "$MODEL"
