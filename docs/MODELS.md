# Models, licensing, and how to swap

yabby itself is MIT-licensed open-source code. The **default models**
it ships with — Qwen3-8B and Qwen3.5-9B from the Qwen team (Alibaba)
— are both released under **Apache-2.0**, so there is no click-through
acceptance step. This page documents the dual-model architecture, the
licensing landscape, and how to swap in different models.

> **TL;DR.** yabby configures, deploys, and runs models on your
> hardware. It does not redistribute model weights, host them, or
> negotiate any license on your behalf. **You** are the licensee of
> whatever models you choose to load. Read the model cards. Read the
> licenses.

---

## Dual-model architecture

yabby runs two `mlx_lm.server` instances simultaneously, each
dedicated to a different workload:

| Role | Model | HuggingFace ID | Port | Weights | Purpose |
|---|---|---|---|---|---|
| **Tool model** | Qwen3-8B | `mlx-community/Qwen3-8B-4bit` | 11435 | 4.3 GB | Agent cron turns, tool calling (86% accuracy) |
| **Reasoning model** | Qwen3.5-9B | `mlx-community/Qwen3.5-9B-4bit` | 11436 | 5.6 GB | Blog, digest, wiki, research generation |

Total: ~10 GB weights loaded simultaneously, leaving ~10 GB for KV
caches + system overhead on 24 GB hardware.

### Why two models instead of one

- **Tool-call accuracy divergence.** Qwen3-8B scores 86% on our
  skill-bench tool-call suite vs Qwen3.5-9B's 60%. The 8B model is
  better at knowing when NOT to call tools — critical for agent cron
  turns where a spurious tool call breaks the pipeline.
- **Generation quality divergence.** Qwen3.5-9B produces
  substantially better long-form prose (blog posts, news digests,
  wiki articles). The 9B model's MoE architecture gives it more
  capacity for coherent multi-paragraph output.
- **No swap latency.** Both models are always loaded and warm.
  Single-model architectures that swap between roles pay a cold-load
  penalty (~8 s) on every role transition.
- **Both fit in 24 GB.** With 3-bit KV cache quantization, both
  models loaded simultaneously leave ~10 GB for KV caches — enough
  for 65k+ context on either model.

### Backend: mlx-lm (not mlx-vlm)

The inference backend is `mlx_lm.server` from
[mlx-lm](https://github.com/ml-explore/mlx-lm), not `mlx_vlm.server`.
mlx-lm was chosen because:

- **Better tool-call parsers.** 12 built-in parsers including glm47
  and qwen3_coder, vs mlx-vlm's more limited set.
- **Native prompt prefix caching.** LRU, byte-budget-based. No
  external patch needed (the previous mlx-vlm setup required vendoring
  [Blaizzy/mlx-vlm#995](https://github.com/Blaizzy/mlx-vlm/pull/995)).
- **Concurrent decode + prompt batching.** Better throughput when
  both servers are active simultaneously.
- **Smaller dependency footprint.** Drops the torchvision dependency
  (was only needed for VLM processor support on mlx-vlm).

One local patch is carried: `--kv-bits` CLI flag for
`mlx_lm.server` (~30 lines, exposes the existing library KV
quantization to the server CLI). Applied idempotently by
`scripts/apply-mlx-patches.sh`.

### `enable_thinking: false` required

Qwen3.5-9B defaults to chain-of-thought output; the chat template arg
`enable_thinking: false` suppresses it so tool calls come through
cleanly. Qwen3-8B also supports this flag but does not default to
thinking mode.

---

## Licenses

Both models are released by the Qwen team (Alibaba) under
[**Apache-2.0**](https://huggingface.co/Qwen/Qwen3-8B/blob/main/LICENSE).

This is an OSI-approved open-source license with no use restrictions
beyond the standard Apache-2.0 terms. No click-through, no prohibited
use policy, no vendor lock-in.

### Historical note: Gemma 4 26B-A4B

The original default (v0.4.0 through v0.7.x) was Google's Gemma 4
26B-A4B (`mlx-community/gemma-4-26b-a4b-it-4bit`). It was replaced
because:

- 15.2 GB weights left only ~5 GB for KV cache, capping usable
  context at ~49k tokens.
- Tool-call reliability was 33% on skill-bench.
- The Gemma Terms of Use are not an open-source license.

The intermediate default (single Qwen3.5-9B) was replaced with the
dual-model architecture because Qwen3.5-9B only scored 60% on tool
calls — acceptable for generation, but not for agent cron turns where
reliability matters.

Historical Gemma baselines are preserved in
`tests/skill-bench/RECOMMENDATION-2026-04-10.md` and the raw
bench result files alongside it.

---

## OpenClaw

The agent runtime that yabby deploys is
[OpenClaw](https://github.com/openclaw/openclaw), maintained by the
project of the same name. yabby does not modify, embed, or
redistribute the OpenClaw source — we ship Docker Compose
configuration that pulls the upstream `ghcr.io/openclaw/openclaw`
image at a SHA256-pinned digest.

### License

OpenClaw's source is published under the upstream project's chosen
license — see <https://github.com/openclaw/openclaw> for the canonical
LICENSE file. As a downstream operator running an unmodified upstream
container image, your obligations are limited to those of normal
container runtime usage: you do not need to redistribute the OpenClaw
source unless you also redistribute a modified copy of the binary.

The same "deliberate non-thanks" reasoning applies — OpenClaw is
maintained by a large commercial AI lab whose marketing budget
exceeds yabby's entire build infrastructure. We rely on them,
we acknowledge them legally here, but we do not credit them in
[`THANKS.md`](../THANKS.md) alongside individual open-source
maintainers.

### Minimum safe version

The CLAUDE.md security invariant pins the minimum version at
**v2026.2.26** (CVE-2026-32922, CVSS 9.9 — see
[`SECURITY.md`](../SECURITY.md) for the full advisory). The default
image digest in `docker-compose.yml` is at or above this version.
The `scripts/update.sh` weekly job re-pins to the current upstream
release after a 14-day age gate.

---

## Swapping models

The wizard's `step_mlx_model` (step 3) shows a table of candidate
HF repo IDs. The defaults are Qwen3-8B (tool) and Qwen3.5-9B
(reasoning); the alternatives we have benchmarked but **do not
certify as production-ready** are:

| Model | Role | Weights | Wired RAM (3-bit KV) | License | Notes |
|-------|------|---------|----------------------|---------|-------|
| **`mlx-community/Qwen3-8B-4bit`** *(default tool)* | tool | 4.3 GB | low peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-8B/blob/main/LICENSE) | 86% tool-call score. |
| **`mlx-community/Qwen3.5-9B-4bit`** *(default reason)* | reason | 5.6 GB | low peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3.5-9B/blob/main/LICENSE) | Best long-form generation. 60% tool-call score. |
| `mlx-community/gemma-4-26b-a4b-it-4bit` | either | 15 GB | ~18.7 GB peak | [Gemma Terms of Use](https://ai.google.dev/gemma/terms) | Previous default. 33% tool-call score. Too large for dual-model. Not open source. |
| `mlx-community/Qwen3-14B-4bit` | either | 8.3 GB | ~13 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-14B/blob/main/LICENSE) | Apache-2.0 fallback. ~4x slower decode. |
| `mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit` | either | 17.2 GB | ~21 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-30B-A3B-Instruct-2507/blob/main/LICENSE) | **OOMs on 24 GB unless you cap context at ~16k tokens.** Too large for dual-model. |

### How to swap

1. **Pick a candidate model.** It must be:
   - An MLX-compatible quantized checkpoint (the `mlx-community/`
     namespace on Hugging Face is the easiest source).
   - Small enough to fit your hardware *with 3-bit KV cache
     quantization*. For dual-model: both weights + both KV caches
     must fit under the wired-memory ceiling (~20 GB on 24 GB
     hardware). For single-model fallback: weights + KV + ~4 GB
     scratch must fit.
   - Capable of native function-calling (for the tool model role).
     Models without it require a custom OpenClaw skill driver.
2. **Read the license.** Check both the model card and the linked
   LICENSE file. Some "open" models have non-commercial restrictions,
   distillation prohibitions, or carve-outs you might not expect.
3. **Update the wizard model selection** when running `wizard.py`,
   or edit `~/.yabby/.env` directly:
   ```bash
   # Tool model
   sed -i '' 's|^MLX_TOOL_MODEL_ID=.*|MLX_TOOL_MODEL_ID=mlx-community/your-tool-model|' \
     ~/.yabby/.env
   # Reasoning model
   sed -i '' 's|^MLX_REASON_MODEL_ID=.*|MLX_REASON_MODEL_ID=mlx-community/your-reason-model|' \
     ~/.yabby/.env
   ```
4. **Restart the mlx-lm servers** so they pick up the new models:
   ```bash
   launchctl kickstart -k gui/$(id -u)/com.yabby.mlx-lm-tool
   launchctl kickstart -k gui/$(id -u)/com.yabby.mlx-lm-reason
   ```
   Watch the launchd logs to confirm the new models load:
   ```bash
   tail -f ~/Library/Logs/yabby/mlx-lm-tool.out.log
   tail -f ~/Library/Logs/yabby/mlx-lm-reason.out.log
   ```
5. **Validate end-to-end.** At minimum:
   - `bash scripts/health-check.sh` — should pass.
   - `docker exec yabby-openclaw-gateway-1 node dist/index.js
     agent --agent assistant -m "Reply with STACK_OK" --timeout 900
     --json` — should return `STACK_OK`.
   - Run `tests/verify-schedule.sh` to confirm scheduled jobs still
     work with the new model's tool-call format.
   - Trigger each scheduled skill manually
     (`bash scripts/news-digest.sh` etc.) and check that none of
     them error out on the model's response format.

If any of those fail, you've discovered that the new model has a
tool-call quirk OpenClaw doesn't handle out of the box. Either
revert to the defaults or write a model-specific tool parser shim.

### What you give up by swapping

- **Verified compatibility.** The dress-rehearsal flow only
  exercises the default dual-model pair. Anything else is
  at-your-own-risk.
- **Performance baselines.** [`docs/performance.md`](performance.md)
  numbers are model-specific. You'll need to re-bench.
- **Tool-call reliability.** OpenClaw's parser was tuned against
  Qwen3-8B's output format. Other models may produce near-correct
  tool calls that fail to parse, leading to silent skill failures.
- **Welcome-post / blog title generation.** The
  `generate_welcome_post_body` and `generate_blog_title_tagline`
  helpers in `wizard.py` and `scripts/ghost-setup.sh` use prompts
  tuned for Qwen3.5-9B. They may produce lower-quality output
  on other models — but they'll still produce *something*.

### What you do NOT give up

- **All other infrastructure.** Email, calendar, search, DNS,
  Tailscale, backups, the wizard, the security model, the branch
  workflow — every part of yabby that isn't directly the
  model layer keeps working.
- **The right to swap back.** Switching is reversible. Edit the env
  vars, kickstart the launchd jobs, you're back on the defaults.

---

## Quick reference

| Question | Answer |
|---|---|
| What are the default models? | `mlx-community/Qwen3-8B-4bit` (tool) + `mlx-community/Qwen3.5-9B-4bit` (reasoning) |
| Are they open source? | Yes — both Apache-2.0 |
| Can I use them commercially? | Yes — Apache-2.0 has no commercial restrictions |
| Where do the weights live? | HF cache at `~/.cache/huggingface/hub/models--mlx-community--Qwen3-8B-4bit/` and `~/.cache/huggingface/hub/models--mlx-community--Qwen3.5-9B-4bit/` |
| How do I swap to different models? | See "How to swap" above |
| Which port is which? | 11435 = tool model (Qwen3-8B), 11436 = reasoning model (Qwen3.5-9B) |
| What models work with OpenClaw's tool calling? | Qwen3-8B (verified, 86%), Qwen3.5-9B (verified, 60%), Gemma 4 (previous default, 33%), most others (untested) |
| Where's the legal owner of the model relationship? | **You.** yabby does not redistribute, host, or warrant the weights. |
