# MLX migration: Gemma 4 26B-A4B via mlx-vlm + TurboQuant

**Date:** 2026-04-10
**Hardware:** M4 Pro Mac Mini, 24 GB unified RAM
**Inference target:** `mlx_vlm.server` 0.9.0 on port 11435 with `--kv-bits 3 --kv-quant-scheme turboquant`
**Previous baseline:** Ollama 0.20.4 + `gemma4:26b` (Q4_K_M, q4_0 KV cache, ~17 GB resident)

## TL;DR

**Shipped: Gemma 4 26B-A4B** (`mlx-community/gemma-4-26b-a4b-it-4bit`) via `mlx_vlm.server` 0.9.0
with TurboQuant KV cache compression. Gateway integration working end-to-end —
a full agent turn (`Run 'echo MIGRATION_OK' via exec`) executes cleanly through
OpenClaw → mlx-vlm → Gemma 4 → tool call → exec → follow-up → final text in
**87 seconds** with **7/8 skill-bench tasks passing** through the gateway.

The critical finding that unlocked this: `mlx_lm.server` in v0.31.2 does **not**
expose `--kv-bits` / `--kv-quant-scheme` flags, but its sibling `mlx_vlm.server`
0.9.0 **does** — with TurboQuant, which is the only KV cache compression scheme
that keeps the model under the 24 GB memory ceiling while we run a 36k-token
agent prompt. Without TurboQuant, Gemma 4's fp16 KV at 21k+ tokens OOMs Metal
before prefill completes. With it, peak RAM is ~18.7 GB and the stack fits.

## The models considered and rejected

Three models were researched in depth before testing:

- **Gemma 4 26B-A4B** — MoE, 3.8B active params, shipped (see below).
- **Qwen3-30B-A3B-Instruct-2507** — fast, Apache 2.0, but 17.2 GB weights + fp16
  KV cache OOM'd the server at ~22k prefill tokens on our production agent
  prompt. Ruled out: cannot survive a real turn on this hardware without
  raising `iogpu.wired_limit_mb` and/or capping context below our floor.
- **Qwen3-14B** — Apache 2.0, stable parser, survived long-context test but
  significantly slower than Gemma 4 (~4× decode). Kept as a fallback candidate
  during debugging; not needed in the final config.

All three were benched via a direct-to-mlx bench harness
(`scripts/mlx-bench.sh`) before gateway integration. Gemma 4 won every
short-prompt latency comparison and matched Qwen3 on long-context survival
once TurboQuant was in place.

## Empirical results

### Direct-to-mlx-vlm bench (no gateway)

Warmup call against Gemma 4 via curl after `--kv-bits 3 --kv-quant-scheme turboquant`:

```
peak_memory: 18.68 GB
prompt_tps:  220.4 tok/s     (prefill, warm)
generation_tps: 76.0 tok/s  (decode, warm)
cold load:   ~8 seconds to /v1/models ready
```

Compared to the previous Ollama Metal baseline (~51 tok/s decode, ~200-680
tok/s prefill): mlx-vlm is **~1.5× faster decode and ~1× prefill** on this
exact model + quant. The bigger wins are operational:

- Cold start: ~8 s vs Ollama's ~140 s (mlx-vlm eagerly loads; Ollama lazy-loads
  with Metal shader JIT)
- Peak RAM: 18.68 GB vs Ollama's ~17 GB (similar, but mlx-vlm's is wired GPU
  memory — no swap fallback)

Single-tool smoke test (verbatim):

```json
{
  "finish_reason": "stop",
  "message": {
    "content": "",
    "tool_calls": [{
      "function": {
        "name": "exec",
        "arguments": "{\"command\": \"echo hello\"}"
      }
    }]
  }
}
```

Perfect structured tool-call output. The mlx-vlm gemma4 parser handles the
`<|tool_call>call:…<tool_call|>` markup correctly.

### Gateway-routed bench (through OpenClaw)

`scripts/skill-bench.sh --model "mlx-lm/mlx-community/gemma-4-26b-a4b-it-4bit" --label gemma4-gateway-mlxvlm`:

| Task | Result | Duration |
|---|---|---:|
| `ping` | ✅ PASS | 77.4 s |
| `exec-date` | ✅ PASS | 166.2 s |
| `exec-arith` | ✅ PASS | 123.2 s |
| `fs-list-skills` | ❌ FAIL (config mismatch) | — |
| `tool-self-aware-exec` | ✅ PASS | 112.0 s |
| `skill-self-aware-email` | ✅ PASS | 124.4 s |
| `search-web-trivial` | ✅ PASS | 179.9 s |
| `long-context-recall` | ✅ PASS | 129.6 s |
| **Pass rate** | **7/8** | |

The `fs-list-skills` failure is because the current `tools.allow` config was
trimmed to `group:runtime` to keep prompt size under the Metal wired-mem
ceiling. Restoring `group:fs` would make that pass too but at the cost of
pushing the prompt past ~20k tokens (bigger KV footprint, slower prefill).

Per-turn latencies are dominated by prefill time — ~40s per 21k tokens plus
generation. This is significantly slower per-turn than Ollama+Gemma 4 was
(the Ollama bench's warm tasks ran 0.7-30 s) but also sends a *much* larger
system prompt. On identical short prompts (my direct curl tests earlier),
mlx-vlm is clearly faster than Ollama. The gateway overhead + prompt size is
the dominant cost, not the model backend.

## How the final configuration is wired up

### Live deployed state (as of commit)

- **mlx-vlm.server 0.9.0** running via `uv tool install mlx-vlm` on
  `127.0.0.1:11435` with flags:
  ```
  --model mlx-community/gemma-4-26b-a4b-it-4bit
  --host 127.0.0.1 --port 11435
  --kv-bits 3 --kv-quant-scheme turboquant
  ```
- **OpenClaw gateway** `~/.opendeclawed/openclaw.json`:
  - `models.providers.mlx-lm` added with `baseUrl: http://host.docker.internal:11435/v1`,
    `api: openai-completions`, `auth: api-key`, single model id
    `mlx-community/gemma-4-26b-a4b-it-4bit`.
  - `agents.defaults.model` set to `mlx-lm/mlx-community/gemma-4-26b-a4b-it-4bit`.
  - `agents.defaults.llm.idleTimeoutSeconds: 0` (disabled — slow first-token
    during long prefill was firing the default 300 s idle check unreliably).
  - `agents.defaults.timeoutSeconds: 900`.
  - **`agents.defaults.compaction`**: `maxHistoryShare: 0.3`, `keepRecentTokens:
    4000`, `reserveTokens: 8000` — this is the fix for session history
    accumulation (see below).
- **Egress firewall** rule added for port 11435 on the gateway container's
  egress (the original config only allowed 11434 for Ollama).
- **Auth profile** at `~/.opendeclawed/agents/assistant/agent/auth-profiles.json`:
  ```json
  {
    "version": 1,
    "profiles": {
      "mlx-lm:default": {
        "type": "api_key",
        "provider": "mlx-lm",
        "key": "not-needed-by-mlx-lm-server"
      }
    }
  }
  ```
  The gateway enforces auth for any provider name except `ollama`; mlx-lm.server
  itself ignores the key but the gateway refuses to route without a profile.

### Local mlx-{lm,vlm} patches required

Two upstream bugs had to be patched locally. **Both need to be re-applied on
any fresh install** until upstream fixes land.

1. **`mlx_lm/tool_parsers/gemma4.py` — `parse_tool_call` raises on empty match**

   Upstream raises `ValueError("No function provided.")` when the regex finds
   no `call:name{...}` pattern. The exception propagates out of the HTTP
   handler, dropping the connection. Patched to return `[]` instead, and to
   catch `ValueError`/`JSONDecodeError` on individual matches.

2. **`mlx_vlm/server.py` streaming path leaks raw tool-call markup**

   Upstream streams `<|tool_call>call:…<tool_call|>` text deltas to the client
   AND then emits structured `tool_calls` in the final chunk. OpenAI-compatible
   clients accumulate the deltas into `content`, end up with both raw markup
   and parsed calls, and trust the raw content. Patched to detect the
   `tool_call_start` marker mid-stream and suppress further content deltas,
   so the stream's accumulated content is clean.

Both patches are in-place edits under `~/.local/share/uv/tools/mlx-vlm/…`
and `~/.local/share/uv/tools/mlx-lm/…`. A follow-up task is to snapshot them
as `.patch` files in `configs/mlx-patches/` and have `install.sh` apply them
idempotently after `uv tool install`.

### Session-history accumulation fix

During the migration I found the gateway was feeding **55k-token prompts** from
an accumulated `~/.opendeclawed/agents/assistant/sessions/<sessionId>.jsonl`
file that had grown to 565 KB / 1249 lines over the dogfood install. Every turn
appended, nothing pruned. The compaction config above (`maxHistoryShare: 0.3`,
`keepRecentTokens: 4000`) makes the gateway auto-compact history that exceeds
30% of the context budget, keeping the most recent 4k tokens verbatim. The
pre-migration dogfood session is archived at
`~/.opendeclawed/session-archive/dogfood-2026-04-10.jsonl` for reference.

This is a silent footgun on any long-running OpenClaw install and not just an
mlx-vlm issue. Anyone running the stack for more than a day will eventually hit
it. Worth documenting in `CLAUDE.md` "Key Design Decisions".

## Things that went into the dustbin

- **Qwen3 downloads** — Qwen3-14B (8 GB) and Qwen3-30B-A3B-Instruct-2507 (17 GB)
  were downloaded and benched during the research phase. Deleted from
  `~/.cache/huggingface/hub/` as part of the cutover. The bench results for
  both are still in `tests/skill-bench/` for reference.
- **Ollama itself** — `brew uninstall ollama` + `rm -rf ~/.ollama/`. 23 GB of
  model blobs reclaimed. Also autoremoved the now-unused `mlx` and `mlx-c`
  homebrew formulae (mlx-lm bundles its own mlx via pip, so this is fine).
- **`scripts/ollama-tune-brew.sh`** — obsolete once ollama is gone. Removed in
  the cutover commit.

## Open follow-ups

1. **Upstream the mlx-lm and mlx-vlm patches.** Both are small and targeted.
   The gemma4.py one in particular is a no-brainer fix (don't raise on empty
   match). The streaming-path one in mlx-vlm is more invasive but correct.
2. **Snapshot the local patches as `.patch` files in the repo** with an
   idempotent apply script, so a clean install reproduces the working state.
3. ~~**Decide on `tools.allow`.**~~ **Resolved 2026-04-10.** Audit done; the
   template `openclaw/openclaw.json` now ships
   `["group:runtime", "group:fs", "web_search", "web_fetch"]`. The 55k-token
   prompt that motivated the `group:runtime`-only panic was 30k+ of
   accumulated session history (now bounded by the compaction config), not
   tool-def inlining — per-group tool-def cost is ~1-3k tokens each. With
   TurboQuant + 18.7 GB peak at 21k tokens, we have ~9-11k tokens of
   headroom before the wired-memory ceiling, so all of runtime+fs+web fit
   with margin. `group:sessions` is dropped (no multi-session workflows in
   this solo deploy) and `x_search` is dropped (no Twitter API key, no
   dependent skill) — saving ~2-4k tokens and cutting the blast radius.
   Capability regained: fs_read (research, email-prioritize),
   fs_write/edit/apply_patch (post-blog, rss-summarize), web_search
   (news-digest, research, check-advisories), web_fetch (research article
   bodies). Full reasoning + per-group token math is in the commit-style
   comment in `openclaw/openclaw.json` above `tools.allow`.
4. **Add the long-context needle test as a recurring regression** in the
   skill-bench task list — the 21k-token gateway prompts we're already running
   cover this in practice, but a dedicated test lets us watch for degradation.
5. **Daily `launchctl kickstart -k` for mlx-vlm** — the mlx-lm research agent
   flagged memory-leak PRs in recent mlx-lm releases; worth a nightly restart
   until we characterise leak behaviour post-cutover.
6. **Gateway HTTP-client timeout tuning.** We set `idleTimeoutSeconds: 0` to
   bypass a 60 s HTTP client timeout that fires during long prefills. A cleaner
   fix is a provider-level timeout knob; file an openclaw issue or a PR.

## Files produced by this session

- **`scripts/mlx-bench.sh`** — direct-to-mlx bench harness, bypasses the
  gateway. Used for the model selection phase.
- **`scripts/skill-bench.sh`** — gateway-routed bench harness (from the
  previous session). Both now work with mlx-vlm.
- **`tests/skill-bench-tasks.json`** — task definitions, refined to credit
  tool-call emission (not just tool-result text).
- **`tests/skill-bench/results-gemma4-gateway-mlxvlm-20260410-210936.json`** —
  final gateway-routed bench results against Gemma 4 + mlx-vlm + TurboQuant.
- **`tests/skill-bench/mlx-results-*.json`** — direct-to-mlx results from the
  three-way comparison (Gemma 4, Qwen3-14B, Qwen3-30B-A3B-2507).
- **`tests/skill-bench/RECOMMENDATION-2026-04-10.md`** — this document.
