---
name: Bug report
about: Something that used to work (or should work) is broken
title: "bug: "
labels: bug
assignees: ''
---

## What broke

<!-- One or two sentences. What did you expect to happen, and what
actually happened? -->

## How to reproduce

<!-- The smallest sequence of commands or wizard steps that reliably
triggers it. If it's non-deterministic, say so. -->

```bash
# paste the exact commands you ran
```

## Environment

- **OpenDeclawed version/commit**: <!-- `git rev-parse --short HEAD` or the release tag -->
- **macOS version**: <!-- `sw_vers -productVersion` -->
- **Mac hardware**: <!-- e.g. M4 Pro, 24 GB -->
- **Install mode**: <!-- `bootstrap + install from MacBook` / `wizard --local` / `--seed` non-interactive -->
- **Which wizard step broke (if applicable)**: <!-- e.g. step 10 (generate configs) -->

## Logs

<!-- Check these first and paste the relevant bits. Redact anything
that looks like a secret (the pre-commit hooks do a decent job but
please don't rely on them in an issue comment). -->

- `~/.opendeclawed/logs/` — wizard, health-check, cron job logs
- `docker compose logs --tail=200 <service>` — for container issues
- `launchctl list | grep opendeclawed` — for scheduler issues
- `tail -100 /tmp/od-<window>.log` — for wizard tmux step logs

```
paste logs here
```

## What have you already tried

<!-- Saves time for everyone. If nothing, just write "nothing yet". -->
