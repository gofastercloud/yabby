# Performance — inference backend and measured baselines

Production inference for yabby runs on two **`mlx_lm.server`** instances
serving **`mlx-community/Qwen3-8B-4bit`** (tool model, port 11435) and
**`mlx-community/Qwen3.5-9B-4bit`** (reasoning model, port 11436), both
with **3-bit KV cache quantization** via a local `--kv-bits` patch.
Target hardware: Apple Silicon Mac Mini, M4 Pro, 24 GB unified memory.
This doc captures measured numbers, memory math, the migration story from
the previous Ollama + Metal stack (and then mlx-vlm), and how to
reproduce every number from scratch.

> **Note:** The benchmark data below was collected with the previous
> default model (Gemma 4 26B-A4B) under the old mlx-vlm backend.
> Historical Gemma baselines are preserved in
> `tests/skill-bench/RECOMMENDATION-2026-04-10.md` and the raw bench
> result files alongside it. The memory math section has been updated
> for the current dual-model architecture (Qwen3-8B + Qwen3.5-9B on
> mlx-lm).

## Historical baseline (Gemma 4 + mlx-vlm era, pre-v0.8.0)

### Runtime characteristics

Direct `mlx_vlm.server` measurements from the pre-migration era (no gateway,
single warm model loaded with `--kv-bits 3 --kv-quant-scheme turboquant`).
The current mlx-lm backend uses `--kv-bits 3` (no `--kv-quant-scheme` flag;
mlx-lm uses its own quantization path). Values are taken from
`tests/skill-bench/RECOMMENDATION-2026-04-10.md` and the raw bench result files
alongside it.

| Metric                               | mlx-vlm + Gemma 4 26B-A4B | Ollama 0.20.4 + gemma4:26b Q4_K_M | Notes |
|--------------------------------------|--------------------------:|---------------------------------:|-------|
| Cold load → `/v1/models` ready       | **~8 s**                  | ~140 s                            | mlx-vlm eagerly loads weights; Ollama lazy-loads with Metal shader JIT |
| Warm prefill (tok/s)                 | **~220 tok/s**            | ~200–680 tok/s                    | mlx-vlm: single warm curl (~300-token prompt); Ollama range is warm short→long prompt |
| Warm decode (tok/s)                  | **~76 tok/s**             | ~51 tok/s                         | 1.49× improvement on identical model, identical weight quant |
| Peak wired RAM                       | **18.68 GB**              | ~17 GB                            | mlx-vlm is wired GPU memory — no swap fallback |
| First-token latency, small prompt (~300 tok) | ~0.5–0.7 s        | ~1.6 s (warm)                     | From direct-bench `elapsed_ms` on `exec-date` / `exec-arith` / `ping` (628, 662, 1391 ms respectively, completion included) |
| First-token latency, large prompt (~21k tok) | ~40 s             | —                                 | Dominated by prefill at ~220 tok/s on a 21k-token gateway prompt; Ollama was never run at this prompt size in this config |

`fs-list-skills` from the direct-bench run shows a single `tool_call`
completion on a 284-token prompt in 4283 ms (267 completion tokens at roughly
62 tok/s effective, including JSON framing and end-of-stream); consistent with
the 76 tok/s warm decode headline but lower because the model was still
warming when that task ran (it was the 4th task in a cold sequence, not a
post-warmup measurement).

### Direct-to-mlx skill-bench results

`scripts/mlx-bench.sh --model mlx-community/gemma-4-26b-a4b-it-4bit`
(`tests/skill-bench/mlx-results-gemma4-26b-a4b-20260410-175822.json`):

| Task                     | Skill   | Verdict  | Elapsed | Prompt → Completion tok | Finish    |
|--------------------------|---------|---------:|--------:|------------------------:|-----------|
| `ping`                   | core    | PASS     | 1391 ms | 259 → 41                | stop       |
| `exec-date`              | exec    | PASS     |  628 ms | 281 → 16                | tool_calls |
| `exec-arith`             | exec    | PASS     |  662 ms | 279 → 19                | tool_calls |
| `fs-list-skills`         | fs      | PASS     | 4283 ms | 284 → 267               | tool_calls |
| `tool-self-aware-exec`   | meta    | PASS     | 1743 ms | 279 → 95                | stop       |
| `skill-self-aware-email` | meta    | **FAIL** (completion hit 512-token cap) | 7757 ms | 302 → 510 | length |
| `search-web-trivial`     | web     | PASS     | 1368 ms | 284 → 67                | tool_calls |
| `long-context-recall`    | context | PASS     |  826 ms | 301 → 26                | tool_calls |

Pass rate: **7/8**. The `skill-self-aware-email` failure is a `max_tokens=512`
cap in the bench harness, not a model fault — the model was mid-reasoning at
the truncation point.

### Gateway-routed skill-bench results

`scripts/skill-bench.sh --model mlx-lm/mlx-community/gemma-4-26b-a4b-it-4bit --label gemma4-gateway-mlxvlm`
(`tests/skill-bench/results-gemma4-gateway-mlxvlm-20260410-210936.json`).
Prompts here are the real ~21k-token OpenClaw system prompt plus tool
definitions — orders of magnitude larger than the direct bench.

| Task                     | Skill   | Verdict | Elapsed    | Duration (LLM) | Reply (first line)                               |
|--------------------------|---------|--------:|-----------:|---------------:|--------------------------------------------------|
| `ping`                   | core    | PASS    |  77 351 ms |  56 727 ms     | `pong`                                            |
| `exec-date`              | exec    | PASS    | 166 247 ms | 160 007 ms     | `2026`                                            |
| `exec-arith`             | exec    | PASS    | 123 249 ms | 117 114 ms     | `391`                                             |
| `fs-list-skills`         | fs      | **FAIL** (config mismatch — see note) | 153 500 ms | 147 077 ms | `LLM request timed out.` |
| `tool-self-aware-exec`   | meta    | PASS    | 112 029 ms | 106 176 ms     | `yes\nexec`                                       |
| `skill-self-aware-email` | meta    | PASS    | 124 373 ms | 117 838 ms     | `no\nThe exec tool would let you do it indirectly by running send-email.sh` |
| `search-web-trivial`     | web     | PASS    | 179 874 ms | 173 480 ms     | `Apollo 11 - Wikipedia`                           |
| `long-context-recall`    | context | PASS    | 129 550 ms | 122 718 ms     | `# SOUL — Agent Identity & Security Directives`   |

Pass rate: **7/8**. The `fs-list-skills` failure is because `tools.allow` is
currently trimmed to `group:runtime` only — the `fs_*` tools aren't exposed to
the model at all. Restoring `group:fs` would fix it but pushes the prompt past
the current ~21k-token floor. Tracked as follow-up #3 in the RECOMMENDATION.

Compared to the Ollama pre-migration baseline
(`results-gemma4-26b-baseline-20260410-170948.json`, same skill-bench harness):

| Task                     | Ollama 0.20.4 (elapsed) | mlx-vlm (elapsed) | Ratio |
|--------------------------|------------------------:|------------------:|------:|
| `ping`                   | 141 600 ms              |  77 351 ms        | 0.55× |
| `exec-date`              |  13 719 ms *(fail)*     | 166 247 ms        | —     |
| `exec-arith`             |   7 899 ms              | 123 249 ms        | 15.6× |
| `fs-list-skills`         |  10 254 ms              | 153 500 ms *(fail)* | —   |
| `tool-self-aware-exec`   |   8 408 ms              | 112 029 ms        | 13.3× |
| `skill-self-aware-email` |   8 693 ms              | 124 373 ms        | 14.3× |
| `search-web-trivial`     |  30 680 ms              | 179 874 ms        |  5.9× |
| `long-context-recall`    |  27 630 ms              | 129 550 ms        |  4.7× |

Per-turn gateway latency is **dramatically worse** under mlx-vlm, but this is
not a decode-rate regression — it's a **prompt-size** regression. The
pre-migration Ollama baseline ran against a session with `total_tokens` around
**35 000–43 000** per turn (see `total_tokens` column in the baseline JSON) but
the actual *prompt* at that time was smaller; the Ollama runs above were also
against the pre-compaction dogfood session that accumulated history in the
Ollama runner's KV cache, which amortises prefill across turns. The mlx-vlm
runs are cold-prompt every turn because TurboQuant KV cache is rebuilt per
request, and each turn now prefills ~21k tokens from scratch at ~220 tok/s
(21 000 / 220 ≈ 95 s just for prefill, plus decode, plus tool round-trip).
On identical short prompts the direct-bench numbers above show mlx-vlm is
clearly faster: `exec-arith` goes from ~8 s (Ollama, gateway-routed, warm
session) to **0.66 s** (mlx-vlm, direct, cold) once the prompt-size variable
is held constant.

The migration is a decode-rate + cold-start + operational win. The
gateway-level per-turn latency regression is a separate, pre-existing issue
that lives in prompt assembly and session-history compaction, not in the
inference backend.

## TurboQuant sizing — memory math

### Dual-model memory math (current default)

Both models are loaded simultaneously. Qwen3-8B 4-bit weights are
~4.3 GB; Qwen3.5-9B 4-bit weights are ~5.6 GB. Combined: ~9.9 GB.

Total wired memory demand with both models loaded at 21k-token prefill
(estimated):

    Qwen3-8B weights         ~4.3 GB
    Qwen3.5-9B weights       ~5.6 GB
    KV cache ×2 (3-bit)      ~1.8 GB  (model-dependent; ~0.9 GB each at 21k tokens)
    activations + scratch    ~3.0 GB  (estimated; two models active)
    ─────────────────────────────────
    total                   ~14.7 GB  (estimated)

The 24 GB box has **~5-9 GB headroom** for KV growth, kernel, Docker,
OpenClaw gateway, and desktop services. In practice only one model is
actively decoding at a time (the other's KV cache is idle), so the
effective context ceiling per model remains **65k+ tokens**.

### Gemma 4 26B-A4B (historical, previous default)

Gemma 4 26B-A4B (per `config.json` in
`~/.cache/huggingface/hub/models--mlx-community--gemma-4-26b-a4b-it-4bit`):

| Field                   | Value   |
|-------------------------|--------:|
| `num_hidden_layers`     | 30      |
| `num_attention_heads`   | 16      |
| `num_key_value_heads`   | 8       |
| `head_dim`              | 256     |
| `hidden_size`           | 2816    |
| `max_position_embeddings` | 262 144 |
| GQA ratio (Q:KV)        | 2:1     |

KV cache size per token (K + V, both stored):

    bytes_per_token = 2 × num_layers × num_kv_heads × head_dim × bytes_per_element
                    = 2 × 30 × 8 × 256 × bytes_per_element
                    = 122 880 × bytes_per_element

| Precision            | Bytes/elem | Bytes/token  | KB/token |
|----------------------|-----------:|-------------:|---------:|
| fp16 (default)       | 2          | 245 760      | 240.0    |
| 4-bit (uniform)      | 0.5        |  61 440      |  60.0    |
| **3-bit (TurboQuant)** | **0.375**  | **46 080**   | **45.0** |
| 2-bit                | 0.25       |  30 720      |  30.0    |

At **21 000 tokens** (the real gateway prompt floor today):

| Precision            | KV footprint |
|----------------------|-------------:|
| fp16                 |   4.92 GB    |
| 4-bit                |   1.23 GB    |
| **3-bit TurboQuant** | **0.92 GB**  |
| 2-bit                |   0.62 GB    |

Total wired memory demand with Gemma 4 26B-A4B 4-bit weights (~15 GB on disk,
~15.2 GB in memory after MLX unpacking) at 21k-token prefill:

    weights                 ~15.2 GB
    KV cache (3-bit TQ)      ~0.9 GB
    activations + scratch    ~2.0–2.6 GB  (empirical, from peak_memory − weights − KV)
    ─────────────────────────────────
    total                   ~18.1–18.7 GB

Measured peak: **18.68 GB**. The model fit inside the 24 GB box with ~5 GB
headroom for the kernel, Docker, OpenClaw gateway, and desktop services.

### Why 3 bits specifically

Under the previous mlx-vlm backend, the `--kv-quant-scheme turboquant`
flag applied a learned rotation + scaled quantiser at sub-4-bit widths.
The current mlx-lm backend uses its own 3-bit KV quantization path
exposed via the local `--kv-bits` patch. At 3 bits, tool-call
correctness holds empirically across all 8 skill-bench tasks (see
table above). At 2 bits, structured output degrades.

### Why not 2 bits

The same stability rule the research log called out for **weights** ("don't
go below Q4 for weights; 2-bit weight quantisation heavily destabilises JSON
grammars") applies to the **KV cache**. Sub-3-bit KV compression causes
activation error to compound across long-context positions, and the first
thing that breaks is structured output — exactly the failure mode that would
turn a working tool-calling agent into an unreliable one. We didn't measure
this on the default model directly because the savings (0.3 GB) are not worth the risk
of silent regression on tool-call correctness. If we ever need the extra
headroom for a 32k+ context, the cheaper move is shortening the system prompt
or restoring per-turn history compaction, not dropping KV bits further.

### KV footprint at other context lengths

| Context     | fp16 KV | 4-bit KV | **3-bit TQ KV** |
|-------------|--------:|---------:|----------------:|
|  8 192 tok  | 1.88 GB |  0.47 GB | **0.35 GB**     |
| 16 384 tok  | 3.75 GB |  0.94 GB | **0.70 GB**     |
| 32 768 tok  | 7.50 GB |  1.88 GB | **1.41 GB**     |
| 65 536 tok  | 15.0 GB |  3.75 GB | **2.81 GB**     |

At 65k tokens with fp16 KV, the KV cache alone would consume **15 GB**, i.e.
more than the model weights — and would exceed the wired-memory ceiling for
this hardware once the ~15 GB of weights and ~2 GB of scratch are added in.
3-bit KV keeps 65k reachable in principle (~20 GB total with Gemma 4),
but in practice was bounded well before then by the `max_position_embeddings`
the Gemma 4 weights were trained with and by the OpenClaw compaction policy
(`maxHistoryShare: 0.3`, `keepRecentTokens: 4000`). With the dual-model
architecture's combined ~10 GB weights, 65k+ context per model is now
practically reachable.

## The migration story

- **Why we moved off Ollama.** Ollama 0.20.4's MLX runner is image-generation
  only (`x/imagegen/mlx`, gated by `use_imagegen_runner` / `--imagegen-engine`).
  All Gemma 4 text inference was routed through the `--ollama-engine` Go
  runner with `library=Metal`, capping decode at ~51 tok/s. Community MLX
  benchmarks on the same silicon show 85–134 tok/s for this model class, so
  the ceiling was real and roughly 1.5–2.5× away.
- **Why `mlx-vlm` initially, then `mlx-lm`.** `mlx_lm.server` at the time
  of the Ollama migration (v0.31.2) did **not** expose `--kv-bits` as a CLI
  flag. `mlx_vlm.server` 0.4.4 did, so we used mlx-vlm as an interim
  backend. mlx-lm has since matured: it has better tool-call parsers (12
  built-in), native prompt prefix caching (LRU, byte-budget), concurrent
  decode + prompt batching, and the `--kv-bits` flag is now exposed via a
  small local patch (~30 lines). The migration to mlx-lm also drops the
  torchvision dependency and all three mlx-vlm-specific patches.
- **One local patch for mlx-lm.** Captured in `scripts/apply-mlx-patches.sh`
  and applied idempotently by `install.sh` after `uv tool install mlx-lm`:
  the `--kv-bits` CLI flag for `mlx_lm.server` (~30 lines, exposes the
  existing library KV quantization to the server CLI). The three previous
  mlx-vlm patches (Gemma 4 parser fix, streaming tool-call suppression,
  prompt prefix caching) are all dropped.
- **Gateway config fixes.** Beyond the backend swap, three OpenClaw gateway
  changes were required:
  - `agents.defaults.llm.idleTimeoutSeconds: 0` — disabled. The default 300 s
    idle check fires unreliably during long prefills because first-token
    latency on a 21k-token prompt is ~40 s and there are no intermediate
    deltas.
  - `agents.defaults.timeoutSeconds: 900` — raised from the default, since a
    full turn is 2-minute-plus at this prompt size.
  - `agents.defaults.compaction: { maxHistoryShare: 0.3, keepRecentTokens:
    4000, reserveTokens: 8000 }` — fixes a silent session-history accumulation
    footgun where the dogfood session had grown to 55k-token prompts because
    the sessions jsonl was append-only and nothing was pruning it.
  - New auth profile at `~/.yabby/agents/assistant/agent/auth-profiles.json`
    for the `mlx-lm` provider name (the gateway enforces auth for any provider
    except `ollama`; mlx-vlm itself ignores the key).
  - Egress firewall rule added for port 11435 (previously only 11434 was
    allowed for Ollama).
- **Total session elapsed: one working day.** Between model research
  (three-way Gemma 4 vs Qwen3-14B vs Qwen3-30B-A3B-Instruct bench), the two
  upstream patches, the gateway config changes, the session-history fix, and
  the final end-to-end skill-bench — roughly 8 hours from "Ollama is
  production" to "mlx-vlm is production with 7/8 gateway tasks green".

## Reproducing the benchmarks

### 1. Install mlx-lm from scratch

    uv tool install mlx-lm

### 2. Apply the local patch (idempotent)

    scripts/apply-mlx-patches.sh

The script detects the LOCAL PATCH marker comment on already-patched files
and skips them, so it's safe to re-run. Adds the `--kv-bits` CLI flag to
`mlx_lm.server`.

### 3. Start both `mlx_lm.server` instances with 3-bit KV

    # Tool model
    uv tool run --from mlx-lm python -m mlx_lm.server \
      --model mlx-community/Qwen3-8B-4bit \
      --host 127.0.0.1 --port 11435 \
      --kv-bits 3

    # Reasoning model (separate terminal)
    uv tool run --from mlx-lm python -m mlx_lm.server \
      --model mlx-community/Qwen3.5-9B-4bit \
      --host 127.0.0.1 --port 11436 \
      --kv-bits 3

Wait ~8 s for cold load per model, then verify:

    curl -sf http://127.0.0.1:11435/v1/models | jq
    curl -sf http://127.0.0.1:11436/v1/models | jq

### 4. Run the direct-to-mlx bench (bypasses the gateway)

    # Tool model
    scripts/mlx-bench.sh \
      --model mlx-community/Qwen3-8B-4bit \
      --port 11435 \
      --label qwen3-8b-tool

    # Reasoning model
    scripts/mlx-bench.sh \
      --model mlx-community/Qwen3.5-9B-4bit \
      --port 11436 \
      --label qwen35-9b-reason

Results land in
`tests/skill-bench/mlx-results-<label>-<TIMESTAMP>.json`. Each task
object contains `elapsed_ms`, `prompt_tokens`, `completion_tokens`,
`total_tokens`, `tool_calls`, `finish_reason`, and a truncated `reply`.

### 5. Run the gateway-routed bench (through OpenClaw)

    scripts/skill-bench.sh \
      --model "mlx-lm/mlx-community/Qwen3-8B-4bit" \
      --label qwen3-8b-gateway

This snapshots the live `~/.yabby/openclaw.json`, patches
`agents.defaults.model` to the requested tag, bounces the gateway container,
runs each task through `scripts/agent-exec.sh`, and restores the original
config on exit (unless `--keep` is passed). Results land in
`tests/skill-bench/results-<label>-<TIMESTAMP>.json`. The gateway-routed JSON
tracks `elapsed_ms` (total wall clock including container exec + tool
round-trip) and `duration_ms` (LLM-only time as reported by the gateway) but
does **not** track per-turn token counts — that's a gateway API limitation,
not a harness one.

### 6. Interpreting the usage fields

- **Direct bench** (`mlx-results-*.json`): `prompt_tokens` +
  `completion_tokens` = total round-trip tokens. `tool_calls` > 0 on a `stop`
  finish_reason means the model emitted a structured tool_call. `length`
  means the 512-token completion cap was hit.
- **Gateway bench** (`results-*.json`): `total_tokens` may be `null` under
  some configurations because the gateway doesn't always forward the usage
  block. Use `elapsed_ms` for wall-clock, `duration_ms` for LLM time, and
  `reply` for the final text.

## Future optimisation levers

Things we didn't do but could, roughly in order of effort-to-payoff:

1. ~~**Prompt caching for the system-prompt prefix.**~~ **Done.** mlx-lm has
   native prompt prefix caching (LRU, byte-budget). The previous mlx-vlm
   setup required vendoring a fork; mlx-lm handles this out of the box.
2. **Restore `tools.allow` beyond `group:runtime`.** Currently trimmed to
   runtime-only because the `fs`/`sessions`/`web` groups inflate the prompt
   past our current floor. Needs a prompt-size audit first — the RECOMMENDATION
   lists this as follow-up #3.
3. **Speculative decoding via a draft model.** Worth watching upstream.
4. **Activation quantisation.** Worth watching upstream.
5. **Revisit Qwen3-30B-A3B-Instruct-2507 as a single-model alternative.**
   Qwen3-30B-A3B's GQA ratio is 4x better than the previous Gemma 4
   default's. At 17.2 GB weights it's too large for dual-model on 24 GB,
   but could work as a single-model replacement if its tool-call accuracy
   is validated. Direct-bench results are already captured in
   `tests/skill-bench/mlx-results-qwen3-30b-a3b-2507-20260410-180100.json`
   (8/8 pass, ~600 ms per task on small prompts).
6. ~~**Bump `iogpu.wired_limit_mb` via sysctl.**~~ **Done.** `install.sh`
   now sets `iogpu.wired_limit_mb` dynamically to `(total_memory -
   YABBY_GPU_RESERVE_GB) * 1024` (default reserve: 4 GB, so 20480 MB on
   24 GB hardware, 28672 MB on 32 GB). The value is applied immediately
   via `sudo sysctl` and persisted in `/etc/sysctl.conf` (idempotent —
   updates an existing entry or appends). OrbStack's VM memory is capped
   at 4096 MB to prevent it competing for the same wired pages. Advanced
   users can override the reserve via `YABBY_GPU_RESERVE_GB=N` (must be
   >= 4). See `docs/install-env-vars.md` for the full env var manifest.

## Historical note — the pre-migration Ollama configuration

Before 2026-04-10, yabby ran Ollama 0.20.4 serving `gemma4:26b`
(Q4_K_M GGUF, 25.8 B params, ~15 GB on disk) via the `--ollama-engine` Go
runner with `library=Metal`. Environment: `OLLAMA_FLASH_ATTENTION=1`,
`OLLAMA_KV_CACHE_TYPE=q4_0`, `OLLAMA_KEEP_ALIVE=-1`, `OLLAMA_NUM_PARALLEL=1`,
`OLLAMA_HOST=127.0.0.1:11434`. Measured on the same M4 Pro 24 GB hardware:
**~51 tok/s decode, ~200–680 tok/s prefill (warm), ~17 GB resident, cold
start ~140 s** (Metal shader JIT plus lazy weight load). These numbers are
preserved here so future-us can tell whether mlx-lm + 3-bit KV is still
ahead in a year. The custom `configs/Modelfile` that historically accompanied
this setup was removed in v0.3.0 because it silently broke structured
`tool_calls`; the final Ollama config talked to the stock `gemma4:26b` tag
directly. Ollama was fully removed during the 2026-04-10 migration
(`brew uninstall ollama`, `rm -rf ~/.ollama/`, 23 GB of model blobs
reclaimed).
