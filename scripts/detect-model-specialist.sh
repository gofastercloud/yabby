#!/usr/bin/env bash
# scripts/detect-model-specialist.sh — Select the right Ollama model for this specialist.
#
# Reads /proc/meminfo and prints a model tag appropriate for this ARM device.
# Used by wizard.py --specialist (step_specialist_deploy) and update-specialist.sh.
#
# Model tiers (ARM CPU inference — no GPU on RPi):
#   >= 7 GB  -> gemma4:e2b   (5.1B multimodal MoE, 7.2 GB on disk, ~3.5-4 GB RAM,
#                              ~6-13 tok/s on Pi5 CPU — confirmed on M4 Pro at 66 tok/s,
#                              ~10x slower on Pi5 Cortex-A76)
#   >= 3.5 GB -> llama3.2:1b (~1.2 GB, ~15-25 tok/s on Pi5)
#   < 3.5 GB  -> tinyllama   (~640 MB, fast but limited capability)
#
# gemma4:e2b requires Pi5 8GB minimum (4GB leaves no room for OS + ollama overhead).
# Reference: https://dev.to/alanwest/gemma-4-runs-on-a-raspberry-pi-i-tested-it-56c5
set -euo pipefail

RAM_KB=0
if [[ -f /proc/meminfo ]]; then
  RAM_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
fi
RAM_MB=$(( RAM_KB / 1024 ))

if   [[ $RAM_MB -ge 7000 ]]; then
  echo "gemma4:e2b"
elif [[ $RAM_MB -ge 3500 ]]; then
  echo "llama3.2:1b"
else
  echo "tinyllama"
fi
