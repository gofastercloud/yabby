<!-- Thanks for contributing! Please fill in the sections below.
Delete any sections that genuinely don't apply — "N/A" is fine. -->

## Summary

<!-- One or two sentences: what does this PR do, and why? -->

## Type

- [ ] Bug fix (`fix:`)
- [ ] New feature (`feat:`)
- [ ] Refactor without behaviour change (`refactor:`)
- [ ] Documentation (`docs:`)
- [ ] Chore / tooling (`chore:`)
- [ ] Test (`test:`)
- [ ] Release PR (`development` → `main`)

## Target branch

- [ ] `development` (feature work, fixes, docs — this should be the default)
- [ ] `main` (release PRs only — must bump `pyproject.toml` version AND add a matching `## [X.Y.Z]` section to `CHANGELOG.md`)

## Scope / security check

<!-- See CONTRIBUTING.md § Scope. Tick whichever apply; if any of
the "NO" boxes are ticked, explain why the PR is still in scope. -->

- [ ] I have read [SECURITY.md](../SECURITY.md) if this PR touches
      networking, credentials, tool policy, or prompt-injection
      defences
- [ ] This PR does **not** add a cloud LLM provider
- [ ] This PR does **not** open new inbound ports
- [ ] This PR does **not** depend on ClawHub skills
- [ ] This PR does **not** require a GUI session to function

## Testing

<!-- What did you test? Please run the unit suite at minimum. -->

- [ ] `uv run pytest tests/` — passes
- [ ] `pre-commit run --all-files` — passes
- [ ] Integration smoke test (if applicable): <!-- e.g. `test-stack.sh --teardown` -->

<!-- If your change could plausibly break one of the live-credential
integration tests, please note the result of running it locally. -->

## Changelog

<!-- If this is a release PR (targeting `main`), paste the new
changelog section here for the reviewer's convenience. For regular
PRs to `development`, update the `[Unreleased]` section of
CHANGELOG.md as part of this PR. -->

## Anything the reviewer should look at first

<!-- A rabbit-hole warning, a tricky edge case, a judgement call you
want a second opinion on, etc. -->
