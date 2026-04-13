# CLAUDE.md — yabby

Project-specific guidance for Claude Code working in this repo.
For user-facing docs, start with [README.md](README.md) and
[CONTRIBUTING.md](CONTRIBUTING.md) — this file only covers what
Claude needs to know that isn't already documented for humans.

## What this is (one line)

A one-command installer that stands up a hardened local AI agent
stack on Apple Silicon: dual mlx-lm servers (Qwen3-8B tool model +
Qwen3.5-9B reasoning model), Resend mail, Radicale CalDAV, SearXNG,
Blocky DNS, Tailscale, restic.
**Target hardware: Apple Silicon, 24 GB+ unified memory, macOS 14+.**
(The 24 GB floor is real — both models loaded simultaneously consume
~10 GB of weights, leaving ~10 GB for KV caches + system overhead.)

## Branch workflow (strict)

```
feature/*  →  main  (= release, auto-tagged on merge when version bumped)
```

`main` is the only long-lived branch. Feature branches PR directly
to `main`. Branch protection requires all four CI checks
(`lint-and-secrets`, `shellcheck`, `python-syntax`, `pytest`), 1
review for external contributors, linear history, and blocks force
push + direct push. Dave has admin bypass on `main` and self-merges
own PRs via `gh pr merge --squash --admin --delete-branch` once CI
is green.

Every merge to `main` runs `.github/workflows/release.yml`, which
reads `version` from `pyproject.toml`, extracts the matching
`## [X.Y.Z]` section from `CHANGELOG.md`, and creates an annotated
tag + GitHub Release. **Feature PRs that don't bump the version
MUST include `[skip-release]` in the PR title** (exact sigil,
square brackets + hyphen) or release.yml will fail looking for a
changelog section that doesn't exist. Feature-pack releases work by
merging N `[skip-release]` PRs, then opening one final release PR
that bumps version + rolls up the changelog.

Full workflow details: [CONTRIBUTING.md](CONTRIBUTING.md).

### Why we dropped development

Before v0.4.5 the flow was `feature → development → main` with both
branches protected. It got dropped on 2026-04-11 for concrete
reasons, not taste:

- **Drift cost was paid, benefit never was.** For four consecutive
  releases (v0.4.1, v0.4.2, v0.4.3, v0.4.4) the release PR
  required manual reconciliation — `development` never received
  the `pyproject.toml` version bump or the CHANGELOG section, so
  every release needed a `git checkout origin/main -- pyproject.toml
  CHANGELOG.md` dance to unbreak the drift. Meanwhile `development`
  never once served its nominal purpose of batching features for
  staging. Four paid costs, zero captured benefits.
- **Double branch protection is a maintenance tax.** Two sets of
  required checks, two sets of rules to keep in sync, two places a
  contributor can get confused about the base branch.
- **External contributors don't need it.** Every other public OSS
  project on GitHub takes PRs directly against `main` with branch
  protection doing the gatekeeping. There is nothing `development`
  added for that audience that `main` protection doesn't already.
- **Main-only flow maps cleanly onto release PRs.** Feature PRs
  carry `[skip-release]`, the final release PR bumps version +
  changelog. No parallel-branch reconciliation. No "which branch is
  ahead of which" confusion.

If a future agent or contributor proposes reintroducing a
`development` branch: push back. The drift problem is a
specification of the staging-branch pattern, not a bug in our
particular implementation of it. Solo maintainer + occasional
contributors + automated release-on-merge is the wrong shape for a
staging branch.

## Load-bearing design decisions

These aren't preferences — changing them will break things. When
suggesting refactors, read these first.

**Inference backend: dual mlx_lm.server instances with 3-bit KV.**
We migrated off Ollama in v0.4.0 (initially to mlx-vlm, then to
mlx-lm). Two `mlx_lm.server` processes run simultaneously:

| Role | Model | HF ID | Port | Weights |
|---|---|---|---|---|
| Tool model | Qwen3-8B | `mlx-community/Qwen3-8B-4bit` | 11435 | 4.3 GB |
| Reasoning model | Qwen3.5-9B | `mlx-community/Qwen3.5-9B-4bit` | 11436 | 5.6 GB |

Total: ~10 GB weights, both loaded simultaneously, leaves ~10 GB for
KV caches on 24 GB hardware. Qwen3-8B scores 86% on tool calling
(vs Qwen3.5-9B's 60%) — better at knowing when NOT to call tools.
Qwen3.5-9B is better at long-form generation (blog, digest, wiki).

mlx-lm was chosen over mlx-vlm because it has better tool-call
parsers (12 built-in including glm47, qwen3_coder), native prompt
prefix caching (LRU, byte-budget), and concurrent decode + prompt
batching. KV cache quantization is exposed via a local patch that
adds the `--kv-bits` CLI flag (~30 lines, exposes existing library
functionality). The production flags (`--kv-bits 3`) are baked into
the `com.yabby.mlx-lm-tool` and `com.yabby.mlx-lm-reason` launchd
plist ProgramArguments — they are load-bearing, not optional. Full
baselines in [docs/performance.md](docs/performance.md). Full
migration story in
[tests/skill-bench/RECOMMENDATION-2026-04-10.md](tests/skill-bench/RECOMMENDATION-2026-04-10.md).

One upstream patch is carried locally by
`scripts/apply-mlx-patches.sh`: the `--kv-bits` CLI flag for
`mlx_lm.server` (~30 lines, exposes the existing library KV
quantization to the server CLI). `install.sh` applies it
idempotently after `uv tool install mlx-lm`. The three previous
mlx-vlm patches (Gemma 4 parser fix, streaming tool-call
suppression, prompt prefix caching) are all dropped — mlx-lm
handles these natively.

**Email via Resend for both directions.** No local MTA. Outbound
goes through the Resend REST API (`POST /emails`, DKIM signed).
Inbound goes through Resend's receive pipeline —
`scripts/resend-inbound-poll.sh` polls `GET /emails/receiving`
every 5 minutes via launchd. New messages are written as maildir
`.eml` files under `~/.yabby/inbox/new/`. Do NOT suggest
adding Stalwart, Postfix, OpenSMTPD, IMAP, SMTP relay, or port 25.
Residential IPs are on Spamhaus PBL; self-hosted mail is out of
scope and will stay that way.

**Radicale for CalDAV only, read-only from upstream providers via
iCal URLs.** No OAuth, no CalDAV sync credentials for iCloud /
Google / M365. The wizard materialises `~/.config/vdirsyncer/config`
from collected iCal URLs and creates target collections on Radicale
via `MKCALENDAR` at install time. Auth is htpasswd/bcrypt with
`rights = owner_only`.

**Secrets in `~/.yabby/secrets.env` (mode 0600), NOT
Keychain.** Keychain was explicitly rejected: launchd jobs cannot
reliably unlock it in a headless session
(`errSecInteractionNotAllowed`). `install.sh` hard-requires
FileVault, which provides the at-rest encryption layer. See
[SECURITY.md](SECURITY.md) for the full rationale.
`wizard.py::store_remote_secret` is a deprecated no-op — every call
site also writes to `secrets.env` via `store_secret` / `append_env`,
which is what actually gets read.

**No ClawHub skills ever.** ClawHavoc supply-chain campaign (2026)
contaminated ~12% of the registry with macOS stealers. Tool policy
is deny-by-default; no `skill_install` calls allowed anywhere in
the codebase. PRs that add them will be closed without review.

**Generic by design.** Zero hardcoded domains, IPs, email
addresses, or usernames. The wizard asks for everything and writes
to `secrets.env` + `.env`. `configs/feeds.opml` is gitignored
(use `configs/feeds.example.opml` as the template). The only
personally-identifying content in the repo is `LICENSE` copyright
and the `authors` field in `pyproject.toml`.

## Security invariants (don't break these)

- **Minimum safe OpenClaw version: v2026.2.26** (CVE-2026-32922, CVSS 9.9)
- **Both mlx-lm.server instances bind `127.0.0.1` only** — tool model
  on port 11435, reasoning model on port 11436. Never `0.0.0.0`.
  Gateway container reaches them via
  `host.docker.internal:{11435,11436}` through egress-firewall allow
  rules.
- **All Docker images SHA256-pinned.** `scripts/install-launchd.sh`
  re-pins at deploy.
- **No externally exposed container ports.** The only public surface
  is the optional blog tunnel (cloudflared → Ghost → internal-only
  network). Port 25 is explicitly gone.
- **Every script starts with `set -euo pipefail`.** If you see one
  that doesn't, it's a bug.

## Testing

- **Unit tests**: `uv run pytest tests/ -v` — runs in CI on every
  PR. Fast (<1 s). Covers pure functions in `wizard.py`. Gate for
  all merges.
- **Integration smoke tests**: `scripts/test-*.sh` — not CI-gated
  (need live credentials and/or a running stack). Run locally when
  your change could plausibly break them.
- **Dress rehearsal**: `scripts/reset-local-state.sh` wipes local
  state and lets you re-run `install.sh` + `wizard.py --seed` to
  simulate a fresh install without rotating external credentials.
  See [docs/dress-rehearsal.md](docs/dress-rehearsal.md).

## Development conventions

Everything below is delta from `~/.claude/CLAUDE.md` (user-level).
If it conflicts with a user-level rule, user-level wins.

- **Python: `uv run` exclusively.** Never bare `python3` — the
  enforce-uv pre-commit hook blocks it. Use `uv add` / `uv sync`
  for deps, never `pip`.
- **Shell: bash 5+.** macOS system bash 3.2 is not supported.
  `bash -n` and `shellcheck --severity=error` are CI-gated.
- **Template variables use `${VAR}` syntax** (envsubst-compatible)
  everywhere — config files, shell scripts, Python f-strings that
  generate configs.
- **Config directory: `~/.yabby/`** — never anywhere else.
- **`YABBY_DIR` is auto-detected** by every script via
  `cd -- "$(dirname -- "${BASH_SOURCE[0]}")"/.. && pwd`. Don't
  hardcode absolute paths.
- **Secrets live in `secrets.env`**, not environment variables
  baked into files. Scripts source via
  `set -a; source ~/.yabby/secrets.env; set +a`.
## Scheduled work: `openclaw cron` is the default, launchd is the exception

**The rule (revised v0.7.9)**: two categories of scheduled work:

1. **Single-turn agent tasks** → **openclaw cron** (routed to the
   **tool model**, Qwen3-8B, port 11435). The agent reads data,
   classifies/summarises it in one turn, and delivers via Telegram.
   Examples: email triage, calendar summary, reading tool-results.
   Qwen3-8B's 86% tool-call accuracy handles these reliably.

2. **Multi-step generation pipelines** → **launchd** on the host
   (routed to the **reasoning model**, Qwen3.5-9B, port 11436).
   Tasks that need: feed fetching → prompt construction → LLM call →
   post-processing → delivery. These are Python-heavy scripts that
   orchestrate the full pipeline themselves. Examples: daily blog,
   news digest, advisory checks, vuln scans.

**Why the split**: The tool model (Qwen3-8B) excels at structured
tool calling but not long-form prose. The reasoning model
(Qwen3.5-9B) excels at generation but only scores 60% on tool
calls. Dedicated servers mean no model-swap latency and each model
is always warm for its workload.

**Why (original principle)**: Dave's stated principle is "no magic
happening outside the openclaw ecosystem if we can avoid it".
Concretely:

- Every parallel scheduled pipeline on launchd is a second place to
  look when something goes wrong. Unifying on openclaw cron means
  the agent's own diagnostics + delivery channels are the single
  source of truth for "what ran, what it produced, who got told".
- Delivery is free: openclaw cron already supports
  `delivery.channel: telegram` (and `email`, and `announce` to the
  workspace). A launchd pipeline that wants to Telegram has to
  hand-roll the curl invocation, source `secrets.env`, handle
  failure-vs-success modes, and risk dumping creds with
  `bash -x` (the project's single biggest no-no — see
  `feedback_no_trace_secrets.md`).
- Observability is free: the agent's session transcript, tool
  traces, and structured output are all captured in one place
  when the work runs inside a cron-triggered agent turn.
- Evolution is free: when the wizard or the schedule or the
  delivery target changes, the change is one `openclaw cron`
  field away, not a rewrite of a plist + a wrapper script + a
  delivery helper.

### What goes where

| Job | Runtime | Why |
|---|---|---|
| `com.yabby.mlx-lm-tool` / `mlx-lm-tool-restart` | **launchd** | Supervises the tool model (Qwen3-8B, :11435). openclaw cron can't run before it's up. |
| `com.yabby.mlx-lm-reason` / `mlx-lm-reason-restart` | **launchd** | Supervises the reasoning model (Qwen3.5-9B, :11436). Generation pipelines need it. |
| `com.yabby.start` | **launchd** | Boots the Docker stack at login. Pre-agent. |
| `com.yabby.health` | **launchd** | `scripts/health-check.sh` — system primitive probes, no LLM, no external data fetch. |
| `com.yabby.backup` | **launchd** | `restic` to external NVMe. System primitive. |
| `com.yabby.tailscale` | **launchd** | Mesh VPN. System primitive. |
| `com.yabby.update` | **launchd** | `scripts/update.sh` — updates the agent runtime itself. Can't run *from inside* the agent. |
| `com.yabby.scan-images` | **launchd** | Needs grype/yq/jq/docker (host-only). Writes results to `~/.yabby/tool-results/grype/`. Telegrams directly on delta. |
| `com.yabby.check-advisories` | **launchd** | Needs python3 (not in slim container). Polls CISA/MS-ISAC/HIBP/ACSC. Telegrams per-advisory. |
| `com.yabby.daily-blog` | **launchd** | Needs python3 + reasoning model (:11436). Publishes to Ghost, Telegrams post URL. |
| `com.yabby.news-digest` | **launchd** | Fetches digest-tier feeds, builds prompt, dispatches to reasoning model (:11436) for LLM generation, Telegrams result. Needs python3. |
| `com.yabby.wiki-compile` | **launchd** | Calls reasoning model (:11436) directly for multi-turn wiki page generation. Needs python3. Mon/Wed/Fri 04:00. |
| `email-prioritize` | **openclaw cron** | Single-turn: read inbox headers, classify, summarise. Uses tool model (:11435). |
| `calendar-summary` | **openclaw cron** | Single-turn: query Radicale, summarise events. Uses tool model (:11435). |
| `Container vuln scan` | **openclaw cron** | Agent reads `~/.yabby/tool-results/grype/` (written by launchd), summarises for operator. No exec. |
| `com.yabby.check-image-updates` | **launchd** | `docker manifest inspect` against upstream registries. Writes to `~/.yabby/tool-results/image-updates/`. Telegrams on updates found. |
| `Image update check` | **openclaw cron** | Agent reads image-updates + grype results, cross-references to recommend which updates resolve known CVEs. |

### What's still on launchd (deliberate exceptions)

- **`com.yabby.resend-inbound`** — polls Resend API every
  60s and drops `.eml` files into `~/.yabby/inbox/new/`
  where the `email-prioritize` cron entry then reads them. Not
  migrated: per-minute schedule sits below the openclaw cron
  agent turn cold-start cost (the agent would spend more time
  loading than polling), and a self-loop where an agent cron
  entry writes the input for a different agent cron entry
  introduces a consistency window openclaw has no visibility
  into. Keeping this on launchd treats the Resend poll as a
  system primitive feeding the agent, which matches the
  "launchd for things that have to run *around* the agent"
  rule. Revisit if openclaw cron ever grows native sub-minute
  scheduling with shared state.
- **`com.yabby.vdirsyncer-sync`** — runs the external
  `vdirsyncer` binary (not present inside the gateway container)
  every 15 min to pull iCal → Radicale. Not migrated: the
  agent would need either a bind-mount of the host binary + its
  `~/.config/vdirsyncer` config + the host Python runtime it's
  installed under, or a full reimplementation in a skill. Both
  are more invasive than the problem justifies. Deliberate
  exception under the "launchd is correct when the agent can't
  run the work" clause.

When adding any NEW scheduled work, it **must** default to openclaw
cron. If you think your new job needs launchd, stop and justify it
against the table above. If the justification is "the agent can't
run my work" (e.g. it has to run before the agent exists, or it's
supervising the agent itself), launchd is correct. Otherwise, use
openclaw cron.

## Where to look

- **Current state / what shipped when**: `CHANGELOG.md`
- **Architecture + design decisions for humans**: `README.md`
- **Branch workflow, PR discipline, testing expectations**: `CONTRIBUTING.md`
- **Security model, CVE history, threat model**: `SECURITY.md`
- **Upstream attribution, license compatibility**: `THANKS.md`
- **mlx-lm performance baselines + memory math**: `docs/performance.md`
- **mlx migration story + skill-bench raw data**: `tests/skill-bench/RECOMMENDATION-2026-04-10.md`
- **Non-interactive install seed schema**: `docs/seed-file.md`
- **Dress-rehearsal rebuild runbook**: `docs/dress-rehearsal.md`
- **Prompt prefix caching implementation notes**: `docs/prompt-cache/`
- **Upstream PR drafts we're carrying locally**: `docs/upstream-prs/`
- **Specialist-node (RPi5) satellite path**: `docs/specialist-nodes.md`

## Things that are intentionally out of scope

Pushback on these is expected, not optional:

- Cloud LLM providers
- Non-Apple-Silicon platforms (except the specialist-node Pi path)
- Anything requiring new inbound ports beyond the blog tunnel
- Anything requiring a GUI session (breaks headless launchd)
- ClawHub skills
- Self-hosted mail (Stalwart / Postfix / OpenSMTPD / port 25)
- Re-enabling Ollama as the Mini's inference backend (specialists
  still use it on separate hardware — that's different)
- **Watchtower or any auto-update-on-image-push tool.** SHA256 image
  pinning is a security invariant, not a preference. Auto-updating
  containers from upstream tags would (a) defeat the pin, (b) trust
  the upstream registry to never get compromised, and (c) deploy
  unreviewed image combinations to production. The supported update
  path is `scripts/update.sh`, which is already wired as a launchd
  job (`com.yabby.update`): it runs `git pull` to fetch reviewed pin
  updates, re-runs `scripts/install-launchd.sh` to re-pin, and does
  a rolling restart. A human (or at least a reviewed PR) sits between
  every upstream image push and the running stack. Combined with the
  14-day age gate on dependencies, this is the project's standing
  answer to "how do we stay current without auto-merging supply-chain
  attacks." **Image staleness monitoring** is handled by the host-side
  `scripts/check-image-updates.sh` (launchd, daily 04:00) which uses
  `docker manifest inspect` to compare pinned digests against upstream
  — no watchtower, no Docker socket mounts, no container needed.
