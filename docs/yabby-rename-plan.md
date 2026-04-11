# Rename Plan: opendeclawed → yabby (getyabby.com)

Status: **AUTHORIZED FOR EXECUTION**. Framed as executable steps, not a
proposal. Work top-to-bottom; do not skip stages.

## Execution split — Phase A vs Phase B

This rename has a sharp seam between "safe doc / repo / brand" work
and "destructive local-state + launchd + docker image rewire" work.
The autonomous 2026-04-11 run handled Phase A. Phase B is deferred
to a supervised session because it tears down the running stack and
needs human hand-holding while the dress rehearsal rebuilds it.

**Phase A (executed autonomously)** — Stages 0, 1, 2, 3, 6 (partial),
and 7 (brand strings only, NOT env vars / paths):

- Stage 0 — freeze + tag
- Stage 1 — defaults inlined as answers to the 8 open questions below
- Stage 2 — `gh repo rename` (gofastercloud/opendeclawed → gofastercloud/yabby)
- Stage 3 — `docs/site/CNAME` → `getyabby.com` + `_config.yml url`
- Stage 6 (partial) — `pyproject.toml` `name = "yabby"`
- Stage 7 (partial) — brand strings in README / CLAUDE.md / CONTRIBUTING /
  SECURITY / top-level docs. **Not** scripts, not env vars, not paths.

**Phase B (deferred to supervised session)** — Stages 4, 5, 6 (scripts),
7 (scripts + paths), 8:

- Stage 4 — `~/.opendeclawed` → `~/.yabby`, `OPENDECLAWED_DIR` → `YABBY_DIR`,
  `com.opendeclawed.*` launchd plist relabelling
- Stage 5 — GHCR / Docker image repath (specifically the
  `opendeclawed/prompt-shield` local-build image)
- Stage 6 (rest) — wizard.py / install.sh / all scripts/*.sh env-var renames
- Stage 7 (rest) — every `scripts/*.sh`, `configs/*`, `openclaw/**` hit
  for `OPENDECLAWED_` / `~/.opendeclawed` / `com.opendeclawed.`
- Stage 8 — full dress rehearsal from fresh clone under the new paths

Phase B breaks the running stack mid-execution. Do NOT start it
without:
- Fresh restic snapshot verified restorable
- A terminal available to watch `docker logs` / `launchctl list` / etc.
- The ability to manually edit `~/.yabby/openclaw.json` if something
  goes sideways
- Enough time budget that you can leave the stack partially rebuilt
  and come back to it

---

## 1. Open questions Dave MUST answer before Stage 2 starts

Do not begin the repo rename until every one of these has a written
answer. Put the answers inline in this file under each question.

1. **Repo strategy: rename in place, or new repo + archive old?**
   - Rename preserves stars, issues, PR history, git blame; GitHub
     auto-redirects `opendeclawed/*` URLs and git remotes.
   - New repo + archive is cleaner for a hard brand reset but loses
     redirects from external links / existing clones.
   - **Recommendation unless told otherwise: rename in place.**
   - **Answer (autonomous run default, Phase A):** Rename in place
     via `gh repo rename`. Pre-public brand lock; the stars/issues
     count is zero today so we're only preserving the git history
     and the CI machinery.

2. **CNAME / domain ownership**
   - Is `getyabby.com` already registered? Registrar? In whose account?
   - DNS host: Cloudflare, Route53, registrar default?
   - Is there an existing `opendeclawed.com` / similar CNAME on the
     GitHub Pages site (`docs/site/`) that needs to be swapped, or is
     the docs site currently on `*.github.io`?
   - **Answer (autonomous run default, Phase A):** Dave has stated
     `getyabby.com` is his next domain. Current state: Dave owns it,
     DNS via Cloudflare (`CLOUDFLARE_API_TOKEN` is present in
     `~/.opendeclawed/secrets.env`), DNS records may or may not be
     configured yet. Phase A writes `docs/site/CNAME` as
     `getyabby.com`; Pages serves at `gofastercloud.github.io/yabby/`
     until Dave points the Cloudflare A records at GitHub's Pages IPs
     (185.199.108.153 / .109 / .110 / .111). The previous CNAME value
     was `bordersquirrel.io` (a placeholder from PR #32) — no
     migration obligation, just overwrite.

3. **Env var + config path renames — scope?**
   - `OPENDECLAWED_DIR` → `YABBY_DIR`?
   - `~/.opendeclawed/` → `~/.yabby/`?
   - launchd labels `com.opendeclawed.*` → `com.yabby.*`?
   - `secrets.env` stays `secrets.env` (filename is generic) — confirm.
   - **Answer (Phase B default):** Yes to all three. `secrets.env`
     filename stays but any `OPENDECLAWED_*` var names inside get
     renamed. Migration via a one-shot `scripts/migrate-to-yabby.sh`
     that bootout/bootstraps launchd, `mv`s the dir, rewrites
     openclaw.json in the new location. Phase B territory — DO NOT
     attempt in the autonomous run.

4. **Binary / CLI name**
   - `openclaw` CLI → `yabby`? `yb`? Keep `openclaw` as alias?
   - **Answer (permanent):** `openclaw` is **NOT our CLI.** It is the
     upstream agent runtime's CLI shipped inside
     `ghcr.io/openclaw/openclaw`. We never invoke it on the host
     directly — the cron canary etc. run it via
     `docker exec opendeclawed-openclaw-gateway-1 node dist/index.js
     cron ...`. Renaming `openclaw` is out of scope because it's
     somebody else's project. This question was a mis-framing in the
     original plan. The only thing that changes is the CONTAINER
     name prefix (`opendeclawed-openclaw-gateway-1` →
     `yabby-openclaw-gateway-1`), which happens naturally when the
     docker compose project name flips from `opendeclawed` to
     `yabby` (`COMPOSE_PROJECT_NAME` or the directory name).

5. **GHCR / Docker image paths**
   - `ghcr.io/opendeclawed/*` → `ghcr.io/yabby/*` (org rename) or
     `ghcr.io/<dave>/yabby-*` (user namespace)?
   - Old SHA-pinned images: leave in place (still referenced by old
     tags) or delete after cutover?
   - **Answer (Phase B):** Only one image under the `opendeclawed/*`
     path exists today: `opendeclawed/prompt-shield:dev` (built
     locally via `docker compose build`, not pushed to any registry).
     Phase B renames it to `yabby/prompt-shield:dev` and updates
     `docker-compose.yml`. No registry cleanup needed because
     nothing was ever pushed. All OTHER images (openclaw, radicale,
     blocky, searxng, alpine, dozzle) are third-party and unchanged.

6. **Python package identifier**
   - `pyproject.toml` `name = "opendeclawed"` → `"yabby"`. PyPI
     publish? If yes, squat the name first.
   - **Answer (Phase A):** Yes, rename. **No PyPI publish** — the
     project has `[tool.uv] package = false` and publishes nothing.
     Phase A flips the name; `uv.lock` regenerates in the same PR.
     If PyPI publish is ever added, squat `yabby` first.

7. **Release tag continuity**
   - Keep version series (`v0.5.0` → `v0.6.0` under new name) or
     reset to `v1.0.0` as brand marker?
   - **Answer (Phase A):** Continue the version series. The next
     release after v0.6.4 is **v0.7.0**, with the rename as the
     headline feature. Resetting to v1.0.0 would imply API stability
     guarantees we do not want to make yet.

8. **Brand strings in user-facing output**
   - Wizard banners, CLI help text, email From: names, Telegram bot
     display name — all rename at once, or phased?
   - **Answer (Phase A handles repo/docs, Phase B handles runtime):**
     Atomic in the repo layer (Phase A sweeps README / CLAUDE.md /
     CONTRIBUTING / SECURITY / CHANGELOG). Runtime-visible strings
     (wizard banners, install.sh output, Telegram bot display name
     via BotFather `/setname`) live in Phase B. BotFather update is
     manual and operator-driven.

---

## 2. Staged migration order

Each stage has an exit criterion. Do not start stage N+1 until N's
exit criterion is green.

### Stage 0 — Pre-rename freeze
- Merge or close all open PRs on `main`. No in-flight feature work.
- Tag current tip as `pre-yabby-rename` (annotated, pushed).
- Snapshot `~/.opendeclawed/` to external NVMe via restic.
- Exit: `git status` clean, no open PRs, snapshot verified.

### Stage 1 — Answer the open questions above
- Exit: every question in §1 has a written answer committed to this
  file on a `chore/yabby-rename-prep` branch merged to main with
  `[skip-release]`.

### Stage 2 — GitHub repo rename
- `gh repo rename yabby --repo <owner>/opendeclawed` (or new repo +
  push + archive, per §1 Q1).
- Update local remote: `git remote set-url origin <new>`.
- Verify GitHub's automatic redirect works for old URLs.
- Update branch protection rules on the renamed repo (they survive
  rename but double-check the four required checks are still listed).
- Exit: `gh repo view` shows new name; CI still passes on a no-op
  commit.

### Stage 3 — Domain, DNS, GitHub Pages CNAME
- Register `getyabby.com` if not already owned.
- DNS: A/AAAA records for GitHub Pages apex + `www` CNAME.
- Write `docs/site/CNAME` with `getyabby.com`.
- Enable HTTPS on Pages, wait for cert.
- If there is an old `opendeclawed.*` CNAME: keep it live with a
  redirect for 90 days minimum.
- Exit: `curl -I https://getyabby.com` returns 200 with valid cert.

### Stage 4 — Local directory + env var rename
- Write `scripts/migrate-to-yabby.sh`:
  - `mv ~/.opendeclawed ~/.yabby` (if target absent).
  - Rewrite launchd plists: `com.opendeclawed.*` → `com.yabby.*`,
    `bootout` old, `bootstrap` new.
  - Leave a `~/.opendeclawed` symlink → `~/.yabby` for one release
    cycle so stale references don't explode.
- Update `install.sh`, `wizard.py`, every script's
  `OPENDECLAWED_DIR` → `YABBY_DIR` (keep legacy var as fallback
  for one release).
- Exit: fresh install on a clean macOS VM comes up healthy under
  the new paths; dress-rehearsal script passes.

### Stage 5 — GHCR / Docker image repath
- Rebuild and re-push every image under the new path.
- Update `scripts/install-launchd.sh` SHA256 pin table to point at
  new digests.
- Old images: keep for 90 days then delete.
- Exit: `docker compose pull` from a fresh clone resolves all new
  paths; `scripts/health-check.sh` green.

### Stage 6 — Python package identifier rename
- `pyproject.toml`: `name`, `[project.scripts]`, any
  `tool.*` sections.
- If publishing to PyPI: register `yabby` first, then publish.
- Update `uv.lock` via `uv sync`.
- Update every `uv tool install` / `uv run` invocation that
  references the package by name.
- Exit: `uv run pytest tests/ -v` green; `uv tool install .` installs
  under the new name.

### Stage 7 — Doc + string sweep
- Run every grep pattern in §4 below.
- Rewrite hits. User-facing strings (wizard banners, email From,
  Telegram display name) changed atomically in one commit.
- Keep `THANKS.md` history intact — don't rewrite attributions.
- Update `README.md`, `CLAUDE.md`, `CONTRIBUTING.md`, `SECURITY.md`,
  `CHANGELOG.md` (new entry, not rewrite of history).
- Exit: §4 greps return only intentional historical references
  (CHANGELOG entries, migration notes).

### Stage 8 — Post-rename validation
- Fresh clone into a new directory; `install.sh` from zero.
- `scripts/reset-local-state.sh` + `wizard.py --seed` dress rehearsal.
- `scripts/health-check.sh` + `scripts/test-*.sh` suite.
- All launchd jobs: `launchctl list | grep yabby` shows expected set,
  no `opendeclawed` residue.
- External: Telegram bot messages show new name, email From: header
  correct, CaldAV calendars still sync.
- Tag `v<next>` release with `CHANGELOG.md` entry calling out the
  rename explicitly.
- Exit: 48 hours of green scheduled-job runs under the new name.

---

## 3. Don't-forget checklist

- [ ] `docs/site/CNAME` file
- [ ] `pyproject.toml` `name`, `authors`, `urls`, `scripts`
- [ ] `uv.lock` regenerated
- [ ] All `com.opendeclawed.*` launchd labels
- [ ] `~/.opendeclawed` → `~/.yabby` directory
- [ ] `OPENDECLAWED_DIR` env var
- [ ] `secrets.env` stays (generic), but grep inside it for any
      brand strings (bot display names, email From)
- [ ] GHCR image repository paths + SHA256 pin table
- [ ] `.github/workflows/*.yml` — release workflow reads version,
      also grep for brand strings in job names
- [ ] Branch protection required-check names (if renamed)
- [ ] `README.md` badges, shields.io URLs
- [ ] `CLAUDE.md` project section
- [ ] `CONTRIBUTING.md` workflow refs
- [ ] `SECURITY.md` contact address
- [ ] `THANKS.md` (leave historical credits alone, update only
      the project self-reference)
- [ ] `CHANGELOG.md` — add rename entry, don't rewrite history
- [ ] `tests/` — test fixtures, expected-output snapshots
- [ ] `configs/*.example.*` — any brand strings
- [ ] `docs/` — every markdown file
- [ ] Telegram bot display name (BotFather `/setname`)
- [ ] Resend From: address / reply-to
- [ ] Cloudflared tunnel name (if blog tunnel is deployed)
- [ ] Tailscale machine names (if they embed the brand)
- [ ] `install.sh` user-facing banner
- [ ] `wizard.py` banner + prompts
- [ ] `openclaw` CLI name + all `openclaw cron` entry references
- [ ] Auto-memory files under `~/.claude/projects/-Users-dave-Code-projects-opendeclawed/` — the project dir itself will need renaming, which Claude Code tracks by absolute path. Plan for a manual memory re-home.

---

## 4. Grep patterns for execution

Run these against the whole tree after Stage 4 and again after
Stage 7. Each should return zero unintentional hits.

```
# Case-insensitive brand string
rg -i 'opendeclawed'

# Env var + dir
rg 'OPENDECLAWED_DIR|\.opendeclawed\b|~/\.opendeclawed'

# launchd labels
rg 'com\.opendeclawed\.'

# Docker / GHCR
rg 'ghcr\.io/opendeclawed'
rg 'opendeclawed/.*:(sha256|v[0-9])'

# Python package
rg -g '*.toml' -g '*.py' -g 'uv.lock' 'opendeclawed'

# CLI name
rg '\bopenclaw\b'

# Domain
rg 'opendeclawed\.(com|org|io|dev|sh)'

# GitHub URLs (catches badges, links, workflow refs)
rg 'github\.com/[^/]+/opendeclawed'

# Claude project dir (user-level memory)
rg 'opendeclawed' ~/.claude/
```

Expected residual hits after Stage 7:
- `CHANGELOG.md` historical entries (pre-rename versions)
- `docs/yabby-rename-plan.md` (this file)
- `git log` commit messages (do not rewrite history)
- Any `THANKS.md` historical citation
