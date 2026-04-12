# Models, licensing, and how to swap

yabby itself is MIT-licensed open-source code. The **default model
it ships with** — Qwen3.5 9B from the Qwen team (Alibaba) — is
released under **Apache-2.0**, so there is no click-through acceptance
step. This page documents the default model choice, the licensing
landscape, and how to swap in a different model.

> **TL;DR.** yabby configures, deploys, and runs models on your
> hardware. It does not redistribute model weights, host them, or
> negotiate any license on your behalf. **You** are the licensee of
> whatever model you choose to load. Read the model card. Read the
> license.

---

## The default: Qwen3.5 9B

The wizard's default selection is
[`mlx-community/Qwen3.5-9B-4bit`](https://huggingface.co/mlx-community/Qwen3.5-9B-4bit),
a community-quantized 4-bit MLX conversion of Alibaba's Qwen3.5 9B
model.

### Why this model (and why we switched from Gemma 4 26B-A4B)

- **Weight size vs KV headroom.** Qwen3.5 9B's 4-bit weights are
  ~5.6 GB vs Gemma 4's ~15.2 GB. That frees ~9.6 GB of wired memory
  for KV cache, pushing the effective context ceiling from ~49k tokens
  to 65k+ tokens on the same 24 GB hardware.
- **Tool calling.** Qwen3.5 9B scores 75% on our skill-bench tool-call
  suite vs Gemma 4's 33%. Native function-calling support works with
  OpenClaw's standard tool-call channel out of the box.
- **MoE architecture.** Like Gemma 4, Qwen3.5 9B uses a
  Mixture-of-Experts architecture — decode is fast because the active
  parameter path is small.
- **Apache-2.0 license.** No click-through acceptance, no Prohibited
  Use Policy, no vendor-revocable distribution rights. A genuine
  open-source license.
- **Same inference stack.** TurboQuant 3-bit KV compression, same
  mlx_vlm.server, same `--kv-bits 3 --kv-quant-scheme turboquant`
  flags. Drop-in replacement.
- **`enable_thinking: false` required.** Qwen3.5 defaults to
  chain-of-thought output; the chat template arg `enable_thinking:
  false` suppresses it so tool calls come through cleanly.

### License

Qwen3.5 9B is released by the Qwen team (Alibaba) under
[**Apache-2.0**](https://huggingface.co/Qwen/Qwen3.5-9B/blob/main/LICENSE).

This is an OSI-approved open-source license with no use restrictions
beyond the standard Apache-2.0 terms. No click-through, no prohibited
use policy, no vendor lock-in.

### Historical note: Gemma 4 26B-A4B

The previous default (v0.4.0 through v0.7.x) was Google's Gemma 4
26B-A4B (`mlx-community/gemma-4-26b-a4b-it-4bit`). It was replaced
because:

- 15.2 GB weights left only ~5 GB for KV cache, capping usable
  context at ~49k tokens.
- Tool-call reliability was 33% on skill-bench (vs 75% for Qwen3.5).
- The Gemma Terms of Use are not an open-source license.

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
HF repo IDs. The default is Qwen3.5 9B; the alternatives we have
benchmarked but **do not certify as production-ready** are:

| Model | Weights | Wired RAM (TurboQuant) | License | Notes |
|-------|---------|------------------------|---------|-------|
| **`mlx-community/Qwen3.5-9B-4bit`** *(default)* | 5.6 GB | lower peak than Gemma 4 | [Apache-2.0](https://huggingface.co/Qwen/Qwen3.5-9B/blob/main/LICENSE) | Verified end-to-end. 75% tool-call score. 65k+ context ceiling. |
| `mlx-community/gemma-4-26b-a4b-it-4bit` | 15 GB | ~18.7 GB peak | [Gemma Terms of Use](https://ai.google.dev/gemma/terms) | Previous default. 33% tool-call score. ~49k context ceiling. Not open source. |
| `mlx-community/Qwen3-14B-4bit` | 8.3 GB | ~13 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-14B/blob/main/LICENSE) | Apache-2.0 fallback. ~4× slower decode in our skill-bench. Tool-calling format differs — expect some skill regressions. |
| `mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit` | 17.2 GB | ~21 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-30B-A3B-Instruct-2507/blob/main/LICENSE) | Apache-2.0. Similar MoE shape. **OOMs on 24 GB unless you cap context at ~16 k tokens** — not currently a viable default until we can ship dynamic context-cap logic. |

### How to swap

1. **Pick a candidate model.** It must be:
   - An MLX-compatible quantized checkpoint (the `mlx-community/`
     namespace on Hugging Face is the easiest source).
   - Small enough to fit your hardware *with TurboQuant 3-bit KV*.
     A rough rule of thumb: weights + (active params × 0.6) +
     (context_tokens × num_kv_heads × 3 bits / 8) should leave
     ~4 GB of headroom for activations. The wired-memory ceiling
     on a 24 GB Mac is about 20 GB (`sysctl iogpu.wired_limit_mb`).
   - Capable of native function-calling. Models without it require
     a custom OpenClaw skill driver and a lot of hand-holding.
2. **Read the license.** Check both the model card and the linked
   LICENSE file. Some "open" models have non-commercial restrictions,
   distillation prohibitions, or carve-outs you might not expect.
3. **Update the wizard model selection** when running `wizard.py`,
   or edit `~/.yabby/.env` directly:
   ```bash
   sed -i '' 's|^MLX_MODEL_ID=.*|MLX_MODEL_ID=mlx-community/your-model-here|' \
     ~/.yabby/.env
   ```
4. **Restart mlx-vlm** so it picks up the new model:
   ```bash
   launchctl kickstart -k gui/$(id -u)/com.yabby.mlx-vlm
   ```
   Watch the launchd log to confirm the new model loads:
   ```bash
   tail -f ~/Library/Logs/yabby/mlx-vlm.out.log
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
revert to Qwen3.5 9B or write a model-specific tool parser shim.

### What you give up by swapping

- **Verified compatibility.** The dress-rehearsal flow only
  exercises Qwen3.5 9B. Anything else is at-your-own-risk.
- **Performance baselines.** [`docs/performance.md`](performance.md)
  numbers are model-specific. You'll need to re-bench.
- **Tool-call reliability.** OpenClaw's parser was tuned against
  Qwen3.5 9B's output format. Other models may produce
  near-correct tool calls that fail to parse, leading to silent
  skill failures.
- **Welcome-post / blog title generation.** The
  `generate_welcome_post_body` and `generate_blog_title_tagline`
  helpers in `wizard.py` and `scripts/ghost-setup.sh` use prompts
  tuned for Qwen3.5 9B. They may produce lower-quality output
  on other models — but they'll still produce *something*.

### What you do NOT give up

- **All other infrastructure.** Email, calendar, search, DNS,
  Tailscale, backups, the wizard, the security model, the branch
  workflow — every part of yabby that isn't directly the
  model layer keeps working.
- **The right to swap back.** Switching is reversible. Edit the env
  var, kickstart the launchd job, you're back on Qwen3.5 9B.

---

## Why we don't ship multiple models by default

- **Disk space.** Each model in the HF cache is disk space you
  can't use for backups or restic snapshots.
- **Test surface.** Every additional model is another set of
  skill-bench results to maintain and another tool-parser quirk to
  catch in regression testing.
- **Cognitive load.** "Which model is the agent on right now?" is
  a question we'd rather not have to answer in support tickets.

If you have a compelling case for adding a second tested model to
the project's defaults, open an issue. Be ready to provide
skill-bench results equivalent to
[`tests/skill-bench/`](../tests/skill-bench/).

---

## Quick reference

| Question | Answer |
|---|---|
| What's the default model? | `mlx-community/Qwen3.5-9B-4bit` |
| Is it open source? | Yes — Apache-2.0 |
| Can I use it commercially? | Yes — Apache-2.0 has no commercial restrictions |
| Where do the weights live? | Hugging Face cache at `~/.cache/huggingface/hub/models--mlx-community--Qwen3.5-9B-4bit/` |
| How do I swap to a different model? | See "How to swap" above |
| What models work with OpenClaw's tool calling? | Qwen3.5 9B (verified), Gemma 4 (previous default, 33% tool-call score), most others (untested) |
| Where's the legal owner of the model relationship? | **You.** yabby does not redistribute, host, or warrant the weights. |
