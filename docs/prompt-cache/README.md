# Prompt-prefix caching via `prompt_cache_key`

**Status:** RESOLVED. mlx-lm has native prompt prefix caching (LRU,
byte-budget). The previous mlx-vlm backend required a third-party
fork to get prompt caching; the migration to mlx-lm eliminates this
entire research thread.

## Background

Every agent turn prefills the ~21 k-token system prompt (SOUL + AGENTS + HEARTBEAT + TOOLS + tool definitions). Under the previous mlx-vlm backend, this cost **~95 s prefill per turn** (Gemma 4 measurement), which dominated end-to-end latency.

mlx-lm.server includes built-in prompt prefix caching with LRU
eviction and a configurable byte budget. Warm turns benefit from
cached KV state for the system-prompt prefix, dropping prefill to
near-zero on follow-up turns with the same prefix. This is the
*single biggest* latency win from the mlx-vlm → mlx-lm migration.

## Historical context (mlx-vlm era)

The research below is preserved for historical context. None of it
applies to the current mlx-lm backend.

### Previous blockers (no longer relevant)

### Previous upstream research (mlx-vlm era, no longer relevant)

### Fork: `eloe/mlx-vlm` branch `feature/combined-bastion`

- URL: https://github.com/eloe/mlx-vlm/tree/feature/combined-bastion
- Based on: `mlx_vlm.version.__version__ = "0.4.4"` (same major line as our current install — not a downgrade)
- License: MIT (inherited from upstream Blaizzy/mlx-vlm)
- Maintainer: Eric Loes (`eloe`, GitHub id 163129), single contributor, repo created 2026-04-05
- Last commit on branch: `eacb558` 2026-04-08 ("fix: address Copilot review round 3")
- server.py size: 2350 lines (vs upstream 1496) — significant divergence, much of it is the TurboQuant KV quant path and the session-routed prompt cache
- Grep-verified: 8 references to `prompt_cache_key` in `mlx_vlm/server.py`, including:
  - Module-level dict `_prompt_cache_states` with LRU eviction (`maxsize=64`)
  - `get_or_create_prompt_cache_state(model, cache_key)` helper
  - Four call sites (one per generation path: chat completions stream + non-stream, responses stream + non-stream)
  - Pydantic `ConfigDict(extra="allow")` on the request models, so the key is accepted via `getattr(request, "prompt_cache_key", None)`

### Gateway: OpenClaw issue #61671

- URL: https://github.com/openclaw/openclaw/issues/61671
- **Status: OPEN**, filed by the same `eloe` user, 0 comments, no linked PR as of 2026-04-10
- Proposes a one-line fix adding `&& input.promptCache !== true` to the strip condition so per-provider opt-in works
- Ships a concrete workaround: direct `sed` of the built artefact

The workaround targets this exact line in `/app/dist/provider-attribution-BlkKDy6k.js` (the `BlkKDy6k` bundle hash is per-release and WILL change on every OpenClaw upgrade):

```js
shouldStripResponsesPromptCache: api !== void 0 && OPENAI_RESPONSES_APIS.has(api) && policy.usesExplicitProxyLikeEndpoint,
```

Rewrite to unconditional `false` (simplest), or add the `input.promptCache !== true` opt-in guard if we want a reversible switch.

### Applying it (draft path, SUPERSEDED by mlx-lm migration)

See `switch-fork.sh` for the intended invocation. The steps are:

1. **Replace the upstream `mlx-vlm` uv tool install with the fork**, pinned to a specific commit:
   `uv tool install --reinstall "git+https://github.com/eloe/mlx-vlm.git@eacb558"`
2. **Re-run `scripts/apply-mlx-patches.sh`** — BUT: the existing snippets in that script were written against upstream 0.4.4 server.py. The fork has its own gemma4 handling and its own streaming-path rewrites (see commit `fix: normalize Responses API tool format for Jinja chat templates`), so our existing snippet-based patches will almost certainly fail the "expected pre-patch snippet not found" guard. That's a FEATURE — the script will warn and skip, alerting us to audit whether the fork already fixes the same bugs.
3. **Bind-mount a patched `provider-attribution-*.js` into the OpenClaw gateway container.** The image is SHA-pinned and `read_only: true`, so in-container edits are impossible. The only supported path is a `docker-compose.override.yml` that mounts a host copy of the patched file over `/app/dist/provider-attribution-<hash>.js`.
4. **Restart mlx-vlm (`launchctl kickstart -k gui/$UID/com.yabby.mlx-vlm`) and the gateway (`docker compose restart openclaw-gateway`).**
5. **Run `verify-prompt-cache.sh`** to prove the second warm turn prefills at least 5× faster than the first. If it doesn't, roll back — something in the fork-vs-gateway wiring is mis-routing the key.

### Projected impact (historical)

Per issue #61671 (different hardware / different model: M4 Max / Qwen3.5-35B-A3B):

- Cold turn: 12.2 s (14 k prompt)
- Warm turn: 3.1 s (**3.9×**)

On our box (M4 Pro 24 GB / Qwen3.5 9B / 21 k prompt) the pre-fill is ~95 s. If the cache hit works as advertised, warm turns should drop to somewhere in the 5-15 s range — a **~6-19× speedup on turn latency**, depending on how much of that 95 s is the prefill itself vs other per-turn fixed cost.

### Risks (historical, no longer applicable)

1. **Single-maintainer fork, <1 week old, 0 stars.** Supply-chain exposure. The 14-day-age-gate policy in our dep workflow would block this outright. Mitigation: pin to a specific commit SHA, audit the diff against upstream before install.
2. **The fork diverges significantly from upstream 0.4.4 (~850 additional lines in server.py alone).** TurboQuant, SessionIndex, anchor prefix logic, vision feature LRU — all extra surface we don't need, all additional maintenance burden.
3. **Our existing `apply-mlx-patches.sh` is version-coupled to upstream 0.4.4.** Switching to the fork invalidates both patches; we need to re-audit whether the fork has equivalent fixes for:
   - `mlx-lm` gemma4 parser `ValueError("No function provided.")` crash
   - `mlx-vlm` server.py streaming-path tool-call-start suppression
4. **Gateway patch target is the bundle-hashed filename (`provider-attribution-BlkKDy6k.js`).** Every OpenClaw image upgrade changes the hash, so the bind-mount `target:` path is version-specific. The `scripts/install-launchd.sh` re-pinning dance will need a parallel "re-pin gateway patches" step.
5. **Gateway issue #61671 is still open with 0 comments, no label, no assignee.** No signal on whether upstream plans to accept it. If it sits open for months, we are carrying a permanent fork-patch over a SHA-pinned gateway bundle.
6. **The `install.sh` line `uv tool install "mlx-vlm==0.9.0"` is already broken** — upstream Blaizzy/mlx-vlm maximum is v0.4.4. Someone has been installing the wrong pin; the fact that it hasn't failed means uv is silently resolving to the actual latest (0.4.4). **That's a separate bug to file, out of scope here.**

### Files in this directory (historical)

| File | Purpose |
|---|---|
| `README.md` | This file |
| `TODO.md` | Research log + blockers + next-session checklist |
| `switch-fork.sh` | Draft (not verified, not idempotent-tested) script to swap in the fork and apply gateway patches |
| `gateway-patch.sh` | Draft script to produce a patched `provider-attribution-*.js` for bind-mounting |
| `verify-prompt-cache.sh` | Draft harness: warm turn 1, warm turn 2, assert 5× speedup |
