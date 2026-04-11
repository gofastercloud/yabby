# OpenDeclawed → yabby rename plan

**Status:** AUTHORIZED FOR EXECUTION — Dave gave the go-ahead
2026-04-11 with the constraint "after v0.6.x is stable and tested,
but before we go public". Phase A vs Phase B split described below.
**Target:** lock in before the project goes public
**Prerequisite:** v0.6.0+ ("Prompt Shield") is stable and tested
**Related:** [CHANGELOG.md](../CHANGELOG.md),
[docs/v0.6.0-test-plan.md](v0.6.0-test-plan.md),
[docs/prompt-shield-architecture.md](prompt-shield-architecture.md)

## How this document was produced

The original background research agent built this plan by counting
textual refs across the whole tree, probing PyPI / npm / GitHub for
`yabby` naming conflicts, walking every script with an
`OPENDECLAWED_*` env-var reference, and enumerating the load-bearing
infrastructure identifiers. Numbers below are actual counts captured
on 2026-04-11, not estimates. The subsequent in-conversation agent
added the Phase A / Phase B execution split (what can run
autonomously vs. what needs a supervised session) and inlined
opinionated defaults for the ten open questions.

## Execution split — Phase A vs Phase B

This rename has a sharp seam between "safe doc / repo / brand"
work and "destructive local-state + launchd + Docker image rewire"
work. The autonomous 2026-04-11 run deliberately did **not**
execute either phase, for reasons captured in the commit message
of PR #44. Dave executes Phase A and Phase B as a single
supervised transaction when he's back.

**Phase A — safe, can start unsupervised if needed:**
- Stage 0 — precondition gate
- Stage 1 — Cloudflare + DNS prep for `getyabby.com`
- Stage 2 — create `getyabby` GitHub org
- Stage 3 — branch + code rename on a feature branch
- Stage 4 — dress-rehearse the migration script on a throwaway snapshot
- Stage 5 — human-readable sanity pass

**Phase B — destructive, requires supervised session:**
- Stage 6 — repo rename + org transfer (point of no return)
- Stage 7 — execute migration on Dave's local install
- Stage 8 — GitHub Pages custom domain flip
- Stage 9 — Resend domain cutover
- Stage 10 — cleanup + documentation + public sign

Phase B breaks the running stack mid-execution. Do NOT start it
without:
- Fresh restic snapshot, verified restorable
- A terminal available to watch `docker logs` / `launchctl list`
- The ability to manually edit `~/.yabby/openclaw.json` if
  something goes sideways
- Enough time budget to leave the stack partially rebuilt and
  come back to it

## Executive summary

- **Scope is bigger than it looks.** 1,099 textual refs across
  119 files, plus 247 `~/.opendeclawed` path refs and 188
  `OPENDECLAWED_*` env-var refs. Most are mechanical
  find-and-replace, but the env-var sweep touches
  `docker-compose.yml`, every launchd plist generator, every cron
  wrapper script, and the wizard — all of which have subtle
  fallback chains like
  `${OPENDECLAWED_SECRETS_ENV_FILE:-${OPENDECLAWED_CONFIG_DIR:-$HOME/.opendeclawed}/secrets.env}`
  that must be rewritten without introducing typos.
- **Stakes: Dave's local install breaks until he runs a one-shot
  migration script.** There are no external users today, so the
  only migration burden is Dave's own box. But the migration IS
  non-trivial: `~/.opendeclawed/` has live Radicale data,
  secrets.env, state files, inbox maildir, and openclaw.json.
  The home-dir move cannot be a symlink hack or it'll confuse
  restic snapshots.
- **Rough effort: 2–3 full days of work + 1 day of staged
  validation.** Not 4 hours. The blast radius crosses code, infra
  identifiers (GHCR, Pages, Cloudflare Tunnel, Resend domain),
  external DNS (two zones: bordersquirrel.io and getyabby.com),
  GitHub repo identity, and the user's home directory. Each of
  those stages has its own validation step.
- **Key risks, ranked:**
  1. **Resend domain re-verification.** Currently
     `bordersquirrel.io` is DKIM/SPF/DMARC-verified at Resend.
     Moving to `getyabby.com` means re-verifying a fresh domain
     via DNS propagation, which Resend's own check gates on.
     There's a window (minutes to hours) where inbound + outbound
     email is broken. Do this on a weekend.
  2. **Cloudflare zone switch.** `CLOUDFLARE_ZONE_ID` in
     `secrets.env` currently points at the bordersquirrel.io zone.
     The new zone ID for getyabby.com is different. The wizard's
     Cloudflare Tunnel creation code reads the zone by ID, not
     name — a stale ID will fail silently or populate records in
     the wrong zone.
  3. **GitHub repo rename is effectively irreversible.** GitHub
     does auto-forward the old slug, but the previous name
     becomes claimable after 30 days of idle forwarding if
     somebody grabs it. More importantly, every doc URL, every
     cloned-checkout on any machine, and every CI webhook needs
     updating. Rename the repo LAST, after code is on `main`
     under the new name in config.
  4. **npm name `yabby` is squatted.** Dead 2013 package, but we
     cannot publish `yabby` to npm if we ever want to. Not
     blocking today (the project has no npm artifact), but a trap
     for future releases. Recommendation: never publish to npm
     under this name; if the project ever wants an npm artifact,
     publish under `@getyabby/*` scope.
  5. **`github.com/yabby` is squatted** (1-repo personal account).
     Use `getyabby` as the GitHub org name — it's free, matches
     the domain, and sidesteps the squatter without negotiation.
- **Recommended start signal:** v0.6.x merged to main, test plan
  fully checked off, no in-flight feature branches, fresh restic
  snapshot on hand, and a 2-day window with no other work planned.

## Naming conflicts found during research (2026-04-11)

| Identifier | Status | Action |
|---|---|---|
| `yabby` on PyPI | free | Take it (the `pyproject.toml` name becomes `yabby`; package itself is `package = false` so this is just metadata) |
| `yabby` on npm | **taken** (dead 2013 v0.0.0) | Do not publish. If an npm artifact is ever needed, scope under `@getyabby/*` |
| `github.com/yabby` | **taken** (squatted, 1 repo, 1 star) | Do not attempt to acquire. Use `getyabby` as the org instead |
| `github.com/getyabby` | free | **Use this as the new org** |
| `getyabby.com` | owned by Dave | Primary public domain |
| GHCR `ghcr.io/getyabby/*` | free (follows the org) | Auto-available once the GH org exists |
| Docker Hub `yabby/*` | inconclusive | Not relevant — project publishes to GHCR, not Docker Hub |

## Inventory

### Textual refs by category (rough counts)

| Category | Files | Refs | Notes |
|---|---|---|---|
| `opendeclawed` / `OpenDeclawed` / `OPENDECLAWED` (total) | 119 | 1,099 | Union of all variants |
| `OPENDECLAWED_*` env vars | 47 | 188 | Load-bearing — see fallback-chain warning in Stage 3 |
| `~/.opendeclawed` / `$HOME/.opendeclawed` | 58 | 247 | Home-dir path references |
| `com.opendeclawed.*` launchd labels | ~6 | ~70 | All written by `scripts/install-launchd.sh` + one plist template |
| `gofastercloud/opendeclawed` repo slug | ~15 | ~30 | README badges, bootstrap/install URLs, `pyproject.toml`, CHANGELOG, site `_config.yml` |
| `bordersquirrel.io` | 4 | 8 | `docs/site/CNAME`, `docs/site/_config.yml` (url), dress-rehearsal (historical), CHANGELOG (historical) |
| `ODC` / `odc` | 0 | 0 | Not used as a short form — no action |
| `opendeclawed-specialist-*` systemd units | 4 | 12 | Pi satellite nodes |

### Infrastructure identifiers (every one of these must move)

| Identifier | Current | New | Irreversible? |
|---|---|---|---|
| GitHub org | `gofastercloud` | `getyabby` | Repo rename is forward-only; org creation is free |
| GitHub repo | `gofastercloud/opendeclawed` | `getyabby/yabby` | Yes — 30-day redirect grace |
| GitHub Pages URL | `gofastercloud.github.io/opendeclawed` | `getyabby.github.io/yabby` | Auto-follows repo rename |
| GitHub Pages custom domain (CNAME) | `bordersquirrel.io` | `getyabby.com` | DNS, reversible |
| GHCR namespace for project images | `ghcr.io/gofastercloud/*` | `ghcr.io/getyabby/*` | New pushes only; old tags stay until deleted |
| Prompt Shield Docker image tag | `opendeclawed/prompt-shield:dev` | `yabby/prompt-shield:dev` (local build tag) | No — not yet published |
| launchd plist labels | `com.opendeclawed.*` | `com.yabby.*` | Reversible via `launchctl bootout` + rewrite |
| Config dir | `~/.opendeclawed/` | `~/.yabby/` (recommended, see Q1) | Reversible but destructive — needs a migration helper |
| Secrets file | `~/.opendeclawed/secrets.env` | `~/.yabby/secrets.env` | Ditto |
| Cloudflare Tunnel name | `opendeclawed-blog` | `yabby-blog` | Recreate; cheap |
| Resend sending domain | `bordersquirrel.io` | `getyabby.com` | DNS re-verification required, minutes to hours |
| Cloudflare zone ID (in secrets) | bordersquirrel.io zone | getyabby.com zone | Must be captured before execution |
| Jekyll site `url` | `https://bordersquirrel.io` | `https://getyabby.com` | Trivial |
| Python project name (`pyproject.toml`) | `opendeclawed` | `yabby` | Not published; metadata only |
| FastAPI `title` in prompt-shield | `opendeclawed-prompt-shield` | `yabby-prompt-shield` | One line in `prompt-shield/app/main.py` |
| Branded human strings ("OpenDeclawed", "Declawed" in README/docs) | "OpenDeclawed" | "yabby" (lowercase — see Q3) | Cosmetic, high volume |
| zsh aliases (`od-start`, `od-stop`, `od-health`, `od-logs`, `od-backup`) | `od-*` | `yb-*` (proposed, see Q4) | Cosmetic |
| Telegram bot | whatever Dave named it | **no action** (bot username is private to Dave, doesn't affect the public identity) | — |
| `openclaw-gateway` / `openclaw-internal` / `openclaw-egress` network + container names | unchanged | **unchanged** | These are upstream OpenClaw identifiers, not project identifiers. Do NOT touch. |
| `OPENCLAW_GATEWAY_TOKEN` / `OPENCLAW_AGENT_NAME` | unchanged | **unchanged** | Ditto — upstream-owned env var names |

### External refs that explicitly DO NOT change

These are load-bearing upstream identifiers. Touching them breaks
integration with projects the rename has no authority over:

- `ghcr.io/openclaw/openclaw` container image (upstream OpenClaw runtime)
- `OPENCLAW_GATEWAY_TOKEN`, `OPENCLAW_AGENT_NAME`, `OPENCLAW_*` env vars
- `openclaw-gateway`, `openclaw-internal`, `openclaw-egress` Docker network/service names
- `~/.openclaw/` (the container-side mount target — bind-mounted from `~/.opendeclawed/`)
- `openclaw.json` config filename
- `openclaw/skills/`, `openclaw/workspace/` subdirectory names in the repo
- `wttr.in`, `api.resend.com`, `api.telegram.org`, `api.cloudflare.com` — third-party APIs
- mlx-vlm, ProtectAI, Radicale, SearXNG, Blocky, Gemma dependency names
- The `bordersquirrel.io` string inside historical CHANGELOG entries (history, not live config)

The rule of thumb: **if the name refers to upstream OpenClaw or a
third party, don't touch it. If it refers to OpenDeclawed-as-a-project,
rename it.** The `~/.opendeclawed/ → /home/node/.openclaw` bind mount
in `docker-compose.yml` is the literal tension point where these two
conventions meet. After the rename, the tension becomes
`~/.yabby/ → /home/node/.openclaw`.

## Open questions — Dave must answer before any stage starts

**Q1. Config directory: `~/.yabby/` or `~/.config/yabby/`?**
Current: `~/.opendeclawed/`. Options:
- (a) `~/.yabby/` — minimal-diff port of the existing convention.
  Migration is a single `mv`. Recommended.
- (b) `~/.config/yabby/` — XDG-compliant. Feels more modern.
  Requires new path-construction code in every script that
  currently hardcodes `$HOME/.opendeclawed`, and breaks restic
  snapshot paths.
- **Recommendation: (a) `~/.yabby/`**. The XDG move is a separate
  refactor, not a rename.

**Q2. GitHub repo: rename in place, or new repo + archive old?**
- (a) `gh api -X PATCH repos/gofastercloud/opendeclawed --field name=yabby`
  + also transfer org to `getyabby` — GitHub's 30-day forward
  handles redirects. Old clones keep working.
- (b) Push `main` to a fresh `getyabby/yabby` repo, archive
  `gofastercloud/opendeclawed` with a README pointer. Cleaner
  identity, but throws away stars/watchers (there are few) and
  issue numbers.
- **Recommendation: (a) rename + transfer.** No users means no
  stars to preserve but also no cost to renaming. The forward
  grace period buys Dave a week to catch every stale link.

**Q3. Casing: `yabby`, `Yabby`, or `YABBY`?**
Current project uses "OpenDeclawed" (CamelCase for the product
name) and "opendeclawed" (lowercase for the repo slug, env vars,
dir names, etc.). Options:
- (a) `yabby` everywhere including prose ("yabby stands up a
  local agent stack…"). Lowercase as a brand, like `curl` or `git`.
- (b) `Yabby` in prose, `yabby` in identifiers. Matches CamelCase
  convention for the product name.
- **Recommendation: (a) lowercase everywhere.** It's an installer
  CLI, not a product. Lowercase matches the tool-ish vibe. Saves
  one class of find/replace ambiguity (no "is this a brand
  mention or an identifier?" edge cases).

**Q4. zsh aliases: keep `od-*` or rename to `yb-*`?**
- (a) Rename to `yb-start`, `yb-stop`, `yb-health`, `yb-logs`,
  `yb-backup`. Recommended — `od-` is now misleading.
- (b) Keep `od-` for muscle memory. Two-character prefix is
  arbitrary anyway.
- **Recommendation: (a) `yb-*`**. Dave's muscle memory is cheap
  to retrain on a one-person project. Confusion from stale
  prefixes is forever.

**Q5. `~/Library/Logs/opendeclawed/` → ?**
SECURITY.md references `~/Library/Logs/opendeclawed/scan-images.log`.
Options:
- (a) `~/Library/Logs/yabby/` — matches convention.
- (b) Rolled into `~/.yabby/logs/` — more XDG-ish, but breaks
  Console.app integration where macOS expects logs under
  `~/Library/Logs/`.
- **Recommendation: (a).**

**Q6. Retain `bordersquirrel.io` as a redirect?**
- (a) Drop it entirely. One less domain to pay for. `docs/site/CNAME`
  points at `getyabby.com`, Cloudflare Pages DNS for
  bordersquirrel.io is deleted.
- (b) Keep it as a 301 redirect to `getyabby.com` via a Cloudflare
  Page Rule. Free, preserves any link rot, captures any human
  who typed the old name after reading the placeholder site.
- **Recommendation: (b)** for at least 12 months. It's a $0 Page
  Rule. Drop it after 2027-04.

**Q7. Keep `OPENDECLAWED_*` as deprecated aliases or hard-switch?**
- (a) Hard-switch every env var to `YABBY_*`, no compat shim.
  Clean. Breaks Dave's existing env momentarily.
- (b) Add `YABBY_* ?= $OPENDECLAWED_*` fallbacks in every shell
  script for one release. Survives a Dave-with-stale-env run,
  but doubles the code complexity of the fallback chains that
  are already the ugliest lines in `docker-compose.yml`.
- **Recommendation: (a) hard-switch.** There's one user. The
  migration script (Stage 3) rewrites his env in place. No
  fallbacks, no tech debt.

**Q8. `OPENDECLAWED_DIR` → `YABBY_DIR` or `YABBY_HOME`?**
The variable names a project checkout, not a config dir. Current
name is ambiguous because both "dir" and "config_dir" exist. Options:
- (a) `YABBY_DIR` — minimal diff.
- (b) `YABBY_HOME` — clearer it's the repo checkout, aligns with
  `$ANTHROPIC_HOME`-style conventions.
- **Recommendation: (a) `YABBY_DIR`.** Pair rename is a separate
  refactor.

**Q9. Resend sender identity — stay as `agent@getyabby.com` or
something else?** The wizard currently constructs
`${AGENT_NAME}@${RESEND_DOMAIN}`. After the rename, that becomes
e.g. `declawed@getyabby.com` — which is semantically wrong (the
project is no longer called Declawed). Options:
- (a) Update the default `OPENCLAW_AGENT_NAME` from `Declawed` to
  something neutral like `Agent` or `yabby`.
- (b) Leave `Declawed` as the agent persona name — it's the
  agent's given name inside OpenClaw, not the project name.
- **Recommendation: ask Dave.** This is a persona decision, not a
  rename decision.

**Q10. CHANGELOG handling — rewrite history or add entry?**
- (a) Leave all historical CHANGELOG entries referencing
  "OpenDeclawed" intact. Add a new `## [0.7.0] — Renamed to
  yabby` section at the top.
- (b) Find-and-replace historical mentions. Rewrites the
  project's own memory.
- **Recommendation: (a).** History is history. The new entry
  tells the story.

---

## Stages (dependency-ordered)

Each stage has a goal, preconditions, work items, verification,
and rollback. Do NOT reorder.

### Stage 0 — Precondition gate

**Goal:** Prove the rename can start. Dave signs off on Q1–Q10.
v0.6.x is stable. No open work.

**Preconditions:** none.

**Work items:**
- v0.6.x merged to `main`, auto-release fired, test plan fully
  checked off.
- No unmerged feature branches.
- Fresh `restic backup` completes green.
- Dave answers all ten open questions in this doc (edit this
  file in a sign-off commit).
- Capture current state: `docker ps`,
  `launchctl list | grep com.opendeclawed`, `ls ~/.opendeclawed/`
  — write to a tmp file so you can diff after migration.
- Probe `github.com/getyabby` one more time; create the org if
  still free. Do not create the `yabby` repo yet.
- Probe `yabby` on PyPI once more (still free as of 2026-04-11,
  but re-confirm).

**Verification:** All ten questions answered in-file.
Pre-migration snapshot captured.

**Rollback:** n/a.

### Stage 1 — Cloudflare + DNS prep for `getyabby.com`

**Goal:** Stand up the new domain in Cloudflare so that by the
time code and secrets flip, every record the wizard will try to
write already has a home. Do this FIRST because DNS propagation
lags.

**Preconditions:** Stage 0 done.

**Work items:**
- `getyabby.com` added to Dave's Cloudflare account (if not
  already).
- Capture the new `CLOUDFLARE_ZONE_ID` for `getyabby.com`
  (Cloudflare dashboard → domain → overview, right sidebar).
  Save it.
- Pre-create the Resend DKIM/SPF/DMARC records for `getyabby.com`
  in Cloudflare:
  - `TXT getyabby.com  "v=spf1 include:_spf.resend.com ~all"`
  - Resend DKIM CNAMEs (three of them — pull from Resend
    dashboard when adding the domain)
  - `TXT _dmarc.getyabby.com  "v=DMARC1; p=none; rua=mailto:<ops>"`
- In Resend dashboard, add `getyabby.com` as a sending domain,
  kick off verification. Wait for green.
- Do NOT yet delete bordersquirrel.io records; leave it as-is
  until Stage 9.
- Do NOT yet create the blog Cloudflare Tunnel under the new
  domain; the wizard will do that in Stage 7.

**Verification:**
- `dig TXT getyabby.com` shows the SPF record.
- Resend dashboard shows `getyabby.com` as Verified.
- `dig _dmarc.getyabby.com TXT` resolves.

**Rollback:** delete the records, remove domain from Resend. Cheap.

### Stage 2 — Create `getyabby` GitHub org + pre-scaffold

**Goal:** Have the new org exist, be empty, and be wired to GHCR
auth before any code gets pushed.

**Preconditions:** Stage 0.

**Work items:**
- Create `github.com/getyabby` org (Dave's personal account → New
  Organization → Free).
- Copy the `gofastercloud` org settings that are load-bearing:
  default branch protection template, secret scanning enabled,
  Dependabot enabled, GHCR package visibility default = private.
- Do NOT yet create the `yabby` repo. The repo will be created
  by rename-transfer in Stage 6.
- Generate a new `GH_TOKEN` with write:packages scope for GHCR
  pushes under `getyabby/*` if Dave uses a PAT for auth.
  (Actions-based pushes use `GITHUB_TOKEN` automatically, so
  this is only if Dave pushes from his laptop.)

**Verification:** `gh api orgs/getyabby` returns 200.

**Rollback:** delete the org.

### Stage 3 — Branch + code rename (on a feature branch, no infra side effects)

**Goal:** One big branch `feat/rename-to-yabby` that does the
entire textual rename, merges cleanly on CI, but does NOT touch
the GitHub repo name, the `~/.opendeclawed` dir, or external
services. This is the step that's easy to script and impossible
to rush.

**Preconditions:** Stages 0–2 done. Fresh `main` checked out.

**Work items, in this order:**

1. **Lowercase identifier sweep** (safe everywhere except docs history):
   - `opendeclawed` → `yabby` in all code, config, scripts, tests,
     CI workflows.
   - Skip `CHANGELOG.md` entries dated before this commit (history).
   - Skip every `openclaw` / `openclaw-*` / `openclaw.json`
     reference — those are upstream identifiers.
   - Skip `~/.openclaw` in `docker-compose.yml` (that's the
     container-side bind target).
2. **CamelCase sweep:**
   - `OpenDeclawed` → `yabby` in prose (lowercase per Q3
     recommendation — adjust if Dave picks differently).
   - Human-readable strings: README tagline, SECURITY.md intro,
     CONTRIBUTING.md, CLAUDE.md header, `docs/site/*.md`,
     `docs/site/_config.yml` → `title`, `footer_content`.
3. **UPPER_SNAKE sweep:**
   - `OPENDECLAWED_DIR` → `YABBY_DIR`
   - `OPENDECLAWED_CONFIG_DIR` → `YABBY_CONFIG_DIR`
   - `OPENDECLAWED_SECRETS_FILE` → `YABBY_SECRETS_FILE`
   - `OPENDECLAWED_SECRETS_ENV_FILE` → `YABBY_SECRETS_ENV_FILE`
   - `OPENDECLAWED_ENV_FILE` → `YABBY_ENV_FILE`
   - `OPENDECLAWED_STATE_DIR` → `YABBY_STATE_DIR`
   - `OPENDECLAWED_LOG_DIR` → `YABBY_LOG_DIR`
   - `OPENDECLAWED_BLOG_FOOTER_HTML` → `YABBY_BLOG_FOOTER_HTML`
   - `OPENDECLAWED_BLOG_THEME` → `YABBY_BLOG_THEME`
   - `OPENDECLAWED_ALLOW_UNVERIFIED_FORK` → `YABBY_ALLOW_UNVERIFIED_FORK`
   - `OPENDECLAWED_MINI_HOST/USER/FQDN` → `YABBY_MINI_HOST/USER/FQDN`
   - `OPENDECLAWED_SSH_KEY` → `YABBY_SSH_KEY`
   - `OPENDECLAWED_REPO_URL` → `YABBY_REPO_URL`
   - Leave `OPENCLAW_*` untouched.
4. **Path sweep:**
   - `~/.opendeclawed` → `~/.yabby`
   - `$HOME/.opendeclawed` → `$HOME/.yabby`
   - `/home/node/.openclaw` stays (container side).
   - `/opt/opendeclawed-scripts` → `/opt/yabby-scripts` (container
     mount target in `docker-compose.yml`).
   - `~/Library/Logs/opendeclawed/` → `~/Library/Logs/yabby/`
5. **launchd labels:**
   - `com.opendeclawed.*` → `com.yabby.*` throughout
     `scripts/install-launchd.sh`, `scripts/reset.sh`,
     `scripts/reset-local-state.sh`,
     `launchd/com.opendeclawed.iogpu-cap.plist.template` (rename
     the file too: `launchd/com.yabby.iogpu-cap.plist.template`),
     docs, test plans.
6. **systemd units (specialist Pi):**
   - Rename all 4 files: `systemd/opendeclawed-specialist-*` →
     `systemd/yabby-specialist-*`.
   - Update `scripts/specialist-firstrun.sh.template` to `cp` the
     new filenames.
   - Update `scripts/register-specialist.sh`,
     `scripts/provision-specialist.sh`,
     `scripts/update-specialist.sh` path refs.
7. **GitHub infra strings:**
   - `gofastercloud/opendeclawed` → `getyabby/yabby` in every link
     in README.md, CHANGELOG.md (live section only),
     CONTRIBUTING.md, SECURITY.md, CODE_OF_CONDUCT.md,
     `pyproject.toml` `[project.urls]`, `docs/site/_config.yml`,
     all `docs/site/*.md`, `tests/test_ghost_setup.py`,
     `scripts/ghost-setup.sh` (the blog footer — Q3 controls
     casing).
   - `gofastercloud.github.io/opendeclawed` →
     `getyabby.github.io/yabby` (or simply `getyabby.com` via
     CNAME — see Stage 8).
   - `raw.githubusercontent.com/gofastercloud/opendeclawed/main/bootstrap.sh`
     → `raw.githubusercontent.com/getyabby/yabby/main/bootstrap.sh`
     (and `install.sh`).
8. **Domain strings:**
   - `bordersquirrel.io` → `getyabby.com` in `docs/site/CNAME`,
     `docs/site/_config.yml` (url), `docs/site/_config.yml`
     footer link (if applicable).
   - Do NOT rewrite CHANGELOG history entries that mention
     `bordersquirrel.io`.
9. **Docker image tags:**
   - `opendeclawed/prompt-shield:dev` → `yabby/prompt-shield:dev`
     in `docker-compose.yml` and `prompt-shield/Dockerfile` +
     `prompt-shield/README.md`.
   - Also update the `tests/test_scan_images.py` filter which
     skips `opendeclawed/`-prefixed images: change to `yabby/`.
   - `docker exec opendeclawed-openclaw-gateway-1` in SECURITY.md
     → note that docker-compose sets the project name, which will
     now default to `yabby-openclaw-gateway-1`. Update the example.
10. **Python project metadata:**
    - `pyproject.toml` `name = "opendeclawed"` → `name = "yabby"`.
    - `prompt-shield/pyproject.toml`
      `name = "opendeclawed-prompt-shield"` →
      `name = "yabby-prompt-shield"`.
    - `prompt-shield/app/main.py`
      `FastAPI(title="opendeclawed-prompt-shield", ...)` →
      `FastAPI(title="yabby-prompt-shield", ...)`.
11. **zsh aliases:**
    - `dotfiles/.zshrc`: `od-*` → `yb-*`, `OPENDECLAWED_DIR` →
      `YABBY_DIR`, `~/opendeclawed` default → `~/yabby`.
12. **CI workflows:**
    - `.github/workflows/release.yml` line 104:
      `printf "## OpenDeclawed v%s\n\n" "$VERSION"` →
      `printf "## yabby v%s\n\n" "$VERSION"`.
    - `.github/workflows/ci.yml`, `pages.yml` — check for any
      `gofastercloud` or `opendeclawed` hardcoded refs and
      rename.
    - `.github/dependabot.yml` — verify nothing hardcoded.
    - `.github/ISSUE_TEMPLATE/*.md`, PR template (if any) —
      update path refs.
13. **Add a migration helper script
    `scripts/migrate-from-opendeclawed.sh`** (new file, not a
    rename): one-shot, idempotent, runs on Dave's Mini to:
    - `launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.opendeclawed.*.plist`
      for every label
    - `mv ~/.opendeclawed ~/.yabby` (only if `~/.yabby` doesn't
      already exist)
    - `mv ~/Library/Logs/opendeclawed ~/Library/Logs/yabby`
    - `rm ~/Library/LaunchAgents/com.opendeclawed.*.plist`
    - `rm -f /Library/LaunchDaemons/com.opendeclawed.iogpu-cap.plist`
      (sudo)
    - re-run `scripts/install-launchd.sh` against the new labels
    - `cd ~/yabby && docker compose down && docker compose up -d`
      (full recreate so new image tags, new project name land)
    - Refuse to run unless `$USER` === Dave and a confirmation
      flag is passed.
14. **Update CHANGELOG:** add `## [0.7.0] — Renamed to yabby`
    section under `[Unreleased]`. Bump `pyproject.toml` version
    to `0.7.0`. The auto-release workflow will tag it on merge.

**Verification:**
- `rg -i 'opendeclawed'` on the branch should return ZERO hits
  outside of: (a) historical CHANGELOG entries dated pre-rename,
  (b) the migration script's own `opendeclawed` references (it's
  migrating FROM that name), (c) the new
  `[0.7.0] — Renamed to yabby` CHANGELOG entry describing the
  change.
- `rg 'OPENDECLAWED_'` should return zero hits.
- `rg 'gofastercloud'` should return zero hits.
- `rg 'bordersquirrel'` should return only historical CHANGELOG
  hits.
- `rg 'ODC|\bodc\b'` should return zero hits (was already zero).
- Shellcheck, python syntax, pytest all green in CI.
- **Do not merge yet.** This branch is the rename diff; it
  merges AFTER the repo is renamed (Stage 6), otherwise the
  merge URL embeds the old slug.

**Rollback:** Delete the branch. No infra has moved yet.

### Stage 4 — Dress-rehearse the migration script on a throwaway snapshot

**Goal:** Prove the migration script works before running it on
the real `~/.opendeclawed/`.

**Preconditions:** Stage 3 branch is up but not merged. Current
`~/.opendeclawed/` is snapshotted (restic backup is fine).

**Work items:**
- Copy `~/.opendeclawed/` to `~/.opendeclawed.test.bak/` via
  `rsync -a`.
- Run `scripts/migrate-from-opendeclawed.sh --dry-run` — verify
  the output lists every expected operation.
- Run the script against a forked test home dir (use
  `HOME=/tmp/fake-home bash scripts/migrate-from-opendeclawed.sh`
  after seeding `/tmp/fake-home/.opendeclawed/` from the rsync
  copy).
- Verify the fake home has `.yabby/` with identical contents, no
  `.opendeclawed/`.

**Verification:** `diff -r ~/.opendeclawed.test.bak /tmp/fake-home/.yabby`
is empty.

**Rollback:** trivial — nothing real touched.

### Stage 5 — Human-readable sanity pass

**Goal:** Catch any dumb find/replace regressions before they
become permanent.

**Preconditions:** Stage 3 branch pushed, CI green, Stage 4
validated.

**Work items:**
- Read the rendered README on the branch. Does the "one-line
  what this is" still make grammatical sense with "yabby"
  substituted in?
- Read `docs/prompt-shield-architecture.md` — any places where
  the word "OpenDeclawed" was doing semantic work (e.g.,
  "OpenDeclawed-specific" as a disambiguation from OpenClaw)?
  Verify the rewritten line still reads correctly.
- Grep for accidental damage:
  `rg '\byab\b|\byabby-yabby\b|yabbyyabby'` — these would be
  double-replace bugs.
- Walk the `docs/site/*.md` files in a browser preview (Jekyll
  locally, or just eyeballing the rendered markdown on the
  branch PR).
- Verify `dotfiles/.zshrc` still parses (`zsh -n dotfiles/.zshrc`).

**Verification:** No grammatical train wrecks. No double-rename
bugs.

**Rollback:** additional commits on the branch.

### Stage 6 — Repo rename + org transfer (the point of no return)

**Goal:** Move `gofastercloud/opendeclawed` to `getyabby/yabby`.
After this, every existing clone, CI webhook, GHCR tag, and
GitHub Pages URL starts auto-forwarding.

**Preconditions:** Stages 0–5 done. Branch `feat/rename-to-yabby`
is green on CI. Dave has a 30-minute window where he won't
interrupt it.

**Work items:**
1. **Transfer** `gofastercloud/opendeclawed` → `getyabby` org
   (GitHub Settings → Transfer ownership). This step moves
   ownership BEFORE the rename so the package namespace follows
   cleanly.
2. **Rename** `getyabby/opendeclawed` → `getyabby/yabby`
   (Settings → Rename).
3. **Update** `git remote set-url origin git@github.com:getyabby/yabby.git`
   on Dave's laptop.
4. **Update branch protection** on the transferred repo (rules
   usually survive transfer; verify).
5. **Update webhooks** — any external service that posts to the
   old slug (probably none, but check Settings → Webhooks).
6. **Recreate repo secrets** if any Actions secrets didn't
   survive the transfer (most do; verify `gh secret list`).
7. **Verify GHCR packages** auto-migrated to
   `ghcr.io/getyabby/*`. Note: any pre-existing
   `ghcr.io/gofastercloud/*` images STAY there until deleted —
   GitHub does not move them. This is fine; the project has not
   yet published GHCR images under this repo (Prompt Shield is
   the first, and it's not yet pushed).
8. **Merge the rename branch** via `gh pr merge --squash --admin`
   on the new repo. The auto-release workflow tags `v0.7.0`.

**Verification:**
- `gh repo view getyabby/yabby` works.
- `gh repo view gofastercloud/opendeclawed` shows the redirect
  notice.
- `git fetch origin` on Dave's laptop works after the remote
  update.
- The v0.7.0 release fires with release notes titled
  `## yabby v0.7.0`.

**Rollback:**
- Within the GitHub 30-day forward grace, you can rename back
  (`getyabby/yabby` → `getyabby/opendeclawed` → transfer back
  to `gofastercloud`). Messy but possible.
- After 30 days or if someone claims `gofastercloud/opendeclawed`
  in the interim: rollback is effectively impossible. This is
  the commit point.

### Stage 7 — Execute migration on Dave's local install

**Goal:** Make Dave's Mini the first working yabby install.

**Preconditions:** Stage 6 merged. v0.7.0 tag fired.

**Work items:**
1. `git pull` the renamed repo.
2. Stop services: `bash scripts/stop.sh`.
3. `launchctl bootout` every old `com.opendeclawed.*` job (the
   migration script does this, but verify with
   `launchctl list | grep -E 'opendeclawed|yabby'`).
4. Run `bash scripts/migrate-from-opendeclawed.sh`.
5. Update `~/.yabby/secrets.env` to replace the old
   `CLOUDFLARE_ZONE_ID` with the new `getyabby.com` zone ID
   captured in Stage 1.
6. Re-run `bash scripts/install-launchd.sh` to install the
   new-labelled plists.
7. Re-run the wizard ONLY IF necessary — the wizard should be
   idempotent and detect `~/.yabby/.env` as already set up. If
   it wants to re-provision Cloudflare Tunnels, say yes, accept
   a new `yabby-blog` tunnel name, and let it write the new
   `CLOUDFLARE_TUNNEL_TOKEN` to secrets.env. Delete the old
   `opendeclawed-blog` tunnel from Cloudflare after confirming
   the new one is green.
8. `bash scripts/start.sh`.
9. Point the Ghost blog (if configured) at `blog.getyabby.com`
   via the new tunnel route. Update `GHOST_URL` in
   `~/.yabby/secrets.env` accordingly. Re-run
   `scripts/ghost-setup.sh` to update the blog footer "Powered
   by" link.

**Verification:**
- `bash scripts/health-check.sh` — all green.
- `launchctl list | grep com.yabby` lists every expected job.
- `docker ps` shows containers under the `yabby-*` project name
  (or whatever `COMPOSE_PROJECT_NAME` resolves to — docker-compose
  derives it from the directory name by default, so make sure
  the project checkout dir is `~/yabby/` not `~/opendeclawed/`).
- Send a test email via `scripts/test-resend-e2e.sh` with
  `RESEND_DOMAIN=getyabby.com`.
- Post a test blog entry — confirm it lands at
  `https://blog.getyabby.com`.
- Trigger a manual Telegram ping via
  `scripts/health-check.sh --force-notify`.
- Run `bash tests/verify-shield-integration.sh` — all 9 sections
  must pass under the new paths.

**Rollback:** restore `~/.opendeclawed/` from the restic snapshot,
`git checkout` the pre-rename commit, `bash scripts/install-launchd.sh`.
The old GitHub URL forwards, so the checkout still works.
Expensive but possible within the 30-day GitHub grace.

### Stage 8 — GitHub Pages + custom domain flip

**Goal:** `https://getyabby.com` serves the Jekyll site.

**Preconditions:** Stage 6 merged (so `docs/site/CNAME` already
contains `getyabby.com`).

**Work items:**
1. In Cloudflare (`getyabby.com` zone): add
   `CNAME getyabby.com → getyabby.github.io` (or the appropriate
   apex CNAME flattening depending on Cloudflare's setup — Pages
   uses `CNAME www` + flattening at apex).
2. Wait for DNS propagation + GitHub Pages' own TLS provisioning
   (can take 10–60 min).
3. In `getyabby/yabby` → Settings → Pages → Custom domain: set
   `getyabby.com`, enable Enforce HTTPS once the cert provisions.
4. Verify `curl -I https://getyabby.com` returns 200.
5. In the bordersquirrel.io Cloudflare zone: set up a Page Rule
   (per Q6 recommendation):
   `https://bordersquirrel.io/* → https://getyabby.com/$1` with
   301 status. Leave the rest of the zone intact.

**Verification:** `curl -IL https://bordersquirrel.io/` follows
the redirect to `https://getyabby.com/` and 200s.

**Rollback:** revert DNS.

### Stage 9 — Resend domain cutover

**Goal:** All email send/receive runs through `getyabby.com`.

**Preconditions:** Stage 1 (Resend domain verification) green.
Stage 7 done (local wizard has `RESEND_DOMAIN=getyabby.com`).

**Work items:**
1. Confirm inbound polling on `~/.yabby/inbox/new/` picks up mail
   sent to any `@getyabby.com` address. (The Resend inbound API
   is domain-filtered by the verified sending domain.)
2. Update any outbound `RESEND_FROM` defaults — search `scripts/`
   for hardcoded `@bordersquirrel.io` (should be none; they live
   in `secrets.env`).
3. After 48 hours of clean operation, remove `bordersquirrel.io`
   from Resend dashboard. This is the point where the old domain
   is no longer functional for email.

**Verification:** `scripts/test-resend-e2e.sh` round-trips a
message through `getyabby.com`.

**Rollback:** re-add `bordersquirrel.io` to Resend, re-verify,
revert `~/.yabby/secrets.env`.

### Stage 10 — Cleanup, documentation, public sign

**Goal:** Ship it as public-ready.

**Preconditions:** Stages 1–9 green.

**Work items:**
- Delete any `ghcr.io/gofastercloud/*` packages that are now
  orphaned (only if Dave published any — this project hasn't
  yet, so likely a no-op).
- Delete the `opendeclawed-blog` Cloudflare Tunnel (replaced by
  `yabby-blog`).
- Delete unused DNS records in the bordersquirrel.io zone,
  leaving only the redirect Page Rule.
- Update Dave's local zshrc / shell history / tmux config / any
  personal dotfiles outside the repo.
- Tag `v0.7.0` release notes mention: "This release renames the
  project. Existing installs: run
  `scripts/migrate-from-opendeclawed.sh`." Since there are no
  external users, this is ceremonial.
- Write a one-paragraph "why we renamed" section in README or
  `docs/site/about.md` for posterity.
- Update CLAUDE.md's `# CLAUDE.md — OpenDeclawed` header →
  `# CLAUDE.md — yabby`.
- Archive this plan file by renaming it to
  `docs/rename-to-yabby-completed-2026-MM-DD.md` once done
  (retains the history of the move).

**Verification:** `rg -i opendeclawed` returns only (a)
historical CHANGELOG, (b) the completed plan doc, (c) the
migration script. Nothing else.

## "Don't forget" checklist

Flat list of the things that are easy to miss because they live
outside the hot code paths:

- [ ] `.github/ISSUE_TEMPLATE/bug_report.md` — path references to
      `~/.opendeclawed/logs/`
- [ ] `.github/ISSUE_TEMPLATE/feature_request.md`
- [ ] `.github/dependabot.yml`
- [ ] `.github/workflows/release.yml` — the literal
      `"## OpenDeclawed v%s"` string
- [ ] `.github/workflows/ci.yml`
- [ ] `.github/workflows/pages.yml`
- [ ] `CODEOWNERS` (if exists — none currently)
- [ ] PR template (if exists)
- [ ] Commit message conventions in CLAUDE.md / CONTRIBUTING.md
- [ ] README badges (CI badge URL embeds the repo slug)
- [ ] `docs/site/CNAME` (PR #32 landed this — points at
      `bordersquirrel.io`)
- [ ] `docs/site/_config.yml` → `title`, `url`,
      `gh_edit_repository`, `footer_content`, `aux_links`
- [ ] `docs/site/_includes/head_custom.html` — favicon, OG tags,
      may embed the name
- [ ] `docs/site/*.md` body content
- [ ] `docs/v0.6.0-test-plan.md` → launchd label checklist
- [ ] `docs/prompt-shield-architecture.md` — references to
      `opendeclawed/prompt-shield:dev`
- [ ] `prompt-shield/app/main.py` — FastAPI `title` metadata
- [ ] `tests/verify-shield-integration.sh` — `opendeclawed-*`
      container names in probe logic
- [ ] `tests/E2E-TEST-PLAN.md` → launchd + path references (58
      hits alone)
- [ ] `tests/verify-schedule.sh`, `tests/verify-cron-execution.sh`
- [ ] `tests/test_wizard.py`, `tests/test_ghost_setup.py`,
      `tests/test_scan_images.py` (the latter hardcodes the
      `opendeclawed/` prefix filter for locally-built images)
- [ ] `openclaw/workspace/SOUL.md` — the agent's own prompt has
      "OpenDeclawed" in it
- [ ] `openclaw/workspace/TOOLS.md` — updated in v0.6.4 for the
      weather skill; re-sweep for the rename
- [ ] `openclaw/openclaw.json` — check for OpenDeclawed refs in
      descriptions
- [ ] `openclaw/skills/*/SKILL.md` — especially
      `openclaw/skills/post-blog/SKILL.md`
- [ ] `openclaw/skills/send-email/scripts/send-email.sh`,
      `openclaw/skills/calendar/scripts/list-calendar.sh`,
      `openclaw/skills/post-blog/scripts/post-blog.sh`
- [ ] Ghost blog footer HTML in `scripts/ghost-setup.sh`
      ("Powered by <a href=...>OpenDeclawed</a>")
- [ ] `scripts/test-cf-tunnel.sh` — `opendeclawed-test-$$`
      prefix
- [ ] `scripts/restore.sh` tmp dir prefix `opendeclawed-restore-`
- [ ] `LICENSE` — copyright holder line
- [ ] `Brewfile` comment header
- [ ] `Dockerfile` (prompt-shield) image tag
- [ ] `dotfiles/.tmux.conf`, `dotfiles/.zshrc`
- [ ] `macos/defaults.sh` header
- [ ] `pyproject.toml` AND `prompt-shield/pyproject.toml` (two
      files, both have `name = "opendeclawed..."`)
- [ ] `prompt-shield/README.md` title + build commands
- [ ] `configs/searxng-settings.yml`, `configs/blocky-config.yml`,
      `configs/seed.example.json`, `configs/radicale-users.example`,
      `configs/feeds.example.opml`, `configs/egress-firewall.sh`
- [ ] `systemd/*.service` and `*.timer` unit files (rename file
      AND content)
- [ ] `launchd/com.opendeclawed.iogpu-cap.plist.template` (rename
      file AND content)
- [ ] Auto-memory files under
      `~/.claude/projects/-Users-dave-Code-projects-opendeclawed/`
      — the project dir itself will need renaming, which Claude
      Code tracks by absolute path. Plan for a manual memory
      re-home.
- [ ] Any open GitHub issues — at time of planning there are
      none mentioned in the task, but verify with `gh issue list`

## Post-rename validation test plan

Modelled on `docs/v0.6.0-test-plan.md`. Every item must pass
before declaring the rename done.

### Cold start
- [ ] `bash scripts/reset-local-state.sh` cleanly removes every
      `com.yabby.*` agent and no `com.opendeclawed.*` remnants
      exist
- [ ] Fresh `bash scripts/install-launchd.sh` installs every
      plist under the new label
- [ ] `launchctl list | grep com.yabby` lists exactly the
      expected set (no zero-exit stragglers)
- [ ] `bash scripts/start.sh` boots the Docker stack cleanly,
      mlx-vlm comes up under `com.yabby.mlx-vlm`
- [ ] `bash scripts/health-check.sh` — all checks green

### Paths
- [ ] `~/.yabby/` exists with `secrets.env` (mode 0600), `.env`,
      `radicale/data`, `inbox/new`, `state/`, `logs/`
- [ ] `~/.opendeclawed/` does NOT exist (verify with
      `ls -la ~ | grep -i open`)
- [ ] `~/Library/Logs/yabby/` exists; `~/Library/Logs/opendeclawed/`
      does not
- [ ] `ls ~/yabby/` is the project checkout (or Dave's chosen
      path)

### Env vars
- [ ] `env | grep OPENDECLAWED_` returns empty
- [ ] `env | grep YABBY_` returns the expected set
- [ ] `docker compose config` resolves every env-var fallback
      without errors

### Prompt Shield (v0.6.x invariants must still hold)
- [ ] `tests/verify-shield-integration.sh` — 9/9 pass under new
      paths
- [ ] No `bot[0-9]+` matches in Shield container logs (v0.6.1
      regression guard)
- [ ] Steady-state Shield overhead still under 500 ms (v0.6.2
      regression guard)

### External services
- [ ] Send test email:
      `RESEND_DOMAIN=getyabby.com bash scripts/test-resend-e2e.sh`
      — passes
- [ ] Receive test email: send to `test@getyabby.com`, verify
      `.eml` lands in `~/.yabby/inbox/new/` within 90 seconds
- [ ] Cloudflare Tunnel for blog:
      `curl -I https://blog.getyabby.com` returns 200
- [ ] GitHub Pages: `curl -I https://getyabby.com` returns 200
      with valid TLS
- [ ] `curl -IL https://bordersquirrel.io` redirects to
      `https://getyabby.com` (if Q6=b chosen)
- [ ] Telegram alerts: trigger a manual
      `scripts/health-check.sh --force-notify` and confirm bot
      delivers

### Repo + CI
- [ ] `gh repo view getyabby/yabby` returns 200
- [ ] `gh repo view gofastercloud/opendeclawed` shows the forward
- [ ] New push to `main` triggers `ci.yml`, `pages.yml`,
      `release.yml` — all pass
- [ ] `v0.7.0` release notes start with "## yabby v0.7.0"

### Skills + cron
- [ ] `tests/verify-cron-execution.sh` canary green
- [ ] Weather skill probe (the one that surfaced task #41) still
      returns `london: ☀️ +12°C` under new labels
- [ ] All migrated openclaw cron jobs run on schedule and produce
      expected output

### Agent persona
- [ ] The openclaw agent, when asked "what are you?", no longer
      says "OpenDeclawed" (check `openclaw/workspace/SOUL.md` —
      this is prompt content, not code, and will matter)

### Restic
- [ ] `restic snapshots` shows the latest snapshot under the new
      `~/.yabby` paths
- [ ] `bash scripts/restore.sh --dry-run` resolves the new paths
      correctly

### Done criteria
- [ ] `rg -i 'opendeclawed' | grep -v CHANGELOG | grep -v rename-to-yabby-completed`
      returns ZERO results
- [ ] Dave has a 24-hour uninterrupted green health-check window
- [ ] Plan file renamed to `docs/rename-to-yabby-completed-YYYY-MM-DD.md`
