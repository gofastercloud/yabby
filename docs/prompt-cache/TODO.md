# Team I TODO — prompt_cache_key research

## Status
**partial** — fork verified, gateway issue verified, workaround identified, artefacts drafted. NOT installed, NOT applied. Clear next-session path.

## Research summary

Spent ~25 min on research. Both the fork AND the gateway blocker are real and well-defined:

- **Fork located and verified:** `https://github.com/eloe/mlx-vlm` branch `feature/combined-bastion`, HEAD `eacb558` (2026-04-08). 8 grep hits for `prompt_cache_key` in `mlx_vlm/server.py` across four generation paths (chat-completions stream + non-stream, responses stream + non-stream). Module-level `_prompt_cache_states` dict with LRU eviction and bounded `maxsize=64`. Pydantic models use `ConfigDict(extra="allow")`, so the key flows through via `getattr(request, "prompt_cache_key", None)`. Based on upstream 0.4.4 — same major line as our current install, not a downgrade.

- **Gateway issue real and open:** `https://github.com/openclaw/openclaw/issues/61671` — "feat: allow prompt cache key forwarding for custom/local OpenAI-compatible providers". Filed by `eloe`, 0 comments, no PR attached, no label, no assignee. Ships a one-line fix (`&& input.promptCache !== true`) and a concrete `sed` workaround.

- **Workaround target confirmed on live container:** Line 321 of `/app/dist/provider-attribution-BlkKDy6k.js` inside `opendeclawed-openclaw-gateway-1` matches the issue's quoted source exactly. The bundle hash (`BlkKDy6k`) is version-specific and will change on OpenClaw upgrades.

- **Install.sh has a latent bug:** It pins `uv tool install "mlx-vlm==0.9.0"` but upstream Blaizzy/mlx-vlm's latest release is v0.4.4. The actual install on this machine is 0.4.4 — uv is silently resolving to the real latest. Not in scope for this team, but should be filed.

## Fork candidates evaluated

### eloe/mlx-vlm @ feature/combined-bastion  [SELECTED]
- Has `prompt_cache_key`? **YES**
- Evidence:
  - `gh api repos/eloe/mlx-vlm/git/trees/feature%2Fcombined-bastion` confirms `mlx_vlm/server.py` exists (86 KB, 2350 lines)
  - Downloaded and grepped the file: 8 `prompt_cache_key` references at lines 233, 290, 295, 301, 1452, 1693, 1886, 2016
  - Line 245: `_prompt_cache_states: dict[str, PromptCacheState] = {}`
  - Line 341: `model_config = ConfigDict(extra="allow")` on the request model — this is what lets the unknown field through pydantic validation
- License: MIT (inherited)
- Maintainership: single contributor (Eric Loes, `eloe`), repo created 2026-04-05, last commit 2026-04-08 (2 days old at time of research), 0 stars, 0 forks
- Version basis: `mlx_vlm/version.py` = `"0.4.4"` — matches what's actually installed on this machine (the `0.9.0` pin in install.sh is wrong)
- Verdict: **only viable candidate.** High supply-chain risk (single dev, brand new repo), high divergence from upstream (~850 extra lines in server.py), but is the only fork that actually exposes `prompt_cache_key` on the HTTP server

### helgklaizar/turboquant_mlx
- Has `prompt_cache_key`? **did not exist / not findable**
- Evidence: `gh api repos/helgklaizar/turboquant_mlx` → not checked directly; WebSearch for "turboquant_mlx prompt_cache" returned no hits pointing at a standalone repo. The TurboQuant work appears to live INSIDE `eloe/mlx-vlm` (commits reference `TurboQuant-compatible prefix reuse` and `TurboQuantMSEState`). It's likely the original briefing confused the turboquant *feature* with a separate *repo*.
- Verdict: red herring, collapsed into `eloe/mlx-vlm`

### Blaizzy/mlx-vlm upstream
- Has `prompt_cache_key`? **NO**
- Evidence: The installed upstream 0.4.4 `server.py` at `~/.local/share/uv/tools/mlx-vlm/lib/python3.13/site-packages/mlx_vlm/server.py` has **zero** matches for `prompt_cache_key` (only our local `LOCAL PATCH` marker from `apply-mlx-patches.sh` at line 1136, which is for a different concern — streaming tool-call suppression). Releases page confirms latest is v0.4.4.
- Verdict: upstream does not support this yet. Issue #344 in Blaizzy/mlx-vlm tracks "persistent prompt cache" but is unrelated to per-session key routing.

### ml-explore/mlx-lm / mlx-examples
- Has `prompt_cache_key` on HTTP server? **NO** (file-based `cache_prompt` only)
- Verdict: doesn't serve our VLM path

## Openclaw gateway side

### Issue #61671
- Status: **OPEN**
- URL: https://github.com/openclaw/openclaw/issues/61671
- Author: eloe (same author as the fork)
- Filed against: OpenClaw 2026.4.2
- Comments: 0, no label, no assignee, no linked PR
- Ships a one-line patch suggestion plus a ready-to-run `sed` workaround
- Current resolution: none. Upstream has not engaged.

### Workaround mechanics on our box
- Target file inside container: `/app/dist/provider-attribution-BlkKDy6k.js`, line 321
- Current line: `shouldStripResponsesPromptCache: api !== void 0 && OPENAI_RESPONSES_APIS.has(api) && policy.usesExplicitProxyLikeEndpoint,`
- Simplest rewrite: replace the predicate with `false,`
- The container is `read_only: true` with a SHA256-pinned image, so any in-container sed is rejected. Only supported patch mechanism: bind-mount a patched copy of the file over the in-container path via `docker-compose.override.yml`:

```yaml
services:
  openclaw-gateway:
    volumes:
      - ~/.opendeclawed/patches/provider-attribution-BlkKDy6k.js:/app/dist/provider-attribution-BlkKDy6k.js:ro
```

The bundle hash (`BlkKDy6k`) will change on every OpenClaw image upgrade, so this override file has to be re-materialised whenever `install-launchd.sh` re-pins the image digest. That's exactly the same pattern as the existing SHA re-pinning, just extended to the gateway patch layer.

### Alternative: provider-config opt-in (did not find one)
- Investigated `/app/docs/concepts/model-providers.md` inside the container. It exhaustively lists provider-plugin hooks (`normalizeTransport`, `prepareExtraParams`, `wrapStreamFn`, etc.) but **none of them expose a way to inject `prompt_cache_key` bypass**. The stripping happens in `provider-attribution`, which runs BEFORE any plugin hook gets a say.
- Verdict: no config-level knob. The bundle patch is the only path until #61671 merges.

## What I produced (in this worktree only — NOT touching live files)

- `docs/prompt-cache/README.md` — full writeup of the lever, the fork, the gateway dependency, risks
- `docs/prompt-cache/TODO.md` — this file
- `docs/prompt-cache/switch-fork.sh` — **draft**, NOT executable until the next-session checklist is cleared
- `docs/prompt-cache/gateway-patch.sh` — **draft** script to produce the patched `provider-attribution-*.js`
- `docs/prompt-cache/verify-prompt-cache.sh` — **draft** verification harness

Research artefacts in `/tmp`:
- `/tmp/eloe_server.py` — 2350-line server.py from `eloe/mlx-vlm@feature/combined-bastion` (kept for diff work next session)

## What I did NOT do

- Did NOT run `uv tool install` against the fork
- Did NOT edit `scripts/apply-mlx-patches.sh`
- Did NOT edit `install.sh`, `scripts/start.sh`, `scripts/install-launchd.sh`
- Did NOT create `docker-compose.override.yml`
- Did NOT touch `openclaw/openclaw.json` or the live `~/.opendeclawed/` config
- Did NOT restart mlx-vlm or the gateway
- Did NOT mark M2 as resolved in `tests/skill-bench/RECOMMENDATION-2026-04-10.md` — that document actually has no M2 item; the list is 1-6 (upstream patches, snapshot patches, tools.allow [resolved], needle test, kickstart cadence, timeout tuning). Prompt-prefix caching is not currently tracked there. The next session can either **add** it as item 7 "Prompt-prefix caching via eloe/mlx-vlm fork" once implemented, or file it as a standalone doc.

## Next-session checklist (concrete, ordered)

1. **Audit the fork's diff against upstream 0.4.4 for supply-chain safety:**
   ```bash
   git clone --branch feature/combined-bastion https://github.com/eloe/mlx-vlm.git /tmp/eloe-mlx-vlm
   cd /tmp/eloe-mlx-vlm && git diff v0.4.4..HEAD -- mlx_vlm/server.py | wc -l
   git log --oneline v0.4.4..HEAD
   ```
   Look specifically for: network calls, subprocess calls, filesystem writes outside `~/.cache`, `eval`/`exec`. Anything suspicious = stop and reconsider.

2. **Confirm the fork fixes (or preserves) the two bugs our `apply-mlx-patches.sh` currently patches:**
   - `mlx_lm/tool_parsers/gemma4.py` — does the fork's `mlx-lm` dep still raise `ValueError("No function provided.")` on empty tool-call matches? If the fork bumps `mlx-lm` too, it might already be fixed upstream.
   - `mlx_vlm/server.py` streaming — does the fork already suppress content deltas after `tool_call_start`? The 2026-04-07 commit `debug: log tool call detection in streaming responses` suggests yes, but confirm by grepping `/tmp/eloe_server.py` for `tool_call_start` and comparing semantics to the OpenDeclawed patch.
   - If the fork fixes both, our `apply-mlx-patches.sh` can be turned into a no-op on fork installs (detect via version or a fork marker).

3. **Pin a specific fork commit and install into a SCRATCH uv tool location** (NOT overwriting the live one):
   ```bash
   UV_TOOL_DIR=/tmp/mlx-vlm-fork-scratch \
     uv tool install --reinstall "git+https://github.com/eloe/mlx-vlm.git@eacb558"
   ```
   Verify the installed `mlx_vlm/server.py` contains the `prompt_cache_key` wiring.

4. **Dry-run serve the fork on a spare port (11436, NOT 11435)** with a tiny model (e.g. `gemma-3-1b-it-4bit`) to confirm it boots and accepts `prompt_cache_key` without 422-ing. Keep the live mlx-vlm on 11435 untouched throughout.

5. **Materialise the gateway patch as a standalone file** and verify a `docker-compose.override.yml` bind-mount can cleanly overlay it without breaking the existing container. Use a temporary `openclaw-gateway-test` service name if possible to avoid restarting the live one.

6. **Write `verify-prompt-cache.sh`** properly:
   - Two consecutive `/responses` requests with identical system prompts and the same `prompt_cache_key="test-1"`
   - Capture per-request `x-response-time` or derive prefill time from the streaming `usage` object
   - Assert `turn2_prefill < turn1_prefill / 5`
   - Also assert `input_tokens_details.cached_tokens > 0` in turn 2 (the fork exposes this per the issue description)

7. **Only THEN** promote the fork switch to the live install, update `scripts/apply-mlx-patches.sh` to skip its now-obsolete snippets on fork installs, and add a note to `tests/skill-bench/RECOMMENDATION-2026-04-10.md` "Open follow-ups" section.

8. **File openclaw issue #61671 subscription** so we get notified if the upstream PR lands — at which point the gateway patch becomes a configuration opt-in (`promptCache: true` in `openclaw.json`) and we can drop the bundle override.

## Risks (call out before acting)

- **eloe/mlx-vlm is ~5 days old at time of research, single contributor, 0 external reviewers.** Our own `feedback_supply_chain.md` policy is a 14-day age gate on new deps. This fork fails that gate. Either (a) wait another ~10 days and recheck, (b) pin-and-vendor into our own fork so we control re-pinning, or (c) accept the risk for the latency gain — which is NOT something I should decide unilaterally. **Surface this decision to the operator.**
- **Gateway bundle patch is version-coupled.** Every OpenClaw image SHA bump will change the bundle hash filename. The override-file lifecycle needs to be wired into `scripts/install-launchd.sh`'s re-pinning step, or it'll silently stop applying on the next upgrade.
- **`install.sh` currently says `uv tool install "mlx-vlm==0.9.0"` which is a nonexistent version.** uv is silently installing 0.4.4 instead. Any switch-fork script has to fix this line too, or the next clean install will be inconsistent with what's running.
- **Gateway issue #61671 has been open <1 day with zero engagement.** Non-trivial chance it sits unmerged for weeks/months, which means the bundle patch is not a short-term tax — it's a permanent maintenance burden until either OpenClaw merges the feature or we stop caring about the latency.

## Summary recommendation

Do NOT install the fork in its current state without operator sign-off. The latency win is real (projected ~6-19× on turn latency on our 21 k-token prefills) but the supply-chain exposure (5-day-old single-dev fork) and the gateway-patch maintenance burden (bundle-hash-coupled) are both significant. The right call is either to wait 10+ days for the fork to mature and re-evaluate, or to vendor it into our own GitHub org so we own the re-pinning cadence.

Ship this TODO, surface the trade-off to the operator, and let them decide whether to pull the trigger or defer.
