# mlx-vlm prompt prefix caching + TurboQuant shape-check fix

This directory vendors two patches that together make prompt-prefix
caching work end-to-end on `mlx_vlm.server` when the model is running
with TurboQuant-quantized KV cache (`--kv-bits 3 --kv-quant-scheme
turboquant`). Both are applied at install time by
`scripts/apply-mlx-patches.sh`.

## The two patches

### 1. `pr995.diff` — Blaizzy/mlx-vlm#995 (runtime-only subset)

Author: `eloe` (Eric Loes) on 2026-04-09.
Upstream status: **OPEN**, 0 maintainer comments as of 2026-04-11.
Upstream URL: https://github.com/Blaizzy/mlx-vlm/pull/995

Full title: *"feat: prompt prefix caching with TTL eviction and
TurboQuant support"*.

Adds:

- A module-level `_prompt_cache_states: dict[str, PromptCacheState]`
  in `server.py` keyed by `model_name` (or `model_name::cache_key`
  if `prompt_cache_key` is provided in the request).
- `get_prompt_cache_state()` helper + `evict_stale_prompt_caches()` TTL
  eviction (env-var `PROMPT_CACHE_TTL`, default 300 s).
- `PromptCacheState.last_used` / `created_at` / `touch()` so the LRU
  has something to reason about.
- Wiring into all four generation paths (chat-completions stream +
  non-stream, responses stream + non-stream) to consume and update the
  cache state via `prompt_cache_state=` kwarg on `stream_generate`.
- `GenerationResult.cached_tokens` field (not populated by the
  non-streaming response-builder, but used by the streaming path).
- Prefix-length-based KV reuse in `generate.py::stream_generate` at
  the point where the request's token_ids are about to be prefilled.
  If the cached prefix matches at least `max(512, cached_total // 2)`
  tokens, the cached KV state is trimmed to that length and reused.

Vendored here at `pr995.diff`. This is the **runtime-only subset** —
`pr995-full.diff` (not vendored) also includes the test file
`mlx_vlm/tests/test_server.py`, which we skip at install time so the
target package doesn't need pytest dependencies.

### 2. Inline turboquant-shape-fix (applied via `patch_mlx_vlm_prompt_cache`)

On top of PR #995, there's a TurboQuant-specific bug: the shape-check
guard at `generate.py:780` reads `c.keys.shape[2]` and compares it to
`reused_prefix_len`. For **un**quantized KV caches this is correct —
`c.keys` is a `(heads, kv_heads, seq_len, head_dim)` tensor and
`shape[2]` is the token count. For **TurboQuant**-quantized KV caches
`c.keys` has a grouped/chunked layout where `shape[2]` reflects the
**group size (typically 1024)**, not the actual token offset.

Result: every cache-reuse attempt with a TurboQuant cache fails the
shape check, falls into the `invalidate + rebuild` branch, and
silently defeats the entire cache. We observed this as
`Cache shape mismatch: expected seq=N, got 1024` log spam and **zero
measured prefill speedup** on warm calls despite PR #995 being
otherwise correctly applied.

Fix: trust `c.offset` first when present (it's the authoritative
counter for both unquantized and quantized caches under the existing
MLX cache abstractions) and only fall back to shape-based comparison
when `offset` is unavailable.

Applied inline by `apply-mlx-patches.sh::patch_mlx_vlm_prompt_cache`
using the same find/replace pattern as the other patches in that
script. The marker line `LOCAL PATCH (OpenDeclawed, 2026-04-11):
TurboQuant` makes it idempotent.

## Measured impact on the OpenDeclawed stack

Two back-to-back agent turns via `docker exec ... agent` on the live
stack (M4 Pro 24 GB, Gemma 4 26B-A4B, ~26k-token system prompt):

| Run | Prompt size | Duration | Prefill rate |
|---|---:|---:|---:|
| Cold (turn 1) | 25 906 tok | 144 708 ms (~2:24) | ~500 tok/s |
| Warm (turn 2) | 25 906 tok | **5 949 ms (~5.9 s)** | ~44 789 tok/s (cache) |

**~24× end-to-end speedup** on identical agent turns. The prefill
progress bars in `mlx-vlm.log` disappear entirely for warm calls —
the server skips prefill and jumps straight to decode.

For the direct `/v1/chat/completions` endpoint (no gateway) the
measurement was even cleaner: 13.9 s cold → **0.36 s warm** on a
6647-token prompt (non-streaming, same `prompt_cache_key`).

## When to retire

When Blaizzy/mlx-vlm#995 merges and ships in a release, and the
TurboQuant shape-check fix makes it into the merged PR or into a
follow-up:

1. `uv tool upgrade mlx-vlm` to pull the new release.
2. Drop both entries from `apply-mlx-patches.sh`.
3. Remove this directory.
4. `update.sh`'s `check_upstream_mlx_prs()` will stop flagging
   these.

Until then, the install path lives entirely behind
`apply-mlx-patches.sh` and is tied to the specific `mlx-vlm` version
we pin in `install.sh` / `Brewfile`. A version bump that moves the
target code will cause `patch -p1` to reject — the script fails loudly
in that case so we catch it early.

## Upstream PR feedback

Intending to leave a supportive +1 comment on Blaizzy/mlx-vlm#995 with
our empirical speedup numbers plus a bug report on the TurboQuant
shape-check issue, so `eloe` has the concrete reproduction and the
suggested one-line fix. See `docs/upstream-prs/README.md` for the
status table of all upstream patches we carry.
