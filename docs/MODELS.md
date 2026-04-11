# Models, licensing, and how to swap

OpenDeclawed itself is MIT-licensed open-source code. The **default model
it ships with** — Gemma 4 26B-A4B from Google — is **not** MIT and is
**not** maintained by the OpenDeclawed project. This page exists to make
that distinction explicit, link to the upstream license terms, and
explain how to swap in a different model if Gemma's terms don't suit
your use case.

> **TL;DR.** OpenDeclawed configures, deploys, and runs models on your
> hardware. It does not redistribute model weights, host them, or
> negotiate any license on your behalf. **You** are the licensee of
> whatever model you choose to load. Read the model card. Read the
> license. Click "Accept" only if you agree.

---

## The default: Gemma 4 26B-A4B

The wizard's default selection is
[`mlx-community/gemma-4-26b-a4b-it-4bit`](https://huggingface.co/mlx-community/gemma-4-26b-a4b-it-4bit),
a community-quantized 4-bit MLX conversion of Google's Gemma 4 26B-A4B
instruction-tuned model.

### Why this model

- **Architecture fit.** Gemma 4 26B-A4B is a Mixture-of-Experts model
  with ~3.8 B parameters active per token despite the 26 B total weight
  count. This is the headline reason it runs on a 24 GB Mac at all:
  decode is fast because the active path is small, but the model's
  knowledge and tool-use capability come from the full expert pool.
- **Tool calling.** Gemma 4 ships native function-calling support that
  OpenClaw can drive via its standard tool-call channel. Earlier
  open-weight families (Llama 3.0, Mistral 7B etc.) needed custom
  Modelfile parsing or in-prompt schemas; Gemma 4 just works.
- **Quantization headroom.** Combined with TurboQuant 3-bit KV cache
  compression (the second load-bearing piece of the inference stack),
  the full 26B model + a ~21 k-token agent prompt fits inside the
  ~20 GB Metal wired-memory ceiling on a 24 GB M-series chip.
  Without that headroom, every other open-weight model in this
  capability class either doesn't fit or doesn't run fast enough to
  be useful.
- **Verified end-to-end.** This is the only model the dress-rehearsal
  flow exercises every iteration. We have measured baselines, skill
  benchmarks, and a known-good behaviour for it. See
  [`docs/performance.md`](performance.md) and
  [`tests/skill-bench/RECOMMENDATION-2026-04-10.md`](../tests/skill-bench/RECOMMENDATION-2026-04-10.md)
  for the receipts.

### License and terms of use

Gemma 4 is released by Google under the
[**Gemma Terms of Use**](https://ai.google.dev/gemma/terms),
governed by the
[**Gemma Prohibited Use Policy**](https://ai.google.dev/gemma/prohibited_use_policy).

These are **not** an OSI-approved open-source license. Notable
restrictions you should know about before deploying:

- You are responsible for the model's outputs and how you use them.
- The Prohibited Use Policy explicitly forbids using Gemma for, among
  other things, generating CSAM, weapons/biological/chemical/radiological
  threats, malware, mass-disinformation campaigns, large-scale targeted
  harassment, or unauthorized practice of regulated professions.
- Google may update the Prohibited Use Policy at any time, and continued
  use is bound to the updated policy.
- Google retains the right to terminate your access to the model
  weights' distribution channels (Hugging Face) for policy violations.
- Gemma is distributed "as is" with no warranty. You bear all risk.

**You — the operator running OpenDeclawed on your own hardware — are
the licensee.** OpenDeclawed does not redistribute the weights, does not
mediate the licensing relationship, and does not warrant Gemma's
behaviour. The Hugging Face download flow includes a click-through
acceptance step the first time the model is fetched. By installing
OpenDeclawed with the default model, you implicitly accept these terms.

If you are not comfortable with the Gemma Terms of Use, **do not use
the default model**. Pick a different one — see "Swapping models"
below.

### What we deliberately don't do for Gemma

OpenDeclawed's [`THANKS.md`](../THANKS.md) credits the open-source
projects we depend on. Google is **deliberately not credited there**.
The reasoning:

- Google doesn't need OpenDeclawed's marketing — they have a budget
  for that. Crediting big-tech AI labs in the same file as
  individual maintainers who run Tailscale or maintain `ripgrep` in
  their evenings is a category error.
- The whole point of OpenDeclawed is to give operators a path to run
  AI workloads **off** big-tech infrastructure. Treating the model
  weights as a load-bearing dependency we should evangelise would
  contradict that.
- We do, however, owe legal and operational transparency. That's
  what this page is for.

The licensing acknowledgement here satisfies the "you must inform
recipients of the license terms" obligation in the Gemma Terms of
Use without putting Google's name on a "Thanks" sticker.

---

## OpenClaw

The agent runtime that OpenDeclawed deploys is
[OpenClaw](https://github.com/openclaw/openclaw), maintained by the
project of the same name. OpenDeclawed does not modify, embed, or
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
exceeds OpenDeclawed's entire build infrastructure. We rely on them,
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
HF repo IDs. The default is Gemma 4; the alternatives we have
benchmarked but **do not certify as production-ready** are:

| Model | Weights | Wired RAM (TurboQuant) | License | Notes |
|-------|---------|------------------------|---------|-------|
| **`mlx-community/gemma-4-26b-a4b-it-4bit`** *(default)* | 15 GB | ~18.7 GB peak | [Gemma Terms of Use](https://ai.google.dev/gemma/terms) | Verified end-to-end. The only model the dress-rehearsal exercises. |
| `mlx-community/Qwen3-14B-4bit` | 8.3 GB | ~13 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-14B/blob/main/LICENSE) | Apache-2.0 fallback. ~4× slower decode in our skill-bench. Tool-calling format differs from Gemma 4 — expect some skill regressions. |
| `mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit` | 17.2 GB | ~21 GB peak | [Apache-2.0](https://huggingface.co/Qwen/Qwen3-30B-A3B-Instruct-2507/blob/main/LICENSE) | Apache-2.0. Similar MoE shape to Gemma 4. **OOMs on 24 GB unless you cap context at ~16 k tokens** — not currently a viable default until we can ship dynamic context-cap logic. |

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
   or edit `~/.opendeclawed/.env` directly:
   ```bash
   sed -i '' 's|^MLX_MODEL_ID=.*|MLX_MODEL_ID=mlx-community/your-model-here|' \
     ~/.opendeclawed/.env
   ```
4. **Restart mlx-vlm** so it picks up the new model:
   ```bash
   launchctl kickstart -k gui/$(id -u)/com.opendeclawed.mlx-vlm
   ```
   Watch the launchd log to confirm the new model loads:
   ```bash
   tail -f ~/Library/Logs/opendeclawed/mlx-vlm.out.log
   ```
5. **Validate end-to-end.** At minimum:
   - `bash scripts/health-check.sh` — should pass.
   - `docker exec opendeclawed-openclaw-gateway-1 node dist/index.js
     agent --agent assistant -m "Reply with STACK_OK" --timeout 900
     --json` — should return `STACK_OK`.
   - Run `tests/verify-schedule.sh` to confirm scheduled jobs still
     work with the new model's tool-call format.
   - Trigger each scheduled skill manually
     (`bash scripts/news-digest.sh` etc.) and check that none of
     them error out on the model's response format.

If any of those fail, you've discovered that the new model has a
tool-call quirk OpenClaw doesn't handle out of the box. Either
revert to Gemma 4 or write a model-specific tool parser shim.

### What you give up by swapping

- **Verified compatibility.** The dress-rehearsal flow only
  exercises Gemma 4. Anything else is at-your-own-risk.
- **Performance baselines.** [`docs/performance.md`](performance.md)
  numbers are Gemma-4-specific. You'll need to re-bench.
- **Tool-call reliability.** OpenClaw's parser was tuned against
  Gemma 4's exact output format. Other models may produce
  near-correct tool calls that fail to parse, leading to silent
  skill failures.
- **Welcome-post / blog title generation.** The
  `generate_welcome_post_body` and `generate_blog_title_tagline`
  helpers in `wizard.py` and `scripts/ghost-setup.sh` use prompts
  tuned for Gemma 4's voice. They may produce lower-quality output
  on other models — but they'll still produce *something*.

### What you do NOT give up

- **All other infrastructure.** Email, calendar, search, DNS,
  Tailscale, backups, the wizard, the security model, the branch
  workflow — every part of OpenDeclawed that isn't directly the
  model layer keeps working.
- **The right to swap back.** Switching is reversible. Edit the env
  var, kickstart the launchd job, you're back on Gemma 4.

---

## Why we don't ship multiple models by default

- **Disk space.** Each ~15 GB model in the HF cache is 15 GB you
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
| What's the default model? | `mlx-community/gemma-4-26b-a4b-it-4bit` |
| Is it open source? | No — Gemma Terms of Use, click-through acceptance |
| Can I use it commercially? | Read the Gemma Terms — there are restrictions |
| Where do the weights live? | Hugging Face cache at `~/.cache/huggingface/hub/models--mlx-community--gemma-4-26b-a4b-it-4bit/` |
| How do I swap to a different model? | See "How to swap" above |
| What models work with OpenClaw's tool calling? | Gemma 4 (verified), Qwen3 family (partial), most others (untested) |
| Where's the legal owner of the model relationship? | **You.** OpenDeclawed does not redistribute, host, or warrant the weights. |
