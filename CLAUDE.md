# CLAUDE.md — OpenDeclawed

Project-specific guidance for Claude Code working in this repo.
For user-facing docs, start with [README.md](README.md) and
[CONTRIBUTING.md](CONTRIBUTING.md) — this file only covers what
Claude needs to know that isn't already documented for humans.

## What this is (one line)

A one-command installer that stands up a hardened local AI agent
stack on Apple Silicon: mlx-vlm + Gemma 4 26B-A4B, Resend mail,
Radicale CalDAV, SearXNG, Blocky DNS, Tailscale, restic.
**Target hardware: Apple Silicon, 24 GB+ unified memory, macOS 14+.**
(The 24 GB floor is real — the KV cache for our ~20k-token agent
prompts will not fit in 16 GB even with TurboQuant compression.)

## Branch workflow (strict)

```
feature/*  →  development  →  main  (= release, auto-tagged on merge)
```

- **Never commit directly to `main` or `development`.** Both are
  GitHub-protected. Dave is admin bypass on `main`; external PRs
  need a review.
- Every push to `main` runs `.github/workflows/release.yml`, which
  reads `version` from `pyproject.toml`, extracts the matching
  `## [X.Y.Z]` section from `CHANGELOG.md`, and creates an annotated
  tag + GitHub Release. **Release PRs to `main` MUST bump both the
  version and the changelog**, or the workflow fails loudly.
- Docs-only pushes to `main` can skip the release with
  `[skip release]` in the commit message, but that's rare —
  CHANGELOG entries are how users find out what happened.
- Feature PRs target `development`, not `main`.

Full workflow details: [CONTRIBUTING.md](CONTRIBUTING.md).

## Load-bearing design decisions

These aren't preferences — changing them will break things. When
suggesting refactors, read these first.

**Inference backend: mlx-vlm.server with TurboQuant 3-bit KV.**
We migrated off Ollama in v0.4.0. mlx-vlm is specifically chosen
because it's the only mlx `.server` binary that exposes `--kv-bits`
and `--kv-quant-scheme` flags. Without TurboQuant compression,
Gemma 4 26B-A4B's fp16 KV cache OOMs Metal during prefill on our
~20k-token agent prompts. The production flags
(`--kv-bits 3 --kv-quant-scheme turboquant`) are baked into the
`com.opendeclawed.mlx-vlm` launchd plist ProgramArguments — they
are load-bearing, not optional. Full baselines in
[docs/performance.md](docs/performance.md). Full migration story in
[tests/skill-bench/RECOMMENDATION-2026-04-10.md](tests/skill-bench/RECOMMENDATION-2026-04-10.md).

Two upstream bugs are patched locally by
`scripts/apply-mlx-patches.sh` — see `docs/upstream-prs/` for
PR-ready drafts. `install.sh` applies them idempotently after
`uv tool install mlx-vlm`. A third local patch vendors
[Blaizzy/mlx-vlm#995](https://github.com/Blaizzy/mlx-vlm/pull/995)
for prompt prefix caching (~24× warm-turn speedup).

**Email via Resend for both directions.** No local MTA. Outbound
goes through the Resend REST API (`POST /emails`, DKIM signed).
Inbound goes through Resend's receive pipeline —
`scripts/resend-inbound-poll.sh` polls `GET /emails/receiving`
every 5 minutes via launchd. New messages are written as maildir
`.eml` files under `~/.opendeclawed/inbox/new/`. Do NOT suggest
adding Stalwart, Postfix, OpenSMTPD, IMAP, SMTP relay, or port 25.
Residential IPs are on Spamhaus PBL; self-hosted mail is out of
scope and will stay that way.

**Radicale for CalDAV only, read-only from upstream providers via
iCal URLs.** No OAuth, no CalDAV sync credentials for iCloud /
Google / M365. The wizard materialises `~/.config/vdirsyncer/config`
from collected iCal URLs and creates target collections on Radicale
via `MKCALENDAR` at install time. Auth is htpasswd/bcrypt with
`rights = owner_only`.

**Secrets in `~/.opendeclawed/secrets.env` (mode 0600), NOT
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
- **mlx-vlm.server binds `127.0.0.1:11435` only** — never `0.0.0.0`.
  Gateway container reaches it via `host.docker.internal:11435`
  through an egress-firewall allow rule.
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
- **Config directory: `~/.opendeclawed/`** — never anywhere else.
- **`OPENDECLAWED_DIR` is auto-detected** by every script via
  `cd -- "$(dirname -- "${BASH_SOURCE[0]}")"/.. && pwd`. Don't
  hardcode absolute paths.
- **Secrets live in `secrets.env`**, not environment variables
  baked into files. Scripts source via
  `set -a; source ~/.opendeclawed/secrets.env; set +a`.
- **The `openclaw cron` path is preferred over launchd for
  LLM-invoking jobs** (v0.4.0 migration — see `wizard.py::step_register_cron_jobs`).
  Each cron job runs with `--session isolated --light-context`.
  launchd is still used for non-LLM jobs (health-check, backup,
  inbound mail poll, start.sh).

## Where to look

- **Current state / what shipped when**: `CHANGELOG.md`
- **Architecture + design decisions for humans**: `README.md`
- **Branch workflow, PR discipline, testing expectations**: `CONTRIBUTING.md`
- **Security model, CVE history, threat model**: `SECURITY.md`
- **Upstream attribution, license compatibility**: `THANKS.md`
- **mlx-vlm performance baselines + memory math**: `docs/performance.md`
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
  job (`com.opendeclawed.update`): it runs `git pull` to fetch
  reviewed pin updates, re-runs `scripts/install-launchd.sh` to
  re-pin, and does a rolling restart. A human (or at least a
  reviewed PR) sits between every upstream image push and the
  running stack. Combined with the 14-day age gate on dependencies,
  this is the project's standing answer to "how do we stay current
  without auto-merging supply-chain attacks." If a contributor
  proposes adding watchtower or `restart: unless-stopped` with
  floating tags, push back hard and link to this section.
