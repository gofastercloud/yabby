# Performance — inference backend and measured baselines

Target hardware: Apple Silicon Mac Mini, M4 Pro, 24 GB unified memory.
Target model: `gemma4:26b` (25.8B params, Q4_K_M, gemma4 MoE architecture, ~15 GB on disk).
Measurement date: 2026-04-10.

## TL;DR

| Setting                              | Decode (tok/s) | Prefill (tok/s, warm) | Notes |
|--------------------------------------|----------------|-----------------------|-------|
| Ollama 0.20.0, `q4_0` KV, FA=1       | 50.8           | ~680                  | stale pre-upgrade daemon |
| Ollama 0.20.4, `q8_0` KV, FA=1       | 47.0           | ~210                  | Homebrew default         |
| **Ollama 0.20.4, `q4_0` KV, FA=1**   | **51.2**       | **~690**              | **current production**   |

Community MLX-native benchmarks for the same model on similar silicon report
85-134 tok/s decode. The ~1.7-2.6x gap is real; closing it requires either a
general-purpose MLX LLM runner in Ollama (not available in 0.20.4) or a switch
to `mlx-lm.server` as a drop-in OpenAI-compat endpoint. See the "MLX alternative"
section below.

## Inference backend — what's actually running

Ollama 0.20.4 contains an MLX runner but it ships under `github.com/ollama/ollama/x/imagegen/mlx`
and is gated by the experimental `use_imagegen_runner` modelfile parameter /
`--imagegen-engine` runner flag. Error strings in the binary make the scope
explicit:

    imagegen runner only supports image generation models
    Use the imagegen runner for LLM inference     (help text for the experimental flag)
    This experimental version of Ollama has the ...

All text inference — including `gemma4:26b` — runs through the `--ollama-engine`
Go runner with `library=Metal` (Apple Metal / MPS), which you can verify in
`/opt/homebrew/var/log/ollama.log`:

    source=runner.go:67 msg="discovering available GPUs..."
    source=server.go:444 msg="starting runner" cmd=".../ollama runner --ollama-engine --port ..."
    source=types.go:42  msg="inference compute" library=Metal compute=0.0 name=Metal description="Apple M4 Pro"

The Homebrew formula depends on `mlx-c` (libmlxc.dylib), but that dependency
exists for the image generation runner, not LLM inference.

## Environment variables

Production settings (applied by `scripts/start.sh`, `.env.example`, and
`scripts/ollama-tune-brew.sh` for the Homebrew-managed service):

    OLLAMA_HOST=127.0.0.1:11434
    OLLAMA_FLASH_ATTENTION=1
    OLLAMA_KV_CACHE_TYPE=q4_0
    OLLAMA_KEEP_ALIVE=-1
    OLLAMA_NUM_PARALLEL=1
    OLLAMA_MAX_LOADED_MODELS=1

Rationale for `q4_0` over `q8_0`: on an M4 Pro 24 GB running `gemma4:26b` Q4_K_M,
`q4_0` KV cache is measurably ~9% faster in decode, halves the per-token KV
footprint, and frees VRAM for longer contexts. Upstream Ollama quality
regressions for `q4_0` KV on modern Gemma quantisations are negligible at
Q4_K_M weights — the weights are already the dominant quality floor.

`OLLAMA_FLASH_ATTENTION=1` is safe on `gemma4:26b`. It is **not** safe on
`gemma4:31b` (hang on sequences >500 tokens — see `scripts/detect-model.sh`);
the wizard disables FA automatically if the 31B variant is selected.

## Gotcha — Homebrew plist wins over `~/.opendeclawed/.env`

`brew services start ollama` launches `ollama serve` from
`~/Library/LaunchAgents/homebrew.mxcl.ollama.plist`, copied at start time from
`/opt/homebrew/opt/ollama/homebrew.mxcl.ollama.plist`. The plist's
`EnvironmentVariables` dict takes precedence over anything in
`~/.opendeclawed/.env`, anything set by `launchctl setenv`, and anything
exported in the user's shell. The upstream formula hard-codes
`OLLAMA_KV_CACHE_TYPE=q8_0`, so a brew-launched Ollama will silently revert
to the slower setting on every `brew upgrade` and every `brew services restart`.

Fix: run `scripts/ollama-tune-brew.sh` after install and after every brew
upgrade. It patches both the source plist and the LaunchAgents copy, bounces
the service, and verifies the new env via `ps eww`. `scripts/start.sh` detects
drift on each start and prints a warning pointing at this script.

For users who prefer OpenDeclawed to own the Ollama lifecycle entirely:
`brew services disable ollama` and let `scripts/start.sh` launch Ollama itself.

## Reproduction

Make sure nothing stale is listening on 11434 and run the benchmark three times:

```bash
# 1. verify version and running config
curl -sS http://127.0.0.1:11434/api/version
ps eww "$(pgrep -f 'ollama serve' | head -1)" | tr ' ' '\n' | grep -E '^OLLAMA'

# 2. warm the model
curl -sS http://127.0.0.1:11434/api/chat \
  -d '{"model":"gemma4:26b","messages":[{"role":"user","content":"warmup"}],"stream":false}' >/dev/null

# 3. benchmark
for i in 1 2 3; do
  curl -sS http://127.0.0.1:11434/api/chat \
    -d '{"model":"gemma4:26b","messages":[{"role":"user","content":"Write a single sentence about the ocean."}],"stream":false}' \
  | uv run --no-project python -c '
import json, sys
d = json.load(sys.stdin)
ed = d["eval_duration"] / 1e9
pd = d["prompt_eval_duration"] / 1e9
print(f"run: prompt={d[\"prompt_eval_count\"]}t/{pd:.3f}s={d[\"prompt_eval_count\"]/pd:.1f}tok/s  "
      f"decode={d[\"eval_count\"]}t/{ed:.3f}s={d[\"eval_count\"]/ed:.1f}tok/s  "
      f"total={d[\"total_duration\"]/1e9:.3f}s")'
done
```

Do NOT benchmark via the OpenClaw agent — tool-call loops, prompt overhead,
and container networking add ~40 seconds of noise per turn and obscure the
underlying decode rate.

## Operational notes

- Agent turn for `date -u` via exec ran ~52s on the baseline; this is dominated
  by prompt assembly and tool-call parsing, not decode. A ~5-10 tok/s decode
  improvement alone will not move that number — the fix for agent-turn latency
  is prompt caching and shorter system prompts, which is a separate workstream.
- `vram="17.8 GiB"` is what Ollama sees on the 24 GB box after macOS overhead.
  The 25.8B weights at Q4_K_M fit comfortably with `q4_0` KV; moving to `q8_0`
  KV cuts the usable context budget in half without a decode win.
- `OLLAMA_KEEP_ALIVE=-1` prevents the model from being evicted after 5 minutes
  of idle, which matters for launchd-driven cron jobs that otherwise pay a
  ~20-30s cold-load every invocation.

## MLX alternative — `mlx-lm` (evaluated 2026-04-10, does not currently fit)

`mlx-lm` exposes Apple MLX directly via an OpenAI-compatible server. On paper
this is the obvious escape hatch while Ollama lacks a general MLX LLM runner.
In practice, it does not run `gemma4:26b` on a 24 GB M4 Pro without root-level
wired-memory tuning.

What was tested:

    uv tool install mlx-lm                                            # ~200 MB of deps
    uv tool run --from mlx-lm mlx_lm.generate \
      --model mlx-community/gemma-4-26b-a4b-it-4bit \
      --prompt "Write a single sentence about the ocean." --max-tokens 100

(`mlx-community/gemma-4-26b-a4b-it-4bit` is the Apache-2.0 MLX quantisation
of the 26B MoE with ~4B active params, the apples-to-apples match for
Ollama's `gemma4:26b` Q4_K_M at 25.8B / architecture=gemma4.)

Outcome: the model weights downloaded cleanly (~15 GB), but the first forward
pass crashed with:

    libc++abi: terminating due to uncaught exception of type std::runtime_error:
    [METAL] Command buffer execution failed: Insufficient Memory
    (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)

This reproduced with Ollama unloaded (~14 GB of VRAM free by `vm_stat`) and
with `--max-kv-size 256`. `mlx-lm` uses MLX's default allocation strategy,
which on macOS is bounded by `sysctl iogpu.wired_limit_mb`. The stock 24 GB
limit is not enough to eagerly load a Q4 gemma4 MoE through MLX; Ollama
avoids this because its GGUF loader mmaps weights and the llama.cpp Metal
backend pages more aggressively. Raising `iogpu.wired_limit_mb` via
`sudo sysctl -w iogpu.wired_limit_mb=20480` is a known workaround but
requires root, does not persist across reboot by default, and risks
system-wide OOM behaviour on an already-constrained box.

Conclusion: `mlx-lm` is not a drop-in replacement for this hardware + this
model today. Options, in order of increasing invasiveness:

1. **Wait for Ollama to ship a non-experimental MLX LLM runner** (tracked in
   CLAUDE.md roadmap). This is the no-code path.
2. **Run a smaller MLX model on `mlx-lm.server`** — e.g. `gemma-4-12b` or a
   non-MoE variant — and accept the quality drop. Not evaluated.
3. **Raise `iogpu.wired_limit_mb`** (sudo sysctl), accept the stability risk,
   and re-benchmark. Not currently justified given option 1 is free.

If option 1 doesn't land within a reasonable horizon, revisit option 3 and
measure. Until then, production stays on Ollama 0.20.4 + Metal + q4_0 KV.

### Clean rollback from this evaluation

`mlx-lm` was installed into the per-user uv tools directory. To remove:

    uv tool uninstall mlx-lm

The downloaded model weights live under `~/.cache/huggingface/hub/`. To
reclaim the ~15 GB:

    uv tool run --from mlx-lm mlx_lm.manage --scan
    uv tool run --from mlx-lm mlx_lm.manage --delete --pattern gemma-4-26b-a4b-it-4bit
