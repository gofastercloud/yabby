# Contributing to OpenDeclawed

Thanks for showing up. OpenDeclawed started as a personal project to
avoid renting an AI agent by the month, and grew into something useful
enough to share. Contributions are welcome but the scope is deliberately
narrow: a hardened, local-first AI agent stack for Apple Silicon.

Everything below is short. Please read it anyway.

## Branch workflow

One long-lived branch: **`main`**. Everything else is short-lived
feature branches (`feat/*`, `fix/*`, `refactor/*`, `docs/*`) that
open PRs directly against `main`.

```text
feature branch  →  main  (= release, auto-tagged on merge when version bumped)
```

`main` is GitHub-protected:

- **Required status checks**: `lint-and-secrets`, `shellcheck`,
  `python-syntax`, `pytest`. All four gate merges.
- **1 review required** for external contributor PRs.
- **Linear history** required (squash-merge or rebase-merge).
- **No force push, no deletion, no direct push.**
- **Conversation resolution** required before merge.

The maintainer (Dave) has **admin bypass** on `main` so own PRs can
self-merge via `gh pr merge --squash --admin --delete-branch` once
CI is green. External contributor PRs still need the 1 review.

### Release discipline

Every merge to `main` is **potentially** a release. The
`.github/workflows/release.yml` workflow triggers on push to `main`
and:

1. Reads `version` from `pyproject.toml`
2. Extracts the matching `## [X.Y.Z]` section from `CHANGELOG.md`
3. Creates an annotated tag `vX.Y.Z` and a GitHub Release

**Feature-pack release flow** (the common case): merge several
feature PRs with `[skip-release]` in the PR title (the commit title
release.yml looks at). None of them bump the version or touch
`CHANGELOG.md`. When the pack is complete, open one final release PR
that bumps `pyproject.toml` version AND adds a matching
`## [X.Y.Z] — YYYY-MM-DD` section rolling up everything that landed.
That PR, without the sigil, triggers release.yml and ships the tag.

**Docs-only and in-flight feature PRs MUST include `[skip-release]`
in the PR title** (exact form, square brackets + hyphen — that's the
sigil release.yml checks). Without it, release.yml will try to
auto-tag and fail because there's no matching changelog section.

### Why one branch and not two

We used to run `feature → development → main`. It earned its keep
for exactly zero releases and cost us manual reconciliation on four
consecutive ones (v0.4.1–v0.4.4): `development` never received the
version+changelog bump, so every release required a
`git checkout origin/main -- pyproject.toml CHANGELOG.md` dance to
unbreak the drift. For a solo maintainer with occasional
contributors, a staging branch is pure friction — no batching
benefit, double branch protection to keep in sync, and a trap for
anyone who forgets to rebase. Main-only flow maps feature PRs
cleanly onto release PRs via the `[skip-release]` sigil. Full
rationale in [CLAUDE.md](CLAUDE.md#why-we-dropped-development).

## Before you open a PR

1. **Read [SECURITY.md](SECURITY.md).** Anything that touches
   networking, credentials, tool policy, or the prompt-injection
   defences has a higher review bar. If you're changing any of those,
   say so in the PR description and flag the trade-offs.
2. **Open an issue first for anything non-trivial.** A quick "I want
   to do X because Y" conversation saves everyone time. One-line typo
   fixes can skip this.
3. **Branch from `main`.** Your PR base is `main`. If your PR
   isn't a release PR, put `[skip-release]` in the title so
   release.yml doesn't try to cut a tag for it.

## Scope

**In scope:**

- Bug fixes, especially anything that breaks a clean install
- Hardening improvements to the existing threat model
- Better wizard UX / clearer error messages
- New OpenClaw skills that fit the threat model (see "tool policy")
- Documentation: clarifying what's here, not selling what isn't
- Additional CalDAV / email / search providers that preserve the
  "local-first, private-by-default" property

**Out of scope:**

- **ClawHub skill integrations.** The 2026 ClawHavoc supply-chain
  campaign poisoned a significant fraction of the ClawHub registry.
  Tool policy is deny-by-default. No `skill_install` calls. No
  exceptions. This is not negotiable and PRs with ClawHub dependencies
  will be closed without review.
- **Non-Apple-Silicon platforms.** The project is MLX-heavy and
  Mac Mini oriented — a Linux port is welcome as a *fork*, not as
  upstream churn. The specialist-node path supports Raspberry Pi
  satellites; that's the one exception.
- **Cloud LLM providers.** Local inference is an architectural
  constraint, not a preference.
- **Anything that breaks headless launchd operation.** Every feature
  must work when nobody is signed in and there is no GUI.
- **Features that require opening inbound ports beyond what's already
  here.** The only public surface is the blog tunnel (Cloudflare);
  port 25 is explicitly gone and will not come back.
- **Watchtower or any other auto-update-on-image-push tool.** SHA256
  image pinning is a security invariant. The supported update path
  is `scripts/update.sh` (already wired as a launchd job
  `com.opendeclawed.update`), which runs `git pull` to fetch
  reviewed pin updates and then re-pins via `install-launchd.sh`.
  See `CLAUDE.md` for the full reasoning.
- **New launchd plists for work the agent could do itself.** The
  default scheduler for any new work that fetches external data,
  touches the LLM, or produces operator-visible results is
  **`openclaw cron`**, not launchd. launchd is reserved for system
  primitives that have to run *around* the agent (the runtime
  supervisor itself, boot, health checks, backups, the mesh VPN,
  updates). If you think your new job needs a launchd plist, stop
  and justify it against the `CLAUDE.md § Scheduled work` table.
  The principle is "no magic outside the openclaw ecosystem". See
  also the existing `wizard.py::step_register_cron_jobs` pattern
  and the `cron.delivery.channel` mechanism that ships results to
  Telegram / email for free.

## Code style

- **Shell**: `#!/usr/bin/env bash`, `set -euo pipefail`, bash 5+
  (macOS system bash 3.2 is not supported — the Brewfile adds
  `brew "bash"`). `bash -n` must pass. `shellcheck --severity=error`
  must pass. Warnings are tolerated.
- **Python**: `uv run` for everything. Never bare `python3` — CI hooks
  block it. Use `httpx` for HTTP, `rich` for terminal output. No new
  runtime dependencies without a reason in the PR description.
- **TOML / YAML**: 2-space indent, comments explaining *why* a value
  was chosen when the answer isn't obvious.
- **No emojis in source files** unless the file specifically formats
  interactive output.
- **Comments should explain *why*, not *what*.** Assume the reader can
  read code.

## Testing

The project has a small but growing unit-test suite under `tests/`
(pytest) and a larger set of bash integration tests under `scripts/`
that touch the real stack. CI runs the pytest suite on every PR.

### Unit tests (CI-gated)

```bash
uv sync --group dev
uv run pytest tests/ -v
```

All pytest tests must pass before the PR can merge. If you add a
feature, add a pytest test for the pure-function part (even if the
end-to-end flow requires a real stack). The test suite is deliberately
fast — keep it that way.

### Integration smoke tests (run locally)

```bash
# Offline — no live credentials required
scripts/test-guard.sh               # prompt injection classifier
scripts/test-wiki.sh                # wiki-compile end to end
scripts/test-stack.sh --teardown    # full Docker stack up + probes + tear down

# Online — require live credentials for the service being tested
CF_TOKEN=... CF_DOMAIN=... scripts/test-cf-tunnel.sh
CF_TOKEN=... CF_DOMAIN=... scripts/test-cf-tunnel-live.sh
RESEND_API_KEY=... RESEND_DOMAIN=... RESEND_FROM=... \
  scripts/test-resend-e2e.sh
```

Integration tests are not CI-gated (they need credentials and a live
stack), but if your change could plausibly break one, please run the
relevant test locally and note the result in your PR description.

## Pre-commit hooks

```bash
uv sync
uv run pre-commit install                  # once after cloning
uv run pre-commit install --hook-type pre-push   # optional but recommended
```

The pre-commit config includes:

- Trailing-whitespace / EOL fixer / TOML-YAML-JSON validators
- TruffleHog full-history verified-secret scan
- Custom regex patterns for Cloudflare / Resend / Tailscale / Telegram
  / HuggingFace / GitHub tokens / OpenAI / Slack / Stripe / PEM keys
- `check-added-large-files` (500 KB limit)

If the hooks block your commit, read the output. Rotate any leaked
credentials **first**, then clean the working tree.

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/)
  prefixes: `feat:`, `fix:`, `refactor:`, `docs:`, `chore:`, `test:`.
- Write commit messages for someone reading `git log` in six months.
  Terse but detailed freeform — optimise for LLM consumption, not human
  skimming. The *why* belongs in the body, not the title.
- Don't bundle unrelated changes. One concern per commit. One concern
  per PR if you can manage it.

## Secrets

Never commit secrets. Not a placeholder that looks like one. Not in a
test file. Not in a docstring example. The pre-commit hooks and CI
block any that match known patterns — if yours slips through, it's a
bug in the hook set and I'd like to hear about it.

If you notice a real leak in your working tree:

1. **Rotate the credential first.** Don't wait for a cleaner history.
2. Clean the working tree (`git reset`, `git checkout`, whatever
   applies).
3. Open an issue if you need help scrubbing it from history.

## Feed list customisation

`configs/feeds.opml` is gitignored so your personal feed curation
doesn't end up in the public repo. `configs/feeds.example.opml` is the
tracked starter template — copy it to `configs/feeds.opml` and edit
locally. If you want to change the default feed list shipped to new
users, edit the `.example` file.

The hardcoded feed lists in `scripts/news-digest.sh` and
`scripts/check-advisories.sh` are generic security feeds (CISA,
Schneier, Troy Hunt etc.) — edit those directly if you want to
change the shipped defaults.

## Code of Conduct

Contributions are governed by the
[Contributor Covenant 2.1](CODE_OF_CONDUCT.md). The short version:
be decent, and if you can't be decent, be elsewhere.

## License

By contributing, you agree that your contributions will be licensed
under the [MIT License](LICENSE).
