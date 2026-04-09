# Contributing to OpenDeclawed

Thanks for your interest. OpenDeclawed is a personal project that grew into
something useful enough to share. Contributions are welcome, but the scope is
deliberately narrow: a hardened, local-first AI agent stack for Apple Silicon.

## Before you open a PR

1. **Read [SECURITY.md](SECURITY.md).** Anything that touches networking,
   credentials, tool policy, or the prompt-injection defences has a higher
   review bar. If you're changing any of those, say so in the PR description
   and flag any trade-offs.

2. **Open an issue first for anything non-trivial.** A quick "I want to do X
   because Y" conversation saves everyone time. One-line typo fixes can skip
   this.

3. **This repo uses `main` as the only long-lived branch.** Feature branches
   + PRs, squash-merge on landing, no direct pushes to `main`.

## Scope

**In scope:**

- Bug fixes, especially anything that breaks a clean install
- Hardening improvements to the existing threat model
- Better wizard UX / clearer error messages
- New OpenClaw skills that fit the threat model (see "tool policy" below)
- Documentation: clarifying what's here, not selling what isn't
- Additional CalDAV / email / search providers that preserve the "local-first,
  private-by-default" property

**Out of scope:**

- **ClawHub skill integrations.** The 2026 ClawHavoc supply-chain campaign
  poisoned a significant fraction of the ClawHub registry. The tool policy
  is deny-by-default. No `skill_install` calls. No exceptions.
- **Non-Apple-Silicon platforms.** The project is MLX-heavy and Mac Mini
  oriented; a Linux port is welcome as a *fork*, not as upstream churn.
- **Cloud LLM providers.** Ollama-only is an architectural constraint.
- **Anything that breaks headless launchd operation.** Every feature must
  work when nobody is signed in and there is no GUI.
- **Features that require opening inbound ports beyond what's already here.**
  The only public surface is the blog tunnel (Cloudflare) and port 25 is
  explicitly gone.

## Code style

- **Shell**: `#!/usr/bin/env bash`, `set -euo pipefail`, bash 5+ (macOS
  system bash 3.2 is not supported — the Brewfile adds `brew "bash"`).
  `bash -n` must pass. `shellcheck` is nice-to-have.
- **Python**: `uv run` for everything. No bare `python3`. Use `httpx` for
  HTTP, `rich` for output. No new runtime deps without a reason.
- **TOML/YAML**: 2-space indent, comments explaining why a value was chosen.
- **No emojis in source files** unless the file specifically formats
  interactive output.
- **Comments should explain *why*, not *what*.** Assume the reader can
  read code.

## Testing

The repo ships a small test harness under `scripts/test-*.sh`. Before
opening a PR:

```bash
# The tests that don't need live credentials
bash scripts/test-ollama.sh        # Ollama + model sanity
bash scripts/test-guard.sh         # prompt injection classifier
bash scripts/test-wiki.sh          # wiki-compile end to end
bash scripts/test-stack.sh --teardown   # full Docker stack

# The tests that need live credentials (skip if you don't have them)
CF_TOKEN=... CF_DOMAIN=... bash scripts/test-cf-tunnel.sh
CF_TOKEN=... CF_DOMAIN=... bash scripts/test-cf-tunnel-live.sh
# scripts/test-resend-e2e.sh (requires a verified Resend domain)
```

If you add a feature, add or extend a test. If you change behaviour, update
the tests that assert the old behaviour.

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/) prefixes:
  `feat:`, `fix:`, `refactor:`, `docs:`, `chore:`, `test:`.
- Write commit messages like you want someone reading `git log` in six months
  to thank you. The *why* belongs in the commit body.
- Don't bundle unrelated changes. One concern per commit.

## Secrets

Never commit secrets. Not even a placeholder. Not even in a test file.
The repo has a pre-flight check — `trufflehog git file://. --only-verified`
— that CI will run on PRs.

If you notice leaked credentials in your working tree, rotate them first,
clean up the tree second, and then open an issue if you want help scrubbing
the git history.

## License

By contributing, you agree that your contributions will be licensed under
the [MIT License](LICENSE).
