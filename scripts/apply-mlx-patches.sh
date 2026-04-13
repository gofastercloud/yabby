#!/usr/bin/env bash
# scripts/apply-mlx-patches.sh — Apply local patches to the uv-tool-installed
# mlx-lm package. Exposes KV cache quantization on the server CLI.
#
# History: v0.4.0-v0.7.9 carried 3 patches against mlx-vlm (gemma4 parser,
# streaming tool_calls, prompt cache TurboQuant). All three were dropped in
# v0.8.0 when the stack migrated from mlx_vlm.server to mlx_lm.server.
# The single remaining patch exposes the library's existing KV cache
# quantization (generate_step's kv_bits/kv_group_size/quantized_kv_start)
# as CLI flags on the server binary.
#
# Upstream PR: TODO (clean PR candidate — exposes existing functionality)
#
# This script is called by install.sh after `uv tool install mlx-lm`.
set -euo pipefail

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; RESET='\033[0m'
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

MARKER='LOCAL PATCH (yabby, 2026-04-13): KV quant CLI'

# ── mlx-lm server.py: expose --kv-bits / --kv-group-size / --quantized-kv-start
#
# The library (generate.py::generate_step) already supports kv_bits,
# kv_group_size, and quantized_kv_start. The server just doesn't expose
# them as CLI args or pass them to stream_generate(). This patch adds both.
patch_mlx_lm_server_kv() {
  local target="$1"
  if [[ ! -f "$target" ]]; then
    warn "mlx-lm server.py not found at $target — skipping"
    return 0
  fi
  if grep -qF "$MARKER" "$target"; then
    info "mlx-lm server.py already patched: $target"
    return 0
  fi
  if grep -q "\-\-kv-bits" "$target"; then
    info "mlx-lm server.py already has --kv-bits (different patch or upstream merged)"
    return 0
  fi
  info "patching mlx-lm server.py: $target"
  uv run python - "$target" <<'PY'
import sys

target = sys.argv[1]
with open(target) as f:
    content = f.read()

patched = False

# Patch 1: Add argparse flags before --pipeline
kv_args = '''    # LOCAL PATCH (yabby, 2026-04-13): KV quant CLI
    # Expose the library's existing KV cache quantization on the server CLI.
    # generate_step() already accepts kv_bits/kv_group_size/quantized_kv_start;
    # the server just didn't pass them through. Upstream PR pending.
    parser.add_argument(
        "--kv-bits",
        type=int,
        default=None,
        help="Number of bits for KV cache quantization (e.g. 3, 4, 8). Default: None (fp16).",
    )
    parser.add_argument(
        "--kv-group-size",
        type=int,
        default=64,
        help="Group size for KV cache quantization (default: 64)",
    )
    parser.add_argument(
        "--quantized-kv-start",
        type=int,
        default=0,
        help="Token index to start KV cache quantization (default: 0)",
    )
'''
if '    parser.add_argument(\n        "--pipeline",' in content:
    content = content.replace(
        '    parser.add_argument(\n        "--pipeline",',
        kv_args + '    parser.add_argument(\n        "--pipeline",',
    )
    patched = True
    print("Patched: argparse flags added")
else:
    print("WARN: --pipeline argparse anchor not found", file=sys.stderr)

# Patch 2: Pass kv args to stream_generate
old_generate = "                prefill_step_size=self.cli_args.prefill_step_size,\n            ):"
new_generate = (
    "                prefill_step_size=self.cli_args.prefill_step_size,\n"
    "                kv_bits=self.cli_args.kv_bits,  # LOCAL PATCH (yabby)\n"
    "                kv_group_size=self.cli_args.kv_group_size,\n"
    "                quantized_kv_start=self.cli_args.quantized_kv_start,\n"
    "            ):"
)
if old_generate in content:
    content = content.replace(old_generate, new_generate)
    patched = True
    print("Patched: stream_generate kwargs added")
else:
    print("WARN: stream_generate anchor not found", file=sys.stderr)

if not patched:
    print("ERROR: no patches applied — server.py format may have changed", file=sys.stderr)
    sys.exit(2)

with open(target, "w") as f:
    f.write(content)
print(f"Done: {target}")
PY
  ok "patched $target"
}

# ── Locate the uv-tool-installed mlx-lm server.py ────────────────────────
MLX_LM_TOOL="${HOME}/.local/share/uv/tools/mlx-lm"

shopt -s nullglob
targets=()
for site in "$MLX_LM_TOOL"/lib/python*/site-packages; do
  [[ -f "$site/mlx_lm/server.py" ]] && targets+=("$site/mlx_lm/server.py")
done

if [[ ${#targets[@]} -eq 0 ]]; then
  warn "No mlx-lm install found under ~/.local/share/uv/tools/"
  warn "Install first: uv tool install mlx-lm"
  exit 0
fi

for t in "${targets[@]}"; do patch_mlx_lm_server_kv "$t"; done

ok "mlx-lm patches applied"
