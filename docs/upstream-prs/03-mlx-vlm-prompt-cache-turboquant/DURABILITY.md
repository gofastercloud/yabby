# How these fixes survive a rebuild

This document exists because **the fixes for the tool-call-timeout
problem touched three different surfaces** and it's worth being
explicit about which file is the source of truth for each, so that a
clean install next week (or after the next `reset-local-state.sh` pass)
picks up everything automatically without anyone having to remember
which hot-patch to re-apply by hand.

## The five fixes in this cluster

Chronological, listed with the permanent home of each:

| # | Fix | Source of truth | Applied by |
|---|---|---|---|
| 1 | Blaizzy/mlx-vlm#995 runtime patch (prompt prefix cache, TTL, LRU, wiring through all four generation paths) | `docs/upstream-prs/03-mlx-vlm-prompt-cache-turboquant/pr995.diff` (vendored) | `scripts/apply-mlx-patches.sh::patch_mlx_vlm_prompt_cache` — via `patch -p1` with `--dry-run` precheck + idempotency marker |
| 2 | TurboQuant shape-check fix on top of PR #995 | Inline replacement in `scripts/apply-mlx-patches.sh::patch_mlx_vlm_prompt_cache` (step 2) | Same function, right after step 1 — idempotent via `LOCAL PATCH (OpenDeclawed, 2026-04-11): TurboQuant` marker string |
| 3 | Tightened `session.maintenance` (maxEntries 30, pruneAfter 48h, rotateBytes 1mb, maxDiskBytes 200mb) | `openclaw/openclaw.json` | `wizard.py::step_generate_configs` renders the template into `~/.opendeclawed/openclaw.json`; gateway reads it on boot |
| 4 | `agent-exec.sh` fresh-session-per-call default | `scripts/agent-exec.sh` | Every scheduled cron script calls `agent-exec.sh` directly; workspace-based skills that need the agent invoke it too |
| 5 | Port 80 allowed outbound from the gateway egress-firewall source | `configs/egress-firewall.sh` — iptables rule added to section 3 alongside the existing 11435 and 443 ACCEPTs | `opendeclawed-egress-firewall-1` container re-runs `sh /firewall.sh` every 60 s inside a while loop; on any reload or docker compose recreate it re-applies the iptables rules from the bind-mounted script |

### On fix #5 — why a firewall rule and not a skill override

The initial approach was a workspace-level weather skill override forcing
`https://wttr.in/...`, on the theory that the OpenClaw bundled skill's
plain `curl wttr.in/...` form was "wrong". That approach was wrong for
two reasons that became clear on review:

1. Every bundled skill that hits any HTTP-first service would need the
   same treatment. Weather today; something else on the next container
   image upgrade. That's an O(N) maintenance tax that grows with every
   upstream skill release.
2. The egress firewall's port-80 block was never a deliberate TLS
   enforcement decision — it was a side effect of "modern web is HTTPS
   so we didn't bother". The `searxng` source has had both 80 and 443
   open from day one. The `gateway` source was inconsistent with that
   posture, and the inconsistency was load-bearing only for maintenance
   pain, not for security.

The fix: add `ipt -s "$GW_IP" -p tcp --dport 80 -j ACCEPT` to section 3
of `configs/egress-firewall.sh`, in addition to the existing 11435 and
443 rules. The `opendeclawed-egress-firewall-1` container re-runs the
script every 60 seconds and picks up the change automatically on the
next sweep. No container restart required for future deploys.

Threat-model justification is in the inline comment of the config file:
deny-by-default is maintained, malicious-destination filtering happens
upstream via blocky and the `block_doh_resolver_ips` /
`block_direct_dns` rules on the same chain, port 443 is already open
to any destination so exfiltration capability is unchanged, and
passive eavesdropping on plaintext HTTP is not in the threat model.

Every single one is tracked in git, so `git pull && bash
scripts/reset-local-state.sh --execute --i-know-what-im-doing` followed
by the usual seed-restore + `install.sh` + `wizard.py --seed` flow
picks all five up automatically. Nothing depends on a hot-patch that
only exists on this specific machine's disk.

## What happens on the next `reset-local-state.sh` + rebuild

Walking through the sequence:

1. **Reset.** `scripts/reset-local-state.sh` nukes
   `~/.local/share/uv/tools/mlx-vlm` (the installed package with our
   patched copy of `generate.py` + `server.py`), `~/.opendeclawed/`
   (the rendered `openclaw.json` with the tightened session config
   and the live workspace weather skill override), all docker
   containers, all launchd state, and the session transcripts.

2. **`install.sh`.**
   - Reinstalls mlx-vlm from PyPI via `uv tool install mlx-vlm` (pristine, unpatched).
   - Runs `scripts/apply-mlx-patches.sh`, which:
     - Patches `mlx_lm.tool_parsers.gemma4` (bug #1, vendored as an
       inline heredoc patch in the script — the original upstream fix).
     - Patches `mlx_vlm.server` streaming tool-call suppression (bug
       #2, same inline pattern).
     - Calls `patch_mlx_vlm_prompt_cache`, which:
       - `patch -p1 < docs/upstream-prs/03-*/pr995.diff` to apply
         the vendored PR #995 diff to the freshly-installed
         `generate.py` and `server.py`.
       - Then runs the inline TurboQuant shape-check fix via
         `find/replace on the just-patched generate.py`.
   - All three mlx patches end up in the newly-installed package.
     `grep -l "LOCAL PATCH" ~/.local/share/uv/tools/mlx-vlm/lib/...`
     confirms each one landed.
   - `install.sh` then exec's into `wizard.py`.

3. **`wizard.py --seed ~/.opendeclawed/seed.json --force --local`.**
   - `step_generate_configs` reads the template at
     `openclaw/openclaw.json` (which includes our tightened
     `session.maintenance` block) and writes
     `~/.opendeclawed/openclaw.json` with all substitutions baked in.
   - Also writes `secrets.env`, `.env`, radicale config, auth-profiles
     etc. as before. The seed-file non-interactive path (added earlier
     in the dress-rehearsal arc) handles all the prompts.

4. **`install-launchd.sh` + `start.sh`.**
   - `start.sh` runs its workspace-seeding loop at the top, which
     copies every directory under `openclaw/skills/` into
     `~/.opendeclawed/workspace/skills/` with envsubst for the
     skill-level template variables. No weather override lives here
     anymore — the bundled OpenClaw weather skill works directly
     once the firewall rule below is in place.
   - `start.sh` brings up the gateway container which bind-mounts
     `~/.opendeclawed/` into `/home/node/.openclaw/`, including the
     freshly-rendered `openclaw.json` with the tighter session config.
   - `start.sh`'s `docker compose up -d` brings up the
     `opendeclawed-egress-firewall-1` container, which on start reads
     the bind-mounted `configs/egress-firewall.sh` (now with the
     port-80 ACCEPT rule for the gateway source) and installs the
     iptables rules. The 60-second refresh loop then keeps them
     alive across any subsequent iptables flush.

5. **First agent call.**
   - `scripts/agent-exec.sh "hello"` now uses its new default: a
     random `+1-555-019-NNNN` E.164 number passed to the CLI's `-t`
     flag, forcing a fresh session key per call. The
     `agent:assistant:main` session never gets written to unless
     the caller explicitly passes `--reuse-session`.
   - The prompt cache warms on this first call (we pay the cold
     prefill cost, ~90–120 s at 21k tokens). Subsequent calls inside
     the same session complete in 5–10 s thanks to PR #995 + our
     TurboQuant shape-fix.
   - Every cron job also inherits the fresh-session default because
     it calls `agent-exec.sh` as its entry point.

## Things that are NOT hot-patched anywhere and will NOT survive a rebuild

These are deliberately out of scope for this cluster — noting them
here so no-one panics when they notice the state is gone:

- **The `/tmp/od-seed.json` capture file** used during dress-rehearsal
  flows. It's ephemeral, lives outside the repo, and gets scrubbed at
  the end of each rehearsal. If you're running the rebuild next week,
  regenerate it from scratch following `docs/dress-rehearsal.md`
  Step 1.
- **The `~/.opendeclawed/agents/assistant/sessions/sessions.json.before-main-reset`**
  backup I created while diagnosing the session bloat. One-time
  recovery artefact; the reset script's `~/.opendeclawed/` nuke
  will remove it.
- **The hot-patched `~/.opendeclawed/openclaw.json`** in this exact
  running container. The reset script deletes it; the wizard
  regenerates it from the updated template on the next install. The
  session-maintenance tightening I made here is only durable because
  it's also in `openclaw/openclaw.json` (the template), which the
  wizard will substitute on every render.
- **The workspace-level weather override at
  `~/.opendeclawed/workspace/skills/weather/SKILL.md`** in this
  running install. `start.sh`'s workspace-seeding loop rewrites it
  from `openclaw/skills/weather/SKILL.md` on every run, so the source
  of truth is the committed repo file.

## Retirement plan — when to pull the patches

**Watch upstream PR state on every `scripts/update.sh` run.**
`check_upstream_mlx_prs()` (commit `63753b6`) polls the three
PRs via `gh pr view` and fires a warning when any of them merges:

| PR | Fixes | What to retire when merged |
|---|---|---|
| [`ml-explore/mlx-lm#1142`](https://github.com/ml-explore/mlx-lm/pull/1142) | Bug #1 (gemma4 parser empty-match) | Drop `patch_mlx_lm_gemma4` from `scripts/apply-mlx-patches.sh` |
| [`Blaizzy/mlx-vlm#974`](https://github.com/Blaizzy/mlx-vlm/pull/974) | Bug #2 (streaming tool-call leak) | Drop `patch_mlx_vlm_server` from `scripts/apply-mlx-patches.sh` |
| [`Blaizzy/mlx-vlm#995`](https://github.com/Blaizzy/mlx-vlm/pull/995) + a TurboQuant fix (either filed separately or folded into #995 via our upstream comment) | Prompt prefix caching + TurboQuant shape-fix | Drop `patch_mlx_vlm_prompt_cache` from `scripts/apply-mlx-patches.sh` AND remove this whole `docs/upstream-prs/03-*/` directory |

The `session.maintenance` tuning, the `agent-exec.sh` fresh-session
default, and the weather-skill HTTPS override are **permanent** — they
don't depend on upstream fixes. They stay regardless of which mlx-vlm
version we pin.

## Upstream feedback trail

| Fix | Upstream link |
|---|---|
| Bug #1 PR (filed by us) | https://github.com/ml-explore/mlx-lm/pull/1142 |
| Bug #2 supportive comment | https://github.com/Blaizzy/mlx-vlm/pull/974#issuecomment-4226524416 |
| PR #995 +1 with measured results + TurboQuant bug report | https://github.com/Blaizzy/mlx-vlm/pull/995#issuecomment-4228263066 |

The PR #995 comment contains the exact `~6-line` TurboQuant fix in
a code block so `@eloe` can drop it straight into the PR without
needing to read this repo — the upstream path is self-contained.
