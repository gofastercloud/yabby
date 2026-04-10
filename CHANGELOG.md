# Changelog

All notable changes to OpenDeclawed are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

OpenDeclawed is in early beta — pre-1.0. We follow the SemVer 0.y.z convention
where `0.MINOR.PATCH` bumps indicate:

- **MINOR** bump (0.1.0 → 0.2.0): new features, architectural changes, or
  breaking changes to config/secrets layout. Expect to re-run the wizard or
  follow migration notes.
- **PATCH** bump (0.2.0 → 0.2.1): bug fixes, security fixes, documentation.
  Safe to pull and re-run `scripts/update.sh`.

## [Unreleased]

### Fixed — clean-rebuild backports (post-dogfood audit)

- **start.sh now seeds the project's `SOUL.md`, `HEARTBEAT.md`, `AGENTS.md`,
  and `TOOLS.md` into the workspace** on every start. Previously only
  `TOOLS.md` (and only when missing) was copied, so the agent ran on stock
  OpenClaw onboarding prose with the project's identity / heartbeat /
  prompt-injection defences silently absent. `SOUL.md` and `HEARTBEAT.md`
  also moved from `openclaw/` to `openclaw/workspace/` for consistency.
- **start.sh re-renders skill `*.sh` files with `envsubst`** so
  `${OWNER_EMAIL}` and friends are baked into the deployed copies. The
  `send-email` skill's `ALLOWED_RECIPIENT` is now `${OWNER_EMAIL}` instead
  of being hardcoded to a specific address — the security boundary is
  preserved (still pinned at install time, no runtime override) but the
  pin is now per-user.
- **start.sh + stop.sh include `docker-compose.blog.yml` conditionally**
  when `GHOST_URL` is present in `secrets.env`. Without this, every
  stop/start cycle (including the launchd `start` plist) left Ghost and
  cloudflared dead and the `post-blog` skill silently broken.
- **start.sh dropped the dead "create opendeclawed model from Modelfile"
  block.** v0.3.0 already removed the Modelfile from `openclaw.json` but
  start.sh still wasted ~17 GB on every fresh install on a custom model
  whose `TEMPLATE` block actively breaks tool calling. start.sh now just
  verifies that the configured `OLLAMA_MODEL_TAG` is present.
- **`configs/Modelfile` deleted.** Same reason. `wizard.py` step 3 lost
  its Modelfile-rsync-and-create block; step 10 lost the redundant
  Modelfile patching. The `MODELFILE` constant is gone.
- **`scripts/trigger-task.sh` deleted.** It POSTs to `/api/sessions`,
  which OpenClaw 2026.4 removed. `scripts/agent-exec.sh` is the canonical
  dispatcher. The blog-post launchd plist (the last remaining caller) was
  migrated to agent-exec.sh; calendar-summary was already on it.
- **`launchd/*.plist.template` (10 files) deleted.** Dead code —
  `scripts/install-launchd.sh` writes all 14 plists inline via the
  `write_plist` helper. The templates had been drifting out of sync.
- **`openclaw.json` `controlUi.allowedOrigins`** no longer hardcodes a
  specific user's tailnet FQDN. Replaced with `${TAILSCALE_FQDN}`,
  resolved from `tailscale status --json` in `wizard.py step_configs`
  and persisted to `~/.opendeclawed/.env`. Violated "Generic by design"
  and broke `controlUi` for any other user.
- **`docker-compose.yml` `radicale` image** pinned by SHA256 digest
  instead of `:latest`. Closes the only un-pinned image in the stack.
- **`wizard.py step_configs` persists missing env vars** to
  `~/.opendeclawed/.env`: `OPENDECLAWED_CONFIG_DIR`, `OLLAMA_MODEL_TAG`,
  `OWNER_EMAIL`, `ASSISTANT_EMAIL`, `DOMAIN`, `AGENT_NAME`,
  `TAILSCALE_FQDN`. Required by `start.sh`'s envsubst pass and by the
  wizard's own `openclaw.json` template substitution.
- **Docs**: README version bumped 0.2.0 → 0.3.0; README `trigger-task.sh`
  example replaced with `agent-exec.sh`; CLAUDE.md container count
  updated (6 → 7 main + 2 optional blog); `configs/Modelfile` and
  `docker-compose.blog.yml` entries added/struck-through in the file map.

### Known follow-ups (deferred)

- `wizard.py` `remote_run()` passes shell-string arguments to ssh; most
  call sites use `shlex.quote()` but a full audit is outstanding. Not
  immediately exploitable (wizard inputs are tightly validated) but
  worth a focused pass.
- `install.sh` still uses `curl ... | sh` to install `uv` without
  checksum verification. Replace with a pinned release tarball + sha256
  check, or require `brew install uv` as a precondition.

## [0.3.0] — 2026-04-10

Dogfood release. Every component was tested end-to-end on a live Mac Mini
over Tailscale — 23 bugs found and fixed, agent tool calling unblocked, and
the agent now has real skills (email, blog, calendar, web search, research).

### Highlights

- **Agent can act**: send-email, post-blog, list-calendar, and research
  skills with hardened wrapper scripts as security boundaries. Web search
  via SearXNG through an MCP bridge. Shell exec via the gateway container.
- **Modelfile template fixed**: the Ollama model had no chat template at
  all — every structured chat call returned empty. This one bug silently
  broke the entire agent surface.
- **Resend inbound enabled**: receiving was disabled on the domain; the
  poller had a Python syntax bug that made every poll a silent no-op.
  Both fixed — emails to `assistant@<domain>` now land in the maildir.
- **Blog deployed**: Ghost CMS + Cloudflare Tunnel, live at
  `blog.<domain>`, with agent-callable posting via the Ghost Admin API.

### Added

- **Agent skills** (`openclaw/skills/`): `send-email`, `post-blog`,
  `calendar`, `research` — AgentSkills-compatible SKILL.md files loaded
  via `skills.load.extraDirs`. Each describes when to use the tool and
  the exact bash command to invoke.
- **Agent tool wrappers** (`openclaw/agent-tools/bin/`):
  - `send-email.sh`: Resend API, **hardcoded recipient** as a defence
    against prompt-injection-driven exfiltration. Changing the recipient
    requires editing the script (git audit trail).
  - `post-blog.sh`: Ghost Admin API with HS256 JWT signing in stdlib
    Python. Defaults to draft; `--publish` only when explicitly approved.
  - `list-calendar.sh`: stdlib-only RRULE expansion (DAILY/WEEKLY/
    MONTHLY/YEARLY + INTERVAL/COUNT/UNTIL/BYDAY) with TZID→zoneinfo
    handling. No external Python packages needed in the container.
- **SearXNG MCP bridge** (`configs/mcp-searxng/Dockerfile` +
  `docker-compose.yml`): wraps `mcp-searxng` (stdio) with `supergateway`
  (SSE) so OpenClaw's SSE-only MCP client can discover the search tool.
  Pre-baked into a local Docker image to beat the 30s MCP init timeout.
- **Ghost blog stack** (`docker-compose.blog.yml`): Ghost CMS on an
  internal-only network + Cloudflare Tunnel on a public network. Blog
  setup automated via Cloudflare REST API (tunnel + CNAME + ingress).
- **Gemma chat template** in `configs/Modelfile`: proper
  `<start_of_turn>`/`<end_of_turn>` formatting with system prompt
  prepend (Gemma has no native system role), tool injection, and stop
  tokens. Without this, the model returned empty responses on every call.
- **Tailscale serve** configured for Dozzle (`:18443`) and OpenClaw
  control UI (`:18444`), port-based to avoid subpath stripping issues.

### Changed

- **Resend inbound polling interval**: 5 min → 60 seconds. Resend's rate
  limit is 5 req/sec/team; 1 list call per minute uses 1.7% of that.
- **OpenClaw config template** (`openclaw/openclaw.json`) fully
  regenerated against the OpenClaw 2026.4.9 schema. Old keys that no
  longer validate (provider, websocket, sandbox, specialists, email,
  calendar, search, logging.format, etc.) mapped to the new structure:
  `models.providers.ollama`, `gateway.{mode,port,bind,auth}`,
  `agents.{defaults,list}`, `tools.{profile,allow,deny,exec}`,
  `channels.telegram`, `memory.backend`, `mcp.servers`, `skills`.
- **Tool policy**: `tools.profile=minimal` + `allow=[group:runtime,
  group:fs, group:sessions, group:web]`. Removed `exec` from deny list
  (was blocking all shell-driven skills). `tools.exec.host=gateway`
  bypasses the broken acpx/codex-acp sandbox runtime.
- **Agent timeouts**: `llm.idleTimeoutSeconds=300`,
  `timeoutSeconds=600`, `bootstrapMaxChars=4000` — tuned for 26B model
  on a memory-pressured 24 GB Mac Mini.
- **`docker-compose.yml`**: gateway `--allow-unconfigured` flag removed
  (config now validates). `--bind lan --port 18789` CLI args removed
  (now in config). `OPENDECLAWED_SECRETS_FILE` env var added so wrapper
  scripts find secrets after bind-mount path translation.
- **Blocky**: removed two dead cryptomining blocklist URLs
  (nicehash/NoCoin + zerodot1/CoinBlockerLists, both 403/404 since 2026).
  Cryptomining coverage provided by hagezi pro list under `threats`.
- **Egress firewall**: gateway→searxng ACCEPT rule corrected from TCP
  8888 (host-side port mapping) to 8080 (actual in-container listener).
- **Wizard calendar keys**: `ICAL_ICLOUD_URL` → `ICAL_ICLOUD` (and
  siblings). Auto-rewrites `webcal://` → `https://` at prompt time.

### Fixed

23 bugs discovered and fixed during the dogfood session:

1. **blocky `prefetchExpiration`**: regression from a merge-conflict
   resolution that silently reverted a prior fix.
2–6. **docker-compose.yml** (5 bugs): `OPENCLAW_DIR` vs
   `OPENCLAW_CONFIG_DIR` env_file fallback, Radicale internal-only
   network (Docker silently drops port publishing), gateway bind-mount
   target (`/home/node/.opendeclawed` → `/home/node/.openclaw`),
   gateway OOM at 512m (bumped to 1280m + NODE_OPTIONS), config mount
   `:ro` → `:rw` for OpenClaw 2026.4 atomic config writes.
7. **Radicale health htpasswd**: static `health:health` password, not
   the generated `$RADICALE_HEALTH_PASSWORD`.
8. **`resend-inbound-poll.sh` flock**: macOS doesn't ship `flock(1)`;
   the script returned 127 and misinterpreted it as "another poller
   running". Every poll has been a silent no-op. Replaced with
   mkdir-based lock + stale-pid reclamation.
9. **`~/.opendeclawed/config`** never created by wizard (skipped backup
   branch) — `backup.sh` and `health-check.sh` failed on missing file.
10. **`backup.sh`** dead `openclaw-data` Docker volume tar step (volume
    no longer exists after the `:rw` mount change).
11. **launchd plists** used `/bin/bash` (macOS 3.2); `start.sh` requires
    bash 5. All 11 plists switched to `${BREW_PREFIX}/bin/bash`.
12. **tailscale agent** ran `tailscale up` without all flags → "re-run
    with --reset". Switched to `tailscale set` which is idempotent.
13. **`TELEGRAM_CHAT_ID`** missing from secrets.env; scripts failed.
    Added fallback: `TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-${TELEGRAM_USER_ID}}"`.
14. **Ghost healthcheck** followed the 301 redirect to the public URL,
    then failed DNS inside the internal-only network. Replaced with a
    node one-liner that accepts any non-5xx.
15. **Dozzle `DOZZLE_ADDR=127.0.0.1:9999`**: bound to container loopback,
    unreachable via Docker port mapping. Changed to `0.0.0.0:9999`.
16. **Dozzle internal-only network**: same port-publishing gotcha as
    Radicale. Added to `openclaw-egress` (with egress-firewall catch-all
    DROP already covering it).
17. **Egress firewall searxng rule**: wrong port (8888 → 8080).
18. **Resend inbound poller Python syntax error**: `${LAST_ID:+repr('$LAST_ID')}`
    expanded to bare `last_id =` (SyntaxError) on every fresh install;
    swallowed by `2>/dev/null || true`. Every inbound poll was a no-op.
19. **Resend receiving disabled**: domain's `capabilities.receiving` was
    `disabled` in Resend. Enabled via API PATCH.
20. **Modelfile missing TEMPLATE** (critical): Ollama defaulted to the
    no-op `{{ .Prompt }}` template. Every structured chat call from
    OpenClaw produced an empty response. Added proper Gemma chat template.
21. **`exec` in deny list**: legacy from the stale template; blocked
    all shell-driven skills including bundled weather/healthcheck.
22. **ACPX runtime**: needs npm install of codex-acp, which fails on
    read-only fs. Bypassed with `tools.exec.host=gateway`.
23. **Wizard `ICAL_ICLOUD_URL` → `ICAL_ICLOUD`**: key name mismatch
    between wizard and consuming scripts.

### Security

- **Hardcoded email recipient** in `send-email.sh` as a defence against
  prompt-injection-driven exfiltration. The recipient is set in the script
  source — changing it requires a code edit, never CLI args.
- **`tools.exec.host=gateway`**: shell commands run inside the gateway
  container (already isolated — bind-mounts only config + skills dirs,
  egress-firewalled, DNS-filtered). No acpx/codex-acp sandbox needed.
- **`tools.exec.security=full`**: appropriate inside the container
  boundary. Will tighten to `allowlist` when the wizard generates a
  curated safe-command list.
- **Resend inbound receiving** enabled — MX was already correct (AWS SES
  endpoint that Resend uses for ap-northeast-1).

### Migration notes (0.2.0 → 0.3.0)

1. **Re-run `ollama create opendeclawed -f configs/Modelfile`** — the
   chat template fix is critical. Without it the agent returns empty
   responses.
2. **Re-run `scripts/install-launchd.sh`** — picks up bash 5 fix,
   tailscale set, resend-inbound 60s interval.
3. **Pull the latest `docker-compose.yml`** and `docker compose up -d`
   — picks up all container fixes + mcp-searxng sidecar.
4. **Enable Resend receiving** on your domain if not already done:
   ```bash
   curl -X PATCH "https://api.resend.com/domains/<id>" \
     -H "Authorization: Bearer $RESEND_API_KEY" \
     -d '{"capabilities":{"receiving":"enabled"}}'
   ```
5. **Ghost Admin API key**: visit `blog.<domain>/ghost` → Settings →
   Integrations → Add custom integration → copy the Admin API key →
   append `GHOST_ADMIN_API_KEY='<id>:<secret>'` to secrets.env. Blocks
   agent blog posting until done.

## [0.2.0] — 2026-04-10

This is a large architectural release. The email stack is rebuilt from scratch,
the secrets store moves from macOS Keychain to a file, and the Cloudflare
tunnel integration is rewritten around the REST API. A clean install on a
fresh Mac Mini now actually works — we validated every component end-to-end
during an overnight test session and fixed a pile of latent bugs along the way.

### Highlights

- **Email**: Stalwart MTA is gone. Resend now handles both outbound and
  inbound email. No more port 25 on the home router, no more PBL fights.
- **Calendar**: Radicale replaces Stalwart for CalDAV — a 20 MB Python app
  storing `.ics` files on disk, trivially backupable.
- **Secrets**: `~/.opendeclawed/secrets.env` (mode 0600) replaces macOS
  Keychain. FileVault provides at-rest encryption; launchd jobs can finally
  read their secrets without a GUI prompt.
- **Prompt-injection guard**: Swapped the gated Meta PromptGuard for the
  ungated ProtectAI DeBERTa-v3 model. No HuggingFace access approval needed.
- **Cloudflare tunnel**: Wizard now manages tunnels via the REST API instead
  of shelling out to `cloudflared tunnel create`, which required a browser.

### Added

- **Resend inbound polling** (`scripts/resend-inbound-poll.sh`, launchd 5 min)
  — fetches newly received emails via `GET /emails/receiving`, deposits
  maildir-formatted `.eml` files in `~/.opendeclawed/inbox/new/`, which
  OpenClaw reads directly. Cursor-paginated, resumes cleanly on restart.
- **Radicale CalDAV server** — replaces Stalwart's CalDAV role. htpasswd
  with bcrypt, `rights = owner_only`, read-only rootfs, minimum caps.
  Validated end-to-end including `vdirsyncer` pulling 150 real events from
  an iCloud published calendar.
- **Six new scheduled launchd agents**: `update` (weekly git pull + image
  re-pin), `advisory-check` (RSS poll every 30 min, Telegram alerts),
  `calendar-summary` (daily digest at 07:55), `news-digest` (daily at
  10:00), `blog-post` (daily at 10:30), `wiki-compile` (weekly LLM pass).
- **Specialist nodes feature** — satellite OpenClaw instances on Raspberry
  Pi 5/4 with their own local Ollama sidecar (gemma4:e2b or llama3.2:1b).
  Primary delegates research and long-running tasks via the sessions API
  over Tailscale. See `docs/specialist-nodes.md` for the full design spec.
- **New test harness**: `scripts/test-cf-tunnel.sh` (REST API),
  `scripts/test-cf-tunnel-live.sh` (full e2e with a real HTTP roundtrip),
  `scripts/test-guard.sh` (prompt-injection classifier with preflight),
  `scripts/test-ollama.sh`, `scripts/test-stack.sh`, `scripts/test-wiki.sh`,
  `scripts/test-resend-e2e.sh`.
- **SearXNG engines**: Startpage and Mojeek added as privacy-preserving
  alternatives; see *Changed* below.
- **FileVault hard requirement** — `bootstrap.sh` now refuses to continue
  if FileVault is disabled, since it's the entire at-rest encryption story
  for `secrets.env`.
- **CHANGELOG.md, LICENSE, CONTRIBUTING.md** — proper OSS documentation.
- **bash 5+ requirement** — added `brew "bash"` to the Brewfile and
  explicit `BASH_VERSINFO` guards at the top of scripts that use heredocs
  inside `$(...)` command substitution (which trips a parser bug in macOS
  system bash 3.2).

### Changed

- **Secrets storage**: macOS Keychain → `~/.opendeclawed/secrets.env`.
  Every read-side script (`start.sh`, `health-check.sh`, `backup.sh`,
  `restore.sh`, `check-advisories.sh`, `news-digest.sh`, `trigger-task.sh`,
  `post-to-blog.sh`) now sources the file with a permission check.
  `scripts/wizard.py`'s `store_secret` / `get_secret` helpers write to the
  file with shell-escaping, atomic rename, and mode 0600 enforcement.
  28 round-trip unit tests verify multi-line SSH keys, embedded quotes,
  unicode, `$HOME`, and backtick-looking values all survive `source`.
- **Cloudflare tunnel management**: rewritten to use the Cloudflare REST
  API directly. Auto-discovers `account_id` from the zone lookup. Works
  with account-owned tokens (`cfat_*` prefix). Full e2e test pushes a
  real `ingress` configuration to a remotely-managed tunnel, runs
  `cloudflared tunnel run --token` in a container, and verifies HTTP
  traffic roundtrips through the CF edge with a `cf-ray` header.
- **Prompt-injection classifier**: `meta-llama/Prompt-Guard-86M`
  → `protectai/deberta-v3-base-prompt-injection-v2`. Apache 2.0, ungated,
  no HuggingFace token required. 15/15 tests pass including false-positive
  checks against security-heavy content (XSS payloads, RCE descriptions).
- **SearXNG engine selection**: disabled Google and Bing (both log raw
  queries and correlate with IP/timing metadata). Added Startpage
  (proxies Google results without identity leakage) and Mojeek
  (independent UK crawler, GDPR-compliant). DuckDuckGo and Brave remain
  enabled. Result coverage is maintained via Startpage; Mojeek adds
  long-tail redundancy.
- **OpenClaw gateway read-only mount**: `~/.opendeclawed/state/` is now
  pre-created by both `scripts/start.sh` and `scripts/wizard.py` before
  `docker compose up`. Docker cannot create sub-directories inside
  read-only mounts at runtime, which previously caused the container to
  fail to start with a cryptic overlay2 error.
- **Blog tunnel container setup**: `docker-compose.blog.yml` now sources
  `~/.opendeclawed/secrets.env` instead of reading from Keychain via a
  shell-substituted `security find-generic-password` call.
- **Wiki compilation**: `scripts/wiki-compile.sh` bumps Gemma 4's
  `num_predict` from 4096 to 8192 to leave room for the model's internal
  thinking tokens (which were eating the entire budget on complex
  structured-output prompts). The response parser now reads the Ollama
  JSON file directly instead of interpolating a 5000-token response
  through shell argument expansion.
- **docker-compose.yml image pins**: all five placeholder digests
  (`sha256:abc123aaa...`) replaced with real digests. `scripts/update.sh`
  now re-pins correctly on Docker Hub official images like `alpine`
  (previous code silently excluded images whose name had no `/`).

### Removed

- **Stalwart MTA** and the entire `life-firewall/` directory (Dockerfile,
  supervisord config, entrypoint). ~300 lines of Docker build context
  and ~400 MB of container surface area retired.
- **macOS Keychain integration** throughout the codebase.
- **Port 25 inbound** — no more router forwarding, no more Spamhaus PBL
  worries. Resend handles all inbound MX traffic.
- **`LIFE_FIREWALL_ENV` / `life-firewall.env`** references across scripts.
- **`keyring` Python dependency** — removed from `pyproject.toml`.
- **Blocky `customDNS` block** for `host.docker.internal` — Docker's
  `extra_hosts` already handles that resolution via `/etc/hosts` before
  blocky is consulted. The previous hardcoded IP was OrbStack-specific
  and would have drifted out of sync with other runtimes.
- **Blocky `prefetchExpiration` config key** — removed in Blocky 0.25+;
  config now rejects it. Default is fine.
- **Stalwart IMAP / CalDAV probes** in `scripts/test-stack.sh` and
  `scripts/health-check.sh` — replaced with Radicale probes.

### Fixed

- **5 latent bugs that would have broken every clean install**, discovered
  during the overnight end-to-end test session on a fresh Mac Mini:
  1. `docker-compose.yml` had 5 placeholder SHA256 digests that would
     have made `docker compose up` fail with "invalid checksum digest
     length" on every service. Real digests are now pinned.
  2. SearXNG switched from `uwsgi` to `granian` and now listens on
     port 8080 inside the container, not 8888. Three places were wrong:
     `ports` mapping, healthcheck URL, and the `SEARXNG_BASE_URL` env
     var consumed by `openclaw-gateway`. All three fixed.
  3. `configs/blocky-config.yml` had a literal `${DOCKER_HOST_BRIDGE_IP:-
     192.168.65.2}` shell-style default in a YAML field. Blocky parses
     YAML literally — it rejected this as an invalid IP and crash-looped.
     The mapping was ultimately dropped entirely (see *Removed*).
  4. `configs/blocky-config.yml` used the `prefetchExpiration` field
     which was removed in Blocky 0.25+. Current image rejected the whole
     config.
  5. `scripts/update.sh` used bash 4's `mapfile` builtin, which does not
     exist in macOS system bash 3.2. Every update attempt on a fresh Mac
     Mini would crash instantly. Rewritten as a while-read pipeline.

- **`scripts/wiki-compile.sh` infinite empty-response loop** — Gemma 4's
  thinking tokens were consuming the entire `num_predict: 4096` budget
  on complex structured-output prompts, producing zero visible response
  which the Python parser then treated as a failure. Bumped the budget
  to 8192 and documented the reasoning.

- **`scripts/wiki-compile.sh` shell argument expansion bug** — the Python
  parser was receiving Gemma's raw response text as `"$RESPONSE_TEXT"`,
  which is still subject to `$(...)` command substitution inside double
  quotes. Gemma output containing shell-looking syntax (backticks, `$()`)
  triggered bogus command execution. Python now reads the Ollama JSON
  response file directly.

- **`bootstrap.sh` FileVault check** used bash 4 `${VAR,,}` lowercase
  parameter expansion, which fails silently on macOS system bash 3.2.
  Rewritten to use a portable `case` statement. Also promoted from
  "warn on disabled" to "die on disabled" (see *Changed* → FileVault).

- **`scripts/install-launchd.sh` config reading**: the `tailscale` plist
  generator used to `source "$CONFIG_FILE"`, which would execute any
  shell code present in the file. Replaced with an explicit
  `grep + cut` read for the one variable (`TAILSCALE_EXIT_NODE`) it
  actually needs. Threat model T2 — do not evaluate config files.

### Security

- **Prompt-injection defences**: ProtectAI DeBERTa-v3 model is now the
  pre-filter on all externally-sourced content (email bodies, RSS feed
  items, web search snippets). 15/15 tests pass including false-positive
  checks on XSS/RCE-heavy security content.
- **FileVault is now a hard prerequisite**, not a warning. The installer
  aborts on a machine without it.
- **`install-launchd.sh` no longer sources user-controlled config files**
  (threat model T2).
- **No public container ports** — the only externally-reachable service
  is the blog Cloudflare tunnel, and even that is outbound-only from the
  Mac Mini's perspective.

### Migration notes (0.1.0 → 0.2.0)

If you have an existing 0.1.0 install you want to upgrade (vs wiping
and reinstalling):

1. **Export any Keychain secrets you care about** to a temporary file
   before running the new wizard; `scripts/reset.sh --hard` no longer
   touches Keychain at all.
2. **Back up `stalwart-data` Docker volume** if you have mail in it.
   The new install doesn't read Stalwart data.
3. **Create a Resend account** and a domain with verified DKIM/SPF/DMARC.
4. **Re-run the wizard** — it will write `~/.opendeclawed/secrets.env`
   fresh from what you tell it.
5. **Forward iCloud / Gmail to your new @yourdomain address**, since
   Resend's MX record will replace whatever was there before.

A clean reinstall is honestly easier if you don't have much state to
preserve.

## [0.1.0] — 2026-04-09

Initial working installer. The version you'd have cloned if you stumbled
across the repo before the architecture pivot. Archived here for context.

### Added

- **Wizard** (`scripts/wizard.py`): Rich-based TUI for collecting config
  and deploying the stack to a Mac Mini. Smart mail provider detection,
  multi-account support, Gemma 4-powered help.
- **Two-phase install**: `bootstrap.sh` on the Mac Mini sets up macOS
  server defaults and temporary SSH; `install.sh` on the MacBook clones
  the repo and drives the wizard remotely over Tailscale.
- **Docker stack**: `openclaw-gateway`, `stalwart` (full MTA), `blocky`,
  `searxng`, `egress-firewall`, `dozzle`. Network-segmented with internal
  and egress bridges, per-container iptables rules, SHA256-pinned images.
- **Stalwart-based email**: inbound on port 25, IMAP on 143, CalDAV on
  8080, relaying outbound via Resend as smarthost.
- **Tailscale integration** with optional exit-node support.
- **Hourly restic backups** to an external NVMe drive.
- **launchd agents** for start-at-login, health-check, backup, and
  Tailscale.
- **Prompt injection guard** via Meta's PromptGuard-86M (gated).
- **PQC-hardened SSH** after initial install (password auth disabled,
  key-only, modern key exchange algorithms).
- **SECURITY.md threat model** with a nine-layer defence-in-depth
  summary and the minimum safe OpenClaw version pin.

Known issues in 0.1.0 (all fixed in 0.2.0):

- Placeholder SHA256 digests would prevent `docker compose up` from
  working on a fresh clone.
- SearXNG port mismatch (`8888` host-mapped to `8888` container, but
  the container listens on `8080`).
- Blocky config had a literal shell-style variable default it couldn't
  parse, plus a removed field.
- `scripts/update.sh` used a bash 4 builtin that doesn't exist on macOS.
- Keychain ACL issues make launchd jobs unable to read their secrets
  without a GUI prompt.
- Cloudflare tunnel setup required a browser OAuth flow that couldn't
  run headlessly.

---

[Unreleased]: https://github.com/gofastercloud/opendeclawed/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/gofastercloud/opendeclawed/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/gofastercloud/opendeclawed/releases/tag/v0.2.0
[0.1.0]: https://github.com/gofastercloud/opendeclawed/releases/tag/v0.1.0
