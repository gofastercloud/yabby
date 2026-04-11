# Dress-Rehearsal Rebuild Runbook

A repeatable "clean install" simulation you can run on a live Mini without
re-typing any credentials or touching upstream service registrations. Used
to validate the fresh-install path before a real deployment, surface bugs
that only appear on a clean system, and confirm the recovery flow works
end-to-end.

## When to run this

- **Before a real fresh deployment.** This runbook is how the v0.4.0
  install path was validated. Running it twice in a row with a clean exit
  is a hard gate for shipping a new minor version.
- **After a big refactor** of any of: `scripts/wizard.py`,
  `scripts/start.sh`, `scripts/install-launchd.sh`, `docker-compose.yml`,
  `configs/radicale-config`, the skill scripts under `openclaw/skills/`,
  or any of the scheduled `*.sh` scripts in `scripts/`.
- **When diagnosing drift** between a working install and what the
  codebase says should be installed.

## What it simulates vs. what it doesn't

**Simulated:**
- Empty `~/.opendeclawed/` (secrets.env, .env, config, radicale data, workspace, logs, all runtime state)
- No Docker containers, images, volumes, or networks for this project
- No `com.opendeclawed.*` launchd agents
- No mlx-vlm install (`uv tool uninstall mlx-vlm` → reinstall)
- No local mlx patches applied (re-applied by `apply-mlx-patches.sh`)

**NOT simulated (preserved to avoid re-auth flows the user can't complete remotely):**
- Tailscale authentication (the Mini stays in the tailnet)
- Cloudflare tunnel registration (the token stays valid)
- Resend domain verification (DNS stays as-is)
- Homebrew installs
- The `uv` binary
- The ~15 GB Gemma 4 HuggingFace model cache at `~/.cache/huggingface/hub/models--mlx-community--gemma-4-26b-a4b-it-4bit` (preserving saves ~8 min of re-download per run and tests nothing new; pass `--nuke-hf-cache` to the reset script for a truly-fresh simulation)

If you want a **full** clean-machine test, reinstall macOS from scratch
on a spare Mini — that's the only way to test `install.sh`'s Homebrew /
macOS Security / FileVault preflights.

## Prerequisites

1. You have a working stack (it's OK if some bits are drifted — the
   reset starts from whatever state exists).
2. The repo is on `main` with no uncommitted changes. The rehearsal
   will itself generate commits for any fix-forward work; you want a
   clean starting point.
3. You're on the Mini itself, or SSH'd in. The rehearsal flow uses
   `wizard.py --local` so no separate admin MacBook is required.
4. **You understand that every existing secret in `~/.opendeclawed/secrets.env` will be nuked and then restored from a seed file you create in step 1.** If that seed is wrong, the rebuilt stack will use wrong secrets. Re-read the seed before proceeding.

## Step 1 — Capture the seed file

The seed file is a JSON document containing every external credential
and configuration value the wizard needs, plus `null` placeholders for
locally-generated secrets. The safe way to build one is to let the
wizard tell you what it wants via `configs/seed.example.json`, then
fill in your real values.

```bash
# Ensure ~/.opendeclawed/ exists
mkdir -p ~/.opendeclawed

# Start from the template
cp configs/seed.example.json ~/.opendeclawed/seed.json
chmod 600 ~/.opendeclawed/seed.json

# Edit with your real credentials — never commit this file
$EDITOR ~/.opendeclawed/seed.json
```

If you already have a working install and want to capture its current
state into a seed file, use this snippet (reads the installed
`secrets.env` and `.env` without tracing, writes only to disk, prints
counts only):

```bash
uv run python3 <<'PYEOF'
import json, pathlib

def parse_env(p):
    d = {}
    p = pathlib.Path(p)
    if not p.exists(): return d
    for line in p.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#') or '=' not in line:
            continue
        k, _, v = line.partition('=')
        d[k.strip()] = v.strip().strip("'").strip('"')
    return d

se = parse_env(pathlib.Path.home() / '.opendeclawed/secrets.env')
env = parse_env(pathlib.Path.home() / '.opendeclawed/.env')
cfg = parse_env(pathlib.Path.home() / '.opendeclawed/config')

seed = {
    'version': 1,
    'config': {
        'DOMAIN':          env.get('DOMAIN')          or se.get('DOMAIN', ''),
        'OWNER_EMAIL':     env.get('OWNER_EMAIL')     or se.get('OWNER_EMAIL', ''),
        'ASSISTANT_EMAIL': env.get('ASSISTANT_EMAIL') or se.get('ASSISTANT_EMAIL', ''),
        'AGENT_NAME':      env.get('AGENT_NAME')      or se.get('AGENT_NAME', 'assistant'),
        'MLX_MODEL_ID':    env.get('MLX_MODEL_ID')    or 'mlx-community/gemma-4-26b-a4b-it-4bit',
        'BACKUP_DEST':     cfg.get('BACKUP_DEST')     or env.get('BACKUP_DEST') or None,
    },
    'external_required': {k: se.get(k, '') for k in (
        'RESEND_API_KEY', 'CLOUDFLARE_TOKEN', 'CLOUDFLARE_TUNNEL_TOKEN',
        'TAILSCALE_API_KEY', 'TELEGRAM_BOT_TOKEN', 'TELEGRAM_USER_ID')},
    'external_optional': {k: (se.get(k) or None) for k in (
        'ICAL_ICLOUD', 'ICAL_GOOGLE', 'ICAL_M365', 'GHOST_URL')},
    'internal_generated': {k: None for k in (
        'OPENCLAW_GATEWAY_TOKEN', 'SEARXNG_SECRET', 'RADICALE_PASSWORD',
        'RADICALE_HEALTH_PASSWORD', 'RESTIC_PASSWORD', 'GHOST_ADMIN_API_KEY')},
}

missing = [k for k, v in seed['external_required'].items() if not v]
missing += [k for k, v in seed['config'].items() if not v and k != 'BACKUP_DEST']
if missing:
    raise SystemExit(f'ERROR: missing required fields: {missing}')

# Write to /tmp so it survives the reset. Restore to ~/.opendeclawed/ after.
out = pathlib.Path('/tmp/od-seed.json')
out.write_text(json.dumps(seed, indent=2))
out.chmod(0o600)
print(f'wrote {out} ({out.stat().st_size} bytes)')
print(f'config keys: {sorted(k for k,v in seed["config"].items() if v)}')
print(f'required populated: {len([k for k,v in seed["external_required"].items() if v])}/{len(seed["external_required"])}')
print(f'optional populated: {len([k for k,v in seed["external_optional"].items() if v])}/{len(seed["external_optional"])}')
print(f'internal_generated: 0/{len(seed["internal_generated"])} (will be generated)')
PYEOF
```

**Security note:** this script reads `secrets.env` into Python memory
and writes the values to `/tmp/od-seed.json` (mode 0600). It never
prints a value to stdout — only counts and key names. **Never run
`bash -x` on a script that sources `secrets.env`** — it will dump
every credential to the trace output.

Validate the seed against the wizard's parser before touching anything:

```bash
uv run scripts/wizard.py --seed /tmp/od-seed.json --dry-run
```

The dry-run prints a summary panel showing which fields are set,
skipped, or will be generated. Zero residual validation errors → the
seed is structurally valid.

## Step 2 — Dry-run the reset

```bash
bash scripts/reset-local-state.sh --dry-run
```

Read the output carefully. It lists every path, container, image, and
launchd agent that would be deleted, plus estimated bytes freed. If
anything in the list looks wrong (an unrelated Docker image, a
user-created file you wanted to keep), edit `scripts/reset-local-state.sh`
to preserve it before proceeding.

## Step 3 — Execute the reset

```bash
bash scripts/reset-local-state.sh --execute --i-know-what-im-doing
```

The second flag is a safety gate — the reset will refuse to run
`--execute` alone. Takes ~30 s on a typical install; writes a log to
`/tmp/opendeclawed-reset-<timestamp>.log`.

After the reset, verify:

```bash
ls ~/.opendeclawed/                          # empty
docker ps -a                                 # no opendeclawed-* containers
launchctl list | grep opendeclawed           # no entries
which mlx_vlm.server                         # not on PATH
```

## Step 4 — Restore the seed

```bash
mkdir -p ~/.opendeclawed
install -m 0600 /tmp/od-seed.json ~/.opendeclawed/seed.json
```

`install` (the BSD/Coreutils tool, not `install.sh`) is used instead of
`cp -f` so the mode bits are set atomically with the copy.

## Step 5 — Reinstall mlx-vlm + apply patches

```bash
uv tool install mlx-vlm
bash scripts/apply-mlx-patches.sh
```

This is what `install.sh` would do on a fresh Mac. We're skipping the
rest of `install.sh` because it's designed for the admin-MacBook →
Mini SSH flow and has interactive prompts for the Mini hostname.

Re-apply-mlx-patches.sh is idempotent and writes LOCAL PATCH markers into
the installed `mlx_lm/tool_parsers/gemma4.py` and
`mlx_vlm/server.py`. Confirm both are present:

```bash
grep -l "LOCAL PATCH (OpenDeclawed" \
  ~/.local/share/uv/tools/mlx-vlm/lib/python*/site-packages/mlx_lm/tool_parsers/gemma4.py \
  ~/.local/share/uv/tools/mlx-vlm/lib/python*/site-packages/mlx_vlm/server.py
```

## Step 6 — Run the wizard non-interactively

```bash
uv run scripts/wizard.py \
  --seed ~/.opendeclawed/seed.json \
  --force \
  --local
```

- `--seed`: drives every step from the JSON
- `--force`: removes any existing `wizard-state.json` so the run starts fresh
- `--local`: makes `remote_*` helpers execute as local `bash -c` subprocesses instead of SSHing to the Mini

Expected final line:

```
Non-interactive setup complete: 22/22 steps, 5 generated secrets, 3 skipped optional fields.
```

Any step number < 22 is a bug to file. Search the wizard output for
`start.sh exited with code 1` or `Gateway container ... not running` —
both indicate step 15 didn't bring the stack up cleanly, which in turn
means step 21 skipped cron registration.

## Step 7 — Verify the stack

```bash
docker ps --format '{{.Names}}\t{{.Status}}' | sort
```

Expected: 8 containers (blocky, cloudflared, dozzle, egress-firewall,
ghost, openclaw-gateway, radicale, searxng), all `Up` and (where
applicable) `healthy`.

End-to-end agent turn:

```bash
docker exec opendeclawed-openclaw-gateway-1 \
  node dist/index.js agent --agent assistant \
    -m "Reply with STACK_OK" --timeout 900 --json \
  | uv run python3 -c "import json,sys; d=json.load(sys.stdin); print([p.get('text') for p in d.get('result',{}).get('payloads',[])])"
```

Expected: `['STACK_OK']`. Takes ~60 s on a cold prefill.

Cron canary:

```bash
bash tests/verify-schedule.sh
```

Expected: all 6 cron jobs pass + Telegram canary delivered.

Outbound email:

```bash
echo "dress-rehearsal outbound test" \
  | docker exec -i opendeclawed-openclaw-gateway-1 \
    bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh \
      "Rehearsal $(date -Iseconds)"
```

Expected: `ok id=<uuid> to=<owner_email> subject=...`

Scheduled-skill runs (each takes ~60-90 s):

```bash
bash scripts/email-prioritize.sh    # triages ~/.opendeclawed/inbox/new/
bash scripts/check-advisories.sh    # fast, no LLM
bash scripts/rss-summarize.sh       # LLM summary → email
bash scripts/news-digest.sh         # LLM digest → telegram
```

Each should exit 0 and produce user-visible output (Telegram message
or email).

## Step 8 — Commit any fix-forward work

If the rebuild surfaced bugs, fix them one at a time in the codebase,
commit each fix individually with a `fix(scope): what, why` message,
then repeat from Step 2 (reset + rebuild). Do **not** ship any fix
that was only tested in-place — every fix must survive a full clean
rebuild.

## Step 9 — The second pass

Run Steps 2-7 again from scratch, using the same seed file. If the
second pass completes with zero manual intervention and all Step 7
checks green, the rehearsal is done and the rebuild path is confirmed
repeatable.

If the second pass surfaces a new bug, fix it and go for a third pass.

## Troubleshooting

### Tool calls always "fail" with no error detail

Most common cause: **session-history bloat driving cold prefill past
the ~21k-token safe ceiling on this hardware**, which OOMs Metal
mid-prefill and surfaces to the user as a meaningless
`⚠️ 📖 Read: from X failed` (or similar for other tools) with no
details.

Diagnosis:

```bash
# How big is the main session's JSONL transcript?
ls -lh ~/.opendeclawed/agents/assistant/sessions/*.jsonl
wc -l  ~/.opendeclawed/agents/assistant/sessions/*.jsonl

# mlx-vlm err log — look for Metal OOM during cold prefill
grep -E "Insufficient Memory|METAL.*Command buffer" \
  ~/Library/Logs/opendeclawed/mlx-vlm.err.log | tail -5
```

If you see >100 lines in any session JSONL AND `Insufficient Memory`
in the mlx-vlm err log, that's this bug. Fix:

```bash
# Drop the bloated session, let the gateway recreate it
uv run python3 -c "
import json, pathlib
sj = pathlib.Path.home() / '.opendeclawed/agents/assistant/sessions/sessions.json'
d = json.loads(sj.read_text())
d.pop('agent:assistant:main', None)
sj.write_text(json.dumps(d, indent=0))
"
mv ~/.opendeclawed/agents/assistant/sessions/$(\
    uv run python3 -c "
import json, pathlib
d = json.loads((pathlib.Path.home() / '.opendeclawed/agents/assistant/sessions/sessions.json.before-main-reset').read_text())
print(d['agent:assistant:main']['sessionId'])
" 2>/dev/null).jsonl{,.archived} 2>/dev/null || true
docker restart opendeclawed-openclaw-gateway-1
```

(You want the sessions.json backup that the fix commit created; if
it's not there, just delete the entry and the biggest .jsonl file.)

Durable fix: `openclaw.json session.maintenance` is tightened to
`maxEntries: 30 / pruneAfter: 48h` as of commit `4f92a81` so this
can't reaccumulate. Also `scripts/agent-exec.sh` now defaults to
a fresh session per call, so ad-hoc scripted usage never feeds the
long-term `agent:assistant:main` session.

### `launchctl bootstrap ... failed: 5: Input/output error`

macOS launchd can get into a bad state after many rapid
`bootstrap`/`bootout` cycles within a single session. Workarounds in
increasing order of disruption:

1. Wait 30-60 s and retry.
2. `launchctl remove com.opendeclawed.mlx-vlm` (legacy API), then re-bootstrap.
3. Log out and back in.
4. Reboot.

As a short-term workaround for a stuck rebuild, start `mlx_vlm.server`
manually under `nohup` and proceed with the rest of the rebuild —
launchd management is orthogonal to the rest of the stack working.

### `curl: Failed to connect to host.docker.internal port 11435`

OrbStack's host-gateway route from inside containers to the host's
`127.0.0.1` can get stale after a container recreation. Fix:
`docker compose -f docker-compose.yml -f docker-compose.blog.yml restart`
— the full container bounce refreshes the bridge mapping.

### Wizard stalls at step 15

The wizard's `step_start_stack` calls `start.sh` via `tmux_run_job`,
which polls for a per-window exit file. If `start.sh` hangs indefinitely
(e.g. waiting for a container that depends on an unhealthy service),
you'll see the wizard sit on step 14 for a long time.

Check `docker ps` in another shell. If radicale is "unhealthy", the
gateway won't start and step 21 will skip cron registration.
`docker logs opendeclawed-radicale-1` is the next thing to look at —
htpasswd config errors are the usual culprit.

### `[METAL] Command buffer execution failed: Insufficient Memory`

Mlx-vlm OOMing Metal during prefill. The `--prefill-step-size 4096`
experiment was reverted for exactly this reason (see `b06d9cd`); if
this resurfaces after a fresh install, something else in the launch
config changed. Check the `com.opendeclawed.mlx-vlm` plist's
`ProgramArguments` — should NOT include `--prefill-step-size 4096`.

### `GatewaySecretRefUnavailableError` in cron registration

The gateway's process env doesn't have the secret referenced in
`openclaw.json` (e.g. `OPENCLAW_GATEWAY_TOKEN`). Check that
`docker-compose.yml` lists **both** `.env` and `secrets.env` under
`env_file:` for the `openclaw-gateway` service, and that `start.sh`
sources `secrets.env` before running `docker compose up` (it should,
but the early-load ordering was the subject of one of the fix-forward
commits).


---

## What this rehearsal does NOT exercise

The dress-rehearsal flow validates the **wizard logic** assuming the
**bootstrap layer worked**. Several layers are deliberately preserved
(or simply never touched) to make the rehearsal repeatable on a live
system without re-doing every interactive auth flow. This appendix is
the honest list of what a real fresh-Mac install will hit that the
rehearsal does not.

### Critical gaps (high probability of biting on a fresh Mac)

| Gap | Why it matters |
|-----|---------------|
| **`bootstrap.sh` end-to-end** | The very first thing a user runs on a bare Mac. We have never executed it from cold. It installs Xcode Command Line Tools, Homebrew, runs `brew bundle`, configures macOS server defaults, signs into Tailscale, enables SSH. Each is a potential failure point. |
| **`install.sh` from a MacBook over SSH** | We test `wizard.py --local` (running on the Mini directly). The real flow is admin MacBook → SSH key deposit → SSH-driven wizard with tmux jobs streaming over the network. Different code path, different failure modes. |
| **Homebrew install + `brew bundle`** | Pulling 30+ formulas including `bash`, `uv`, `restic`, `gh`, `cloudflared`, `tailscale` — never tested cold. Any of them could be removed/renamed/broken upstream. |
| **Xcode Command Line Tools install** | Apple's installer is interactive and can hang. `bootstrap.sh` tries to handle it but we have never seen it run on a clean Mac. |
| **FileVault enforcement preflight** | `install.sh` hard-requires FileVault. Untested on a Mac that doesn't already have it enabled. |
| **Tailscale device registration browser flow** | First-time `tailscale up` opens a browser and waits for the user to click "Authorize". Browser-driven, can't be automated, untested. |
| **`macos/defaults.sh`** | Power settings, firewall, telemetry off, App Nap disable, fast key repeat — mostly idempotent `defaults write` commands but never run from-scratch on a fresh user account. |

### High-risk gaps (likely to hit something)

| Gap | Why it matters |
|-----|---------------|
| **First-time HF model download** | The HF cache (~15 GB) is preserved across rehearsals. A truly fresh install pulls it from Hugging Face — slow connection = 30+ min, and any HF outage during install = stuck mid-wizard. |
| **First-time mlx-vlm wheel download** | uv pulls Python wheels for the exact Python version on the Mini. We test on Python 3.13; a fresh macOS 14 install may have a different default. |
| **Cloudflare tunnel CREATE path** | Our wizard creates the tunnel via REST API on first run. Every rehearsal preserves the tunnel id, so we test the **idempotent reuse** path on every pass — we have not exercised the create-from-scratch path since v0.4.0. |
| **Resend domain verification** | DKIM/SPF/DMARC DNS records, plus Resend's own domain validation. We use the already-verified `bordersquirrel.io`. A fresh install with a fresh domain has to wait for DNS propagation + Resend's verification check. |
| **The interactive wizard (no `--seed`)** | Every rehearsal uses `--seed` non-interactive mode. The Rich TUI prompt code paths are completely untested in the rehearsal. |
| **Prompt Shield container build path (v0.6.0+)** | The prompt-shield image is built from source in `prompt-shield/` by `docker compose build prompt-shield`. First build pulls the Python base + torch CPU wheel + transformers + sentencepiece + pre-downloads the ~370 MB DeBERTa-v3 classifier INTO the image so runtime is offline. Cold build is slow (~10-15 min) and any HuggingFace outage during build blocks the whole install. Subsequent builds hit the layer cache. Replaces the pre-v0.6.0 `uv sync --extra guard` host-level install. See `docs/prompt-shield-architecture.md`. |

### Medium-risk gaps

| Gap | Why it matters |
|-----|---------------|
| **SSH key deposit between MacBook and Mini** | Handled by `install.sh`. Untested. |
| **vdirsyncer initial sync with real iCal URLs** | Our seed has `ICAL_*` as null so no calendars get synced — a real install with iCloud / Google / M365 iCal URLs hits brand-new code paths. |
| **External backup drive** | We use `/tmp/opendeclawed/backups`. Real install uses an external NVMe with restic init. Path differs and external drives can fail/disconnect. |
| **`scripts/restore.sh`** | Backups happen, restore has never been exercised. |
| **`scripts/update.sh`** (the canonical update path) | Wired as a launchd job but the manual run + diff review hasn't been part of the rehearsal flow. |
| **Apple Silicon hardware variance** | Our M4 Pro 24 GB is best-case. M2 Pro 16 GB will fail at the Gemma 4 model size — `CLAUDE.md` acknowledges 24 GB is the real floor but the wizard doesn't gate hardware checks against the chosen model. |
| **Different macOS versions** | Testing on macOS 14+; version differences may matter for `defaults write` semantics, launchd behaviour, and shell defaults. |

### Low-risk (well-tested)

Everything else — wizard step logic, container stack startup, mlx-vlm
installation + patches, scheduled skills, blog provisioning, the
release workflow, the unit-test suite. This is what the rehearsal
**does** exercise, every iteration.

### Recommendation: VM-based bootstrap rehearsal

Before a real fresh-Mac install, the highest-value addition is a
**macOS VM bootstrap test**:

1. Spin up a clean macOS 14 VM in [UTM](https://mac.getutm.app/) or
   [Tart](https://tart.run/).
2. Run `bash <(curl -fsSL https://raw.githubusercontent.com/.../bootstrap.sh)`
   from a fresh user account. Time it. Note every prompt that
   surprises you. File issues for any prompts that aren't documented.
3. From your admin MacBook, run `install.sh` against the VM via
   SSH. This exercises the real two-machine flow (the rehearsal
   only does single-machine `--local` mode).
4. Use the **interactive wizard** (no `--seed`) for at least one VM
   install. Every Rich TUI prompt path gets tested for the first
   time.
5. Watch the model download from a non-cached state. Make sure HF
   doesn't 429 you on the way in.

If a VM isn't an option: plan the real install for an afternoon
when there's time to debug, and have a USB stick with a macOS
installer ready as a recovery path. The first real fresh-Mac
install will surface 2-3 fix-forward bugs in the bootstrap layer
specifically — the rehearsal cannot prevent that.
