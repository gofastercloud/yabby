#!/usr/bin/env bash
# scripts/apply-mlx-patches.sh — Apply local patches to the uv-tool-installed
# mlx-lm and mlx-vlm packages. Both patches fix upstream bugs that block the
# OpenClaw gateway from getting structured tool_calls out of Gemma 4 26B-A4B.
#
# Idempotent: safe to re-run. Detects already-patched files by a marker
# comment and skips them.
#
# Upstream status (as of 2026-04-10):
#   - mlx-lm gemma4 parser: buggy in v0.31.2 (PR #1105, merged 2026-04-05).
#     Reported upstream; waiting for fix release.
#   - mlx-vlm streaming tool_calls: reported upstream; no fix release yet.
#
# This script is called by install.sh after `uv tool install mlx-vlm`.
set -euo pipefail

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; RESET='\033[0m'
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

MARKER='LOCAL PATCH (OpenDeclawed, 2026-04-10)'

# ── mlx-lm: gemma4 parser graceful failure ──────────────────────────────────
# Location: under both mlx-lm AND mlx-vlm uv tool installs (mlx-vlm bundles
# its own copy of mlx-lm as a dependency).
patch_mlx_lm_gemma4() {
  local target="$1"
  if [[ ! -f "$target" ]]; then
    warn "mlx-lm gemma4.py not found at $target — skipping"
    return 0
  fi
  if grep -q "$MARKER" "$target"; then
    info "mlx-lm gemma4.py already patched: $target"
    return 0
  fi
  info "patching mlx-lm gemma4.py: $target"
  uv run python - "$target" <<'PY'
import sys, re
p = sys.argv[1]
src = open(p).read()
old = '''def parse_tool_call(text: str, _: Optional[Any] = None):
    matches = list(_tool_call_regex.finditer(text))
    if not matches:
        raise ValueError("No function provided.")
    if len(matches) == 1:
        return _parse_single(matches[0])
    return [_parse_single(m) for m in matches]'''
new = '''def parse_tool_call(text: str, _: Optional[Any] = None):
    # LOCAL PATCH (OpenDeclawed, 2026-04-10):
    # Upstream raises ValueError("No function provided.") when the model
    # emits tool-call delimiters but the inner text doesn't match the
    # call:name{...} regex. That exception propagates out of the HTTP
    # handler, drops the connection, and manifests as a timeout in every
    # downstream client (including OpenClaw's gateway). Gracefully return
    # an empty list instead.
    matches = list(_tool_call_regex.finditer(text))
    if not matches:
        return []
    parsed = []
    for m in matches:
        try:
            parsed.append(_parse_single(m))
        except (ValueError, json.JSONDecodeError):
            continue
    return parsed'''
if old not in src:
    print(f"WARN: expected pre-patch snippet not found in {p} — is this a different mlx-lm version?", file=sys.stderr)
    sys.exit(2)
open(p, 'w').write(src.replace(old, new))
print(f"patched {p}")
PY
  ok "patched $target"
}

# ── mlx-vlm: streaming-path suppression after tool_call_start ────────────────
patch_mlx_vlm_server() {
  local target="$1"
  if [[ ! -f "$target" ]]; then
    warn "mlx-vlm server.py not found at $target — skipping"
    return 0
  fi
  if grep -q "$MARKER" "$target"; then
    info "mlx-vlm server.py already patched: $target"
    return 0
  fi
  info "patching mlx-vlm server.py: $target"
  uv run python - "$target" <<'PY'
import sys
p = sys.argv[1]
src = open(p).read()
old = '''                    output_text = ""
                    request_id = f"chatcmpl-{uuid.uuid4()}"
                    for chunk in token_iterator:
                        if chunk is None or not hasattr(chunk, "text"):
                            print("Warning: Received unexpected chunk format:", chunk)
                            continue

                        output_text += chunk.text

                        # Yield chunks in Server-Sent Events (SSE) format
                        usage_stats = {'''
new = '''                    output_text = ""
                    request_id = f"chatcmpl-{uuid.uuid4()}"
                    # LOCAL PATCH (OpenDeclawed, 2026-04-10):
                    # When the model emits a tool-call start marker mid-stream,
                    # stop forwarding content deltas to the client. Upstream
                    # mlx-vlm streams the raw tool-call markup as content
                    # deltas AND sends structured tool_calls in the final
                    # chunk, which confuses OpenAI-compatible clients.
                    tc_start = (
                        tool_module.tool_call_start
                        if tool_parser_type is not None
                        and hasattr(tool_module, "tool_call_start")
                        else None
                    )
                    suppress_content = False
                    for chunk in token_iterator:
                        if chunk is None or not hasattr(chunk, "text"):
                            print("Warning: Received unexpected chunk format:", chunk)
                            continue

                        output_text += chunk.text

                        # Once the tool-call start marker appears, stop
                        # streaming content deltas — we will emit the parsed
                        # tool_calls in the final chunk below.
                        if tc_start and tc_start in output_text:
                            suppress_content = True
                        if suppress_content:
                            # Still need to track usage for the final chunk.
                            usage_stats = {
                                "input_tokens": chunk.prompt_tokens,
                                "output_tokens": chunk.generation_tokens,
                                "total_tokens": chunk.prompt_tokens
                                + chunk.generation_tokens,
                                "prompt_tps": chunk.prompt_tps,
                                "generation_tps": chunk.generation_tps,
                                "peak_memory": chunk.peak_memory,
                            }
                            continue

                        # Yield chunks in Server-Sent Events (SSE) format
                        usage_stats = {'''
if old not in src:
    print(f"WARN: expected pre-patch snippet not found in {p} — is this a different mlx-vlm version?", file=sys.stderr)
    sys.exit(2)
open(p, 'w').write(src.replace(old, new))
print(f"patched {p}")
PY
  ok "patched $target"
}

# ── Locate the uv-tool-installed package files ──────────────────────────────
# `uv tool install` puts packages under ~/.local/share/uv/tools/<tool>/lib/
# pythonX.Y/site-packages/. Both mlx-lm AND mlx-vlm bundle their own copies
# of mlx-lm, so we need to patch both sets.
MLX_LM_TOOL="${HOME}/.local/share/uv/tools/mlx-lm"
MLX_VLM_TOOL="${HOME}/.local/share/uv/tools/mlx-vlm"

# Glob for site-packages paths (python version varies)
shopt -s nullglob
mlx_lm_targets=()
for base in "$MLX_LM_TOOL" "$MLX_VLM_TOOL"; do
  for site in "$base"/lib/python*/site-packages; do
    [[ -f "$site/mlx_lm/tool_parsers/gemma4.py" ]] \
      && mlx_lm_targets+=("$site/mlx_lm/tool_parsers/gemma4.py")
  done
done

mlx_vlm_targets=()
for site in "$MLX_VLM_TOOL"/lib/python*/site-packages; do
  [[ -f "$site/mlx_vlm/server.py" ]] \
    && mlx_vlm_targets+=("$site/mlx_vlm/server.py")
done

if [[ ${#mlx_lm_targets[@]} -eq 0 ]] && [[ ${#mlx_vlm_targets[@]} -eq 0 ]]; then
  warn "No mlx-lm or mlx-vlm installs found under ~/.local/share/uv/tools/"
  warn "Install them first: uv tool install mlx-vlm==0.9.0"
  exit 0
fi

for t in "${mlx_lm_targets[@]}"; do patch_mlx_lm_gemma4 "$t"; done
for t in "${mlx_vlm_targets[@]}"; do patch_mlx_vlm_server "$t"; done

ok "mlx patches applied"
