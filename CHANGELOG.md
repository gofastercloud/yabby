# Changelog

All notable changes to yabby are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

yabby is in beta — pre-1.0. We follow the SemVer 0.y.z convention
where `0.MINOR.PATCH` bumps indicate:

- **MINOR** bump (0.1.0 → 0.2.0): new features, architectural changes, or
  breaking changes to config/secrets layout. Expect to re-run the wizard or
  follow migration notes.
- **PATCH** bump (0.2.0 → 0.2.1): bug fixes, security fixes, documentation.
  Safe to pull and re-run `scripts/update.sh`.

## [Unreleased]

_No changes yet._

## [0.8.1] — 2026-04-13 — single-script installer + doc overhaul

### Changed

- **Single-script installer.** `bootstrap.sh` and `install.sh` have been
  merged into a single `install.sh` that runs entirely on the Mac Mini
  (keyboard attached, ~20 minutes). When the wizard finishes it emails the
  owner device-agnostic connection instructions (Tailscale download links,
  VNC address, SSH command, Telegram bot handle) for every platform (iOS,
  Android, Windows, macOS, Linux, ChromeOS). No MacBook required.

- **`bootstrap.sh` is now a deprecation shim.** Prints a notice and
  auto-delegates to `install.sh` if run from a local clone. Fetching it
  from `getyabby.com/bootstrap.sh` still works; the shim explains the
  migration and exits cleanly.

- **`wizard.py`: `step_setup_email` (step 22).** New step that fires after
  the stack is live. Sends an HTML email to `OWNER_EMAIL` via the Resend
  API with tailored connection instructions: Telegram (primary), Tailscale
  per-OS download table, VNC instructions for all platforms, optional SSH
  setup with key-generation commands, email forwarding reminder, and dummy
  HDMI tip.

- **`wizard.py`: LOCAL_MODE.** Auto-activates when `MINI_FQDN` is empty or
  `"localhost"`. `remote_run`, `remote_output`, `remote_ok`, and
  `remote_upload` all execute local bash subprocesses in this mode — no SSH
  required. `install.sh` relies on this; no extra env vars needed.

- **`wizard.py`: `step_done` updated.** Replaced stale `mlx-vlm.server`
  port reference with `mlx-lm (tool)` :11435 and `mlx-lm (reason)` :11436.
  Replaced "Install Tailscale on your MacBook" with "check your email for
  setup instructions."

- **`wizard.py`: `step_mlx_model` binary check fixed.** Was checking for
  `mlx_vlm.server` (removed in v0.8.0); now correctly checks
  `mlx_lm.server`. Would have broken the wizard on fresh installs.

- **`THANKS.md` overhauled.** Added OpenClaw to a new "Agent runtime"
  subsection. Added Qwen3-8B and Qwen3.5-9B (Qwen Team, Alibaba) to the
  inference table. Replaced the "Not thanked here, deliberately" section
  with a neutral "Model licensing" paragraph.

- **`SECURITY.md` updated for dual-model architecture.** Threat model
  bullet updated to name both `mlx-lm.server` instances (ports 11435 and
  11436). Hardening checklist now checks both ports. Removed stale
  `bootstrap.sh` reference from secrets management row.

- **Documentation: stale references purged.** All user-facing docs
  (`README.md`, `SECURITY.md`, `docs/site/`, `docs/specialist-nodes.md`,
  `docs/performance.md`) updated: `mlx-vlm` → `mlx-lm` where the reference
  was instructional (not historical); `gemma4:e2b` → `llama3.2:1b` in
  specialist-node tables; `bootstrap.sh` → `install.sh` in all instructions;
  `v0.7.x` → `v0.8.x` in status notes; performance.md historical section
  header clearly labelled as pre-migration.

- **`README.md` Quick Start rewritten.** Single `curl install.sh | bash`
  command replaces the two-phase flow. Platform table for Tailscale client
  setup replaces macOS-only instructions. Dummy HDMI callout added.

- **`docs/site/getting-started.md` and `docs/site/index.md` updated** to
  match single-script install. Old Phase 1 / Phase 2 sections removed.

## [0.8.0] — 2026-04-13 — dual-model architecture + mlx-vlm → mlx-lm migration

### Changed

- **Dual-model inference architecture.** Two `mlx_lm.server` instances
  run simultaneously:
  - Port 11435: **Qwen3-8B** (`mlx-community/Qwen3-8B-4bit`, 4.3 GB)
    — tool calling (86% accuracy), agent cron turns
  - Port 11436: **Qwen3.5-9B** (`mlx-community/Qwen3.5-9B-4bit`, 5.6 GB)
    — long-form generation (blog, digest, wiki, research)
  - Both loaded simultaneously (~10 GB total), leaving ~10 GB for KV
    caches on 24 GB M4 Pro.

- **Inference backend: mlx_vlm.server → mlx_lm.server.** mlx-lm has
  broader model support (GLM, Qwen3, Nemotron), 12 built-in tool call
  parsers, native LRU prompt caching, and concurrent decode/prefill
  batching. KV cache quantization (`--kv-bits`) added via a ~30-line
  local patch exposing the library's existing `generate_step` parameter.

- **All 3 mlx_vlm patches dropped.** The Gemma4 parser fix, streaming
  tool_call suppression, and prompt cache TurboQuant patches are no
  longer needed. Replaced with 1 clean mlx_lm patch (upstream PR pending).

- **`install.sh`**: `uv tool install mlx-vlm --with torchvision` →
  `uv tool install mlx-lm`. Torchvision dependency dropped entirely.

- **Launchd plists**: `com.yabby.mlx-vlm` → `com.yabby.mlx-tool` +
  `com.yabby.mlx-reason`. `com.yabby.mlx-vlm-restart` →
  `com.yabby.mlx-restart` (restarts both).

- **Host scripts** (`post-daily-blog.sh`, `wiki-compile.sh`,
  `ghost-setup.sh`) now use port 11436 (reasoning model).

- **Tool count reduced: 7 → 5.** `write` and `edit` tools removed
  (overlap with `exec`). Fewer tools = fewer wrong choices for the model.

- **SOUL.md**: updated identity, added few-shot tool-calling examples,
  generation parameters documented.

- **openclaw.json**: model config updated for Qwen3-8B tool model,
  generation parameters (temperature 0.1, repetition_penalty 1.1).

### Why this matters

Qwen3.5-9B scored 60% on tool calling with documented upstream bugs
(empty responses, repetitive loops, MLX quantization degradation).
The dual-model split gives 86% tool accuracy (via Qwen3-8B) while
preserving generation quality (via Qwen3.5-9B) — each model does what
it's best at.

## [0.7.10] — 2026-04-13 — single-turn vs multi-step scheduling split

### Changed

- **Architectural rule: single-turn vs multi-step.** Codified in
  CLAUDE.md. Single-turn tasks (classify, read results, summarise)
  stay in openclaw cron — the 9B model handles these reliably.
  Multi-step generation pipelines (feed fetch → prompt → LLM → publish)
  move to host-side launchd scripts — deterministic, no model-dependent
  tool chaining.
- **News digest moved to launchd** (`com.yabby.news-digest`, daily
  10:00). Script already existed and ran correctly on host.
- **Wiki compile moved to launchd** (`com.yabby.wiki-compile`,
  Mon/Wed/Fri 04:00). Calls mlx-vlm directly for page generation.
- **RSS summarize removed.** Covered by news-digest.sh which fetches
  and summarises the same feed data.
- **4 openclaw cron jobs remain:** email prioritize, container vuln
  scan, image update check, calendar summary — all single-turn.

## [0.7.9] — 2026-04-13 — Ghost hidden posts for digests + email fix

### Added

- **`scripts/publish-ghost-draft.sh`** — publishes HTML content as a
  hidden Ghost post (tagged `#internal`, excluded from feed but
  accessible via direct URL). Uses Node.js for JWT minting so it works
  inside the slim gateway container. Cron jobs that produce long-form
  content (news digest, RSS summary) publish to Ghost and send a
  Telegram link instead of hitting the 4096-char Telegram limit.

### Fixed

- **Email prioritize now uses `exec` + `head`** instead of the `read`
  tool. Maildir filenames contain special characters (commas, colons)
  that broke the `read` tool's path argument. Using `head -50 *`
  via exec reliably reads email headers for classification.
- **Resend inbound polling** confirmed working — 3 emails ingested on
  manual test. The launchd job (`com.yabby.resend-inbound`) needs to
  be registered via `install-launchd.sh` on the production Mini.

### Changed

- **News digest + RSS summarize cron messages** updated to publish to
  Ghost via `publish-ghost-draft.sh` and send a Telegram link.

## [0.7.8] — 2026-04-13 — cron path fixes + agent discipline

### Fixed

- **Container path mismatch in all cron messages.** Cron jobs referenced
  `~/.yabby/` which doesn't exist inside the gateway container — the
  host's `~/.yabby/` is bind-mounted at `/home/node/.openclaw/`. All
  cron messages now use absolute container paths. This was the root cause
  of overnight "directory not found" errors and empty agent responses.

### Changed

- **SOUL.md: container environment section.** Documents the host→container
  path mapping so the agent knows to use `/home/node/.openclaw/` paths.
- **SOUL.md: cron turn discipline.** Explicit rules: max 3 tool calls per
  turn, always produce a plain text summary, never ask questions in cron
  responses, never return empty. Prevents the repetitive tool-call loops
  and empty responses observed with Qwen3.5 9B.
- **All cron job messages rewritten** with container-correct paths and
  simpler instructions that Qwen3.5 9B can follow reliably.

## [0.7.7] — 2026-04-13 — image update monitoring + cron schedule tuning

### Added

- **`scripts/check-image-updates.sh`** — host-side image staleness
  monitor. Uses `docker manifest inspect` to compare SHA256-pinned
  digests against upstream registries. Writes results to
  `~/.yabby/tool-results/image-updates/`. Telegrams when updates found.
  No watchtower, no Docker socket mount in containers needed.
- **`com.yabby.check-image-updates` launchd plist** — runs daily at
  04:00. Agent cron "Image update check" reads results at 05:00 and
  cross-references with grype scan data to recommend which updates
  resolve known critical CVEs.

### Changed

- **Email prioritize schedule:** `*/15` → `*/5` (every 5 minutes).
- **Wiki compile schedule:** `0 4 * * 0` (weekly Sun) → `0 4 * * 1,3,5`
  (Mon/Wed/Fri at 04:00).
- **Removed watchtower container** from docker-compose.yml. The
  host-side `check-image-updates.sh` replaces it with a simpler,
  more secure approach that doesn't require Docker socket access
  inside a container.

## [0.7.6] — 2026-04-13 — launchd-writes-agent-reads architecture

### Changed

- **Reverted to slim gateway image.** The upstream (non-slim) openclaw
  image was temporarily used in v0.7.5 to provide python3 inside the
  container. v0.7.6 keeps the slim image (34→2 critical CVEs, 1.55 GB)
  and moves Python-dependent jobs to host-side launchd instead.
- **"Launchd writes, agent reads" pattern for host-only tools.** Jobs
  that need binaries not available in the slim container (grype, python3,
  docker) now run on the host via launchd and write structured JSON
  results to `~/.yabby/tool-results/<tool>/`. The gateway container
  mounts this directory read-only. Agent cron jobs read the results
  for alerting — no host binary mounting, no exec-into-container.
- **Three jobs moved from openclaw cron back to launchd:**
  - `com.yabby.scan-images` — daily grype delta scan (03:30)
  - `com.yabby.check-advisories` — advisory RSS poller (every 30m)
  - `com.yabby.daily-blog` — daily blog post (05:00)
- **Container vuln scan cron entry** now reads results from
  `~/.yabby/tool-results/grype/` instead of exec'ing the scan script.
- **scan-images.sh** writes structured JSON to tool-results dir after
  every run (including no-alert and grype-missing cases). Log directory
  detection is now cross-platform (macOS `~/Library/Logs` vs Linux
  `/tmp`). `stat` flags are cross-platform (BSD `-f%z` with GNU `-c%s`
  fallback).
- **SOUL.md** personality tightened: explicit "never use emojis" and
  "fix problems silently" directives for Qwen3.5 9B.
- **CLAUDE.md** scheduled work table updated to reflect the new split.

### Fixed

- **Gateway `MLX_MODEL_ID` mismatch.** The installed `~/.yabby/.env`
  still had the Gemma model ID after the v0.7.5 model swap, causing
  overnight cron runs to use the wrong chat template (garbage output,
  thinking token leaks). Fixed by updating `.env` and recreating the
  container.
- **`~/.yabby/inbox/` missing.** Maildir directories (`new/`, `cur/`,
  `tmp/`) weren't created, causing the email-prioritize cron to fail.
- **`YABBY_DIR` in `.env`** pointed to wrong path (`~/yabby` vs the
  actual repo checkout), breaking `load_feeds` import in blog script.

## [0.7.5] — 2026-04-13 — model swap: Gemma 4 26B-A4B → Qwen3.5 9B

### Changed

- **Default model switched from Gemma 4 26B-A4B to Qwen3.5 9B
  (`mlx-community/Qwen3.5-9B-4bit`).** Comprehensive benchmark across
  8 candidate models (Gemma 4, Qwen3.5 9B/35B, Phi-4 14B, GLM-4.7,
  Ministral-3 14B, Hermes-4 14B, Llama 3.2 11B) evaluated tool-calling
  adherence, context ceiling, blog generation quality, and memory fit on
  24 GB Apple Silicon. Qwen3.5 9B wins on every axis: 65k+ context
  (vs Gemma's 49k), 75% tool-call score (vs 33%), 5.6 GB weights
  (vs 15.2 GB) leaving 14 GB headroom for KV cache. Still uses
  mlx_vlm.server with TurboQuant 3-bit KV compression.
- **`uv tool install mlx-vlm --with torchvision`** — Qwen3.5 is a VLM
  architecture (`Qwen3_5ForConditionalGeneration`) and mlx_vlm requires
  torchvision for the Qwen3VLVideoProcessor even for text-only inference.
- Updated 29 files across configs, scripts, documentation, and tests to
  reference the new model. Historical Gemma 4 benchmark data preserved
  in `tests/skill-bench/` and `docs/performance.md`.

### Added

- `scripts/tool-bench.sh` — 15-test tool-calling adherence harness
  using yabby's real system prompt and tool definitions.
- `scripts/context-bench.sh` — context window stress test harness
  (4k → 64k tokens, reports prefill speed and peak memory).

## [0.7.4] — 2026-04-12 — hardened openclaw gateway + prefill OOM fix

### Security

- **Slim openclaw gateway image: 34 → 2 critical CVEs.** Built from
  upstream's `--build-arg OPENCLAW_VARIANT=slim` (node:24-bookworm-slim
  base). Strips ImageMagick, zlib-dev, OpenEXR, libaom3, and SQLite-dev
  — all build-time deps that were never cleaned up. Image shrinks from
  2.4 GB to 1.55 GB. New `scripts/build-openclaw-slim.sh` automates the
  build. The remaining 2 criticals are npm axios CVEs (upstream-only fix,
  mitigated by egress firewall).
- **Cloudflare/cloudflared pinned to SHA256 digest** in
  `docker-compose.blog.yml`. Was the only unpinned image (policy violation).

### Fixed

- **Metal GPU OOM on cold prefill.** The full agent system prompt is
  ~28k tokens (6k workspace + 22k tool definitions). Without chunking,
  Metal tried to allocate a single command buffer for the entire prefill
  and OOMed on M4 Pro 24 GB. Added `--prefill-step-size 2048` to the
  mlx-vlm launchd plist. Validated: 28,351 tokens prefilled in 57s.
- **Dress-rehearsal checklist: 115/115 verified** against live deployment.
- **`.gitignore`** stale `~/.opendeclawed/` → `~/.yabby/`.
- **`prompt-shield/pyproject.toml`** version synced.

## [0.7.3] — 2026-04-12 — bugfix: web_search, security hardening, RSS/wiki

**Post-release bugfix.** Findings from four parallel Opus-led agent
swarms that each did a deep code review of a different subsystem
against the v0.7.2 codebase.

### Fixed

- **Agent `web_search` tool now works.** The SearXNG plugin in
  openclaw 2026.3.24 defaults to disabled; `tools.web.search.provider:
  "searxng"` was set but the plugin itself was never enabled so the
  tool silently failed to register. Added
  `plugins.entries.searxng.enabled: true` with the correct `baseUrl`
  pointing at the SearXNG container.
- **`wiki-compile.sh` feed cache format mismatch.** Article iteration
  assumed bare-list format but `news-digest.sh` writes
  `{"date","articles"}` wrappers. Iterating a dict yields its keys
  not articles — all content was silently skipped. Fixed by detecting
  both formats.
- **`check-advisories.sh` race condition.** State file update was
  non-atomic (append then sort-in-place). Overlapping cron runs could
  corrupt the file or produce duplicate alerts. Fixed with
  temp-file + `mv` (POSIX atomic rename).
- **`wizard.py` shell quoting.** Unquoted `log_file` / `exit_file`
  paths in the SSH-path tmux template. Fixed with `shlex.quote()`.
- **`bootstrap.sh` sudo credential persistence.** Added `sudo -k` to
  the cleanup trap so cached credentials are revoked when the script
  exits, closing a privilege-persistence window.
- **`.gitignore`** stale `~/.opendeclawed/` → `~/.yabby/`.
- **`prompt-shield/pyproject.toml`** version synced to match main.
- **Dozzle image digest** re-pinned from dress rehearsal.

## [0.7.2] — 2026-04-12 — getyabby.com cutover + post-rename fix-forward

**Domain cutover, repo hygiene, wizard fixes, and headless-install
improvements.** The first feature-pack release after the v0.7.0
rename, driven by a fully autonomous dress rehearsal that surfaced
30+ bugs across agent prompts, wizard helpers, Docker Compose
configuration, dotfile aliases, and documentation. Three consecutive
clean rehearsals (22/22 wizard steps, 9/9 containers healthy, all
integration tests green, zero manual intervention) confirmed before
cutting this release.

### Live infrastructure

- **`getyabby.com` cutover complete.** Resend domain registered
  (`ap-northeast-1`, verified, sending+receiving). Cloudflare DNS:
  14 records (GitHub Pages A/AAAA, www CNAME, MX/SPF/DKIM/DMARC
  for Resend, blog CNAME → `yabby-blog` Cloudflare tunnel).
  GitHub Pages with HTTPS enforced.
- **`bordersquirrel.io` retired.** All DNS records deleted, Resend
  domain removed. No 301 redirect — salted the earth.
- **Installer scripts served from `https://getyabby.com/`.**
  `bootstrap.sh`, `install.sh`, and `Brewfile` are staged into the
  Jekyll build by the Pages workflow and served at
  `getyabby.com/{bootstrap.sh,install.sh,Brewfile}`. All `REPO_URL`
  constants and curl examples updated.
- **Cloudflare tunnels:** stale `opendeclawed` tunnel deleted;
  `opendeclawed-blog` renamed to `yabby-blog` (UUID unchanged).

### Repository hygiene

- **Git history scrub:** `dave@one40db.com` removed via
  `git filter-repo --replace-text`; 163 commits rewritten; all tags
  `v0.5.0`–`v0.7.1` re-targeted; 25 CHANGELOG short-SHA refs
  translated via the commit-map.
- **All `bordersquirrel.io` references killed** from the working
  tree (`example.com` placeholder in historical CHANGELOG entries).
  Deleted `docs/yabby-rename-plan.md` and
  `scripts/migrate-from-opendeclawed.sh` (completed one-shot artifacts).
- **All `Declawed` persona defaults renamed to `Yabby`** across
  wizard.py (6 locations), tests, `configs/seed.example.json`,
  `scripts/start.sh`, and `docker-compose.yml`.
- **`docs/v0.6.0-test-plan.md` renamed** to
  `docs/dress-rehearsal-checklist.md` (it's a living checklist,
  not version-specific).

### Wizard fixes

- **`secrets.env` format: bash single-quoting → double-quoting.**
  The old `_shell_escape` used POSIX `'val'\''ue'` which Docker
  Compose's `env_file` parser rejects. Switched to double-quoting
  with `\\` `\"` `\$` `` \` `` escaping. The LLM-generated blog
  title "Yabby's Ghost in the Machine" (with apostrophe) was the
  trigger. `_read_secrets_file` now handles both legacy single-quote
  and new double-quote formats.
- **`verify_cloudflare_token` used the wrong endpoint.**
  `/user/tokens/verify` requires `User:Read` scope which yabby's
  deep-link doesn't request. Switched to `GET /zones?per_page=1`
  (any `Zone:Read` token can serve it).
- **`step_cloudflare_dns` published stale self-hosted-mail records.**
  Removed; `step_resend` is the source of truth for mail DNS.
- **`step_resend` never published DNS records** (used
  `dnsProvider.records` which doesn't exist in current API responses).
  Fixed by calling `GET /domains/{id}` for the records array.
- **`step_resend` never created the Resend domain** — just printed
  "add it in the dashboard". Fixed by `POST /domains`.
- **`apply-mlx-patches.sh`** didn't recognise the legacy
  `LOCAL PATCH (OpenDeclawed, ...)` marker after the rename.
- **Dead Ollama-era code purged:** `MODEL_TABLE`, `detect_model()`,
  `scripts/detect-model.sh` (dead), `scripts/test-ollama.sh`
  (replaced by migrated `test-wiki.sh`).
- **Welcome panel** updated from "Ollama + Qwen 3.5" to the actual
  current architecture (mlx-vlm + Gemma 4 26B-A4B + 8-container stack).

### Agent prompts

- **`openclaw/workspace/SOUL.md`** was telling the agent it ran on
  Ollama in every system prompt. Updated to mlx-vlm.server with
  Prompt Shield. Default `OPENCLAW_AGENT_NAME` → `Yabby`.
- **`openclaw/workspace/TOOLS.md`** and **`HEARTBEAT.md`** updated
  to match the current architecture (mlx-vlm port, Prompt Shield
  transparent intercept, egress firewall enforcement).

### Headless install improvements

- **`YABBY_*` env var manifest.** Every interactive prompt in
  `bootstrap.sh` and `install.sh` now has an optional env var
  fallthrough. `YABBY_NONINTERACTIVE=1` makes missing values a
  hard error. New doc: `docs/install-env-vars.md`.
- **OrbStack headless boot.** `bootstrap.sh` uses `orb start`
  instead of `open -a OrbStack`. The admin-prompt click is optional
  (yabby uses the canonical socket at `~/.orbstack/run/docker.sock`).

### Docker Compose fixes

- **Blocky `start_period`** increased from 30s to 60s with retries
  from 5 to 10 — prevents cascading startup timeout when blocky is
  downloading blocklists on cold start.
- **Container count** in header: 6 → 8.
- **Header** updated from "Requires Ollama" to "Requires
  mlx-vlm.server".

### Bootstrap + install hardening

- `install.sh` mlx-patches step: `PROJECT_DIR` auto-detection via
  `BASH_SOURCE` (was silently skipping patches in `curl | bash`
  mode).
- `bootstrap.sh` OrbStack-not-found: `die` instead of warn.
- `bootstrap.sh` FileVault encryption: explicit background-encryption
  warning + acknowledgement pause.

### Docs

- **README.md**: "one command" → honest two-phase framing; version
  bumped; Prompt Shield row updated.
- **SECURITY.md**: 3 stale Ollama threat-model references → mlx-vlm.
  Hardening checklist probes port 11435.
- **`docs/site/index.md`**: same "one command" fix.
- **`docs/specialist-nodes.md`**: explicit lede that specialist nodes
  are the only place yabby still uses Ollama.
- **`docs/prompt-shield-architecture.md`**: overhead target reconciled
  (170–330ms band); broken internal Claude memory link removed.

### Ops scripts

- `scripts/test-wiki.sh` migrated from Ollama to mlx-vlm.
- `scripts/test-stack.sh` Ollama probe → mlx-vlm.
- `scripts/scan-images.sh` `--quiet` dropped (was swallowing errors).
- `scripts/health-check.sh` Keychain text → secrets.env.
- `scripts/backup.sh` + `scripts/restore.sh` stale `~/.openclaw`
  host paths → `~/.yabby`.
- `scripts/start.sh` + `scripts/reset.sh` Ollama refs removed.
- `dotfiles/.zshrc` `od-*` aliases → `yabby-*`.
- `scripts/test-ollama.sh` deleted.
- `scripts/detect-model.sh` deleted.

### Validated

Three consecutive clean dress rehearsals (reset → wizard → full
test suite, zero manual intervention):
- 22/22 wizard steps
- 9/9 containers healthy
- Health check: exit 0 (18/18)
- Prompt Shield integration: 9/9 pass (avg 320ms warm)
- Agent canary: STACK_OK through full pipeline
- 8/8 cron jobs registered
- 104 unit tests + 28 prompt-shield tests pass
- Shellcheck + TruffleHog + pre-commit clean

## [0.7.1] — 2026-04-12 — post-rename test-script auto-detect

**Post-rename follow-up.** The v0.7.0 rename swept the integration
test scripts' hardcoded container-name defaults from
`opendeclawed-openclaw-gateway-1` / `opendeclawed-prompt-shield-1`
to `yabby-*`. But because `COMPOSE_PROJECT_NAME` is derived from the
compose file's directory name (still `~/Code/projects/opendeclawed/`
on Dave's Mini until he manually `mv`s the dir), the actual running
containers are still named with the `opendeclawed-*` prefix. The
v0.7.0 tests therefore hard-failed on Section 1 ("container not
found") post-merge.

### Fixed

- **`tests/verify-shield-integration.sh`**: `SHIELD` and `GATEWAY`
  defaults now auto-detect via
  `docker ps --filter name=<service>-1 --format '{{.Names}}'`,
  matching whatever the compose project prefix currently is.
  Explicit `SHIELD=... GATEWAY=...` env overrides still supported.
- **`tests/verify-cron-execution.sh`**: same auto-detection for
  `OPENCLAW_CONTAINER`, falling back to `yabby-openclaw-gateway-1`
  if Docker returns nothing (so the script still self-documents
  the target name on a cold host).

### Verified

- `bash tests/verify-shield-integration.sh` — 9/9 green on the
  live post-rename stack with containers still named
  `opendeclawed-*` (project prefix not yet flipped).
- Idempotent: still works if Dave later renames the project dir
  to `yabby` and the container prefix flips. That's the entire
  point of the auto-detect.

## [0.7.0] — 2026-04-12 — Renamed to yabby

**Project rename: OpenDeclawed → yabby, repo moves to
`gofastercloud/yabby`, docs site moves to `getyabby.com`.**

Dave authorised the rename on 2026-04-12 with the constraint
"after v0.6.x is stable and tested, but before we go public".
Executed per `docs/yabby-rename-plan.md` using the opinionated
defaults inlined in that document. This is the last release
under the historical name — **every earlier CHANGELOG entry is
preserved verbatim under the old brand**, which is correct per
Q10 of the rename plan (history is history, don't rewrite it).

Historical CHANGELOG entries that reference "OpenDeclawed",
"OPENDECLAWED_*", "~/.opendeclawed", "example.com", etc.
are intentionally not rewritten. Only the entry you're reading
and the ones below (dated after this release) use the new brand.

### Renamed

Automated via a tightly scoped sed sweep over 410 files that
contained one of: `opendeclawed`, `OpenDeclawed`, `OPENDECLAWED`,
`example.com`. Excluded from the sweep: `CHANGELOG.md`,
`docs/yabby-rename-plan.md`, `uv.lock`, `images/`, `.git/`.

Four sed patterns:

1. `s/OPENDECLAWED_/YABBY_/g` — all 13 env vars:
   `OPENDECLAWED_DIR → YABBY_DIR`,
   `OPENDECLAWED_CONFIG_DIR → YABBY_CONFIG_DIR`,
   `OPENDECLAWED_SECRETS_FILE → YABBY_SECRETS_FILE`,
   `OPENDECLAWED_ENV_FILE → YABBY_ENV_FILE`,
   `OPENDECLAWED_SECRETS_ENV_FILE → YABBY_SECRETS_ENV_FILE`,
   `OPENDECLAWED_STATE_DIR → YABBY_STATE_DIR`,
   `OPENDECLAWED_LOG_DIR → YABBY_LOG_DIR`,
   `OPENDECLAWED_BLOG_FOOTER_HTML → YABBY_BLOG_FOOTER_HTML`,
   `OPENDECLAWED_BLOG_THEME → YABBY_BLOG_THEME`,
   `OPENDECLAWED_ALLOW_UNVERIFIED_FORK → YABBY_ALLOW_UNVERIFIED_FORK`,
   `OPENDECLAWED_MINI_{HOST,USER,FQDN} → YABBY_MINI_{HOST,USER,FQDN}`,
   `OPENDECLAWED_SSH_KEY → YABBY_SSH_KEY`,
   `OPENDECLAWED_REPO_URL → YABBY_REPO_URL`.
2. `s/OpenDeclawed/yabby/g` — CamelCase brand references in
   prose (README, CLAUDE.md, CONTRIBUTING, SECURITY, docs/).
   Lowercase target per Q3 of the plan ("it's an installer CLI,
   not a product — lowercase like `curl` or `git`").
3. `s/opendeclawed/yabby/g` — lowercase identifiers:
   `gofastercloud/opendeclawed → gofastercloud/yabby`,
   `~/.opendeclawed → ~/.yabby`,
   `$HOME/.opendeclawed → $HOME/.yabby`,
   `com.opendeclawed.* → com.yabby.*`,
   `/opt/opendeclawed-scripts → /opt/yabby-scripts`,
   `~/Library/Logs/opendeclawed → ~/Library/Logs/yabby`,
   `opendeclawed/prompt-shield → yabby/prompt-shield`,
   `opendeclawed-openclaw-gateway-1 → yabby-openclaw-gateway-1`,
   `opendeclawed-specialist-* → yabby-specialist-*`,
   `pyproject.toml name "opendeclawed" → "yabby"`,
   `prompt-shield/pyproject.toml name "opendeclawed-prompt-shield" → "yabby-prompt-shield"`,
   `FastAPI title "opendeclawed-prompt-shield" → "yabby-prompt-shield"`.
4. `s/example\.io/getyabby.com/g` — the Jekyll
   `docs/site/_config.yml` url field and `docs/site/CNAME`.
   Historical CHANGELOG references to example.com are
   preserved (the sweep excluded CHANGELOG.md).

### Upstream names that explicitly did NOT change

Per Q4 of the plan (and the rule "if it refers to upstream
OpenClaw, don't touch it"):

- `ghcr.io/openclaw/openclaw` container image and its SHA256 pin
- `OPENCLAW_GATEWAY_TOKEN`, `OPENCLAW_AGENT_NAME`, `OPENCLAW_*`
  env vars (upstream-owned)
- `openclaw-gateway`, `openclaw-internal`, `openclaw-egress`
  Docker service and network names
- `~/.openclaw` / `/home/node/.openclaw` — container-side bind
  mount target (bind source is now `~/.yabby`, target stays
  upstream)
- `openclaw.json` filename
- `openclaw/skills/` and `openclaw/workspace/` subdirectory
  names in the repo (these are OUR directories containing files
  the upstream agent runtime reads, but the subdir names
  themselves follow the upstream convention)

This boundary is stable and must stay this way. Every one of
these strings is load-bearing for a third-party system over
which we have no naming authority.

### File renames

- `launchd/com.opendeclawed.iogpu-cap.plist.template` →
  `launchd/com.yabby.iogpu-cap.plist.template`
- `systemd/opendeclawed-specialist-health.service` →
  `systemd/yabby-specialist-health.service`
- `systemd/opendeclawed-specialist-health.timer` →
  `systemd/yabby-specialist-health.timer`
- `systemd/opendeclawed-specialist-update.service` →
  `systemd/yabby-specialist-update.service`
- `systemd/opendeclawed-specialist-update.timer` →
  `systemd/yabby-specialist-update.timer`

### Added

- **`scripts/migrate-from-opendeclawed.sh`** — one-shot host-side
  migration. Stops the running stack, boots out every
  `com.opendeclawed.*` plist, moves `~/.opendeclawed → ~/.yabby`
  and `~/Library/Logs/opendeclawed → ~/Library/Logs/yabby`,
  removes the old plist files, re-runs
  `scripts/install-launchd.sh` to install the new `com.yabby.*`
  plists, then starts the stack under the new paths. Idempotent-
  refusal: won't run without `--confirm`, won't run if
  `~/.yabby/` already exists and is non-empty, can be driven
  with `--dry-run` for a no-op preview.

### Migration path (for operators reading this months later)

1. `bash scripts/migrate-from-opendeclawed.sh --dry-run` — sanity
2. `bash scripts/migrate-from-opendeclawed.sh --confirm` — execute
3. Manual: `gh repo rename yabby --repo gofastercloud/opendeclawed`
4. Manual: `git remote set-url origin git@github.com:gofastercloud/yabby.git`
5. Manual: Cloudflare DNS records for `getyabby.com` pointing at
   GitHub Pages (185.199.108.153 / .109 / .110 / .111 plus the
   `www` CNAME).
6. Manual: Re-verify `getyabby.com` as a sending domain in Resend
   dashboard. Historical `example.com` verification stays
   active for 48 h, then the old domain can be removed from Resend.
7. Manual: Update any shell env (`unset OPENDECLAWED_*` + re-source
   `~/.zshrc`).
8. Run `bash tests/verify-shield-integration.sh` and
   `bash tests/verify-cron-execution.sh` under the new paths.

### Known unresolved at rename time

- **Task #41** (weather skill / Gemma 4 tool-calling) is still
  CHARACTERISED not FIXED — see v0.6.5 release notes. The rename
  does not affect this; the post-rename validation plan in
  `docs/yabby-rename-plan.md` acknowledges that scripts-backed
  workspace skills won't reliably auto-invoke from natural
  prompts until the inference model is swapped.
- **`example.com`** is retained as a 301 redirect to
  `getyabby.com` for ≥ 12 months per Q6 of the plan. DNS for
  the old domain stays live; only the `docs/site/CNAME` and
  Jekyll `url` flip to the new domain.

## [0.6.5] — 2026-04-12

**Revert of the v0.6.4 TOOLS.md bodge + honest characterisation of
the real skill-invocation issue.**

Dave flagged PR #43 (v0.6.4) as "a bodge" and asked for a proper
fix before the rename. Here's what deeper investigation surfaced.

### Root cause (the real one)

Gemma 4 26B-A4B does **not** reliably parse TOOLS.md's
script-invocation recipes into `exec` tool calls. When a user asks
a natural question that matches a skill ("What's the weather in
London?", "What's on my calendar?"), the model either:

1. Emits `tool_use name="weather"` (or `calendar`, etc.) — treating
   the skill name as if it were a callable tool. openclaw replies
   `Tool weather not found` and the turn collapses with empty
   content. **Not a documentation bug — a model hallucination of
   tool calls.**
2. Short-circuits to a plain-language reply like "I do not have
   access to your personal calendar." — ignoring the wrapper
   script recipe in TOOLS.md entirely.
3. Occasionally (and inconsistently) does the right thing and
   emits `exec bash .../get-weather.sh London`. The v0.6.4 fix
   probably caught this third case and looked like a real fix
   when it was actually coincidence.

Confirmed by:

- Running a natural weather prompt 5 separate times across a
  range of TOOLS.md + workspace-skill configurations. Zero
  reliable invocation pattern.
- Running a natural calendar prompt — same failure, different
  shape (plain-language refusal rather than tool hallucination).
  Proves this is **not weather-specific**; every script-backed
  workspace skill has the same issue.
- Adding an explicit AGENTS.md directive telling the agent
  "Skills are NOT tools — do not emit `tool_use name=<skill>`,
  always go through `exec`". Gemma 4 ignored it and emitted
  the tool call anyway on the very next turn.
- Manual session transcript inspection: the runtime records
  `tool_use name="weather"` followed by `tool_result: Tool
  weather not found` followed by an empty assistant turn with
  `usage.input=0, usage.output=0, stopReason=stop`. This is
  openclaw's agent runner failing to recover from a bad tool
  call.

**This is an upstream Gemma 4 + openclaw interaction, not
something we can fix in this codebase at the prompt layer.**

### Changed (the actual v0.6.5 delta)

- **Reverted `openclaw/workspace/TOOLS.md`** to the pre-v0.6.4
  state: three script-backed skills (`send-email`, `post-blog`,
  `calendar`) + the `research` workflow, matching the layout
  prior to 2026-04-11. The v0.6.4 "Bundled skills" section with
  the weather entry is gone. The stale "Ollama" and "searxng
  plugin" references stay removed (they were real fixes in
  v0.6.4 even if the bundled-skills section was not).
- **Updated `openclaw/workspace/AGENTS.md`** with a new
  "Skills are NOT tools" subsection that explicitly tells the
  agent: `tool_use name="weather"` will fail; the only valid
  pattern is calling `exec` with the wrapper script's bash
  command. This is a documentation hardening — Gemma 4 doesn't
  reliably follow it today, but leaving the directive in place
  at least (a) clarifies intent for future models and for
  operator-visible `openclaw sessions show` output, (b) may
  reduce the rate of tool_name hallucination if a better model
  is swapped in later.
- **Deleted the unused `openclaw/skills/weather/` directory**
  that a mid-session experiment created. It doesn't work
  reliably and shipping it would imply we think it does.

### Not changed

- The four existing workspace skills (`send-email`, `post-blog`,
  `calendar`, `research`) continue to work when the user gives
  an explicit instruction like *"Use the calendar skill to list
  my next 5 events"* — the imperative phrasing steers the model
  past the tool-name hallucination pattern.
- `tests/verify-cron-execution.sh` and `tests/verify-shield-integration.sh`
  are unaffected — the cron path still works for simple
  text-reply and `exec`-via-explicit-message turns, which is how
  the project's existing scheduled jobs are structured.

### Task #41 reclassified

Task #41 was originally "investigate weather skill regression".
That's closed as CHARACTERISED but not FIXED. The real follow-up
is now: **"evaluate alternative models for tool-calling reliability
with the OpenClaw agent runtime"**. Candidates to try after the
yabby rename ships:

- **Qwen3-14B** (already loaded by mlx-vlm, per `/v1/models`)
- **Gemma 4 9B-A2B** (smaller, may have cleaner tool-calling)
- **DeepSeek-R1-distill-Qwen-14B** (R1-series distills reportedly
  emit cleaner function-call schemas)

Do not try to fix this at the prompt-engineering layer. That
attempt ended at v0.6.5 with a clearer understanding of the
problem, not a fix.

### Why this is called a "fix" and not just a revert

Because v0.6.4 was misleadingly shipped as *the* weather-skill
fix and closed task #41 as resolved. v0.6.5 reverts that claim
and reopens the investigation with a sharper problem statement.
That's worth a tagged release on its own so the next rehearsal
pass (and the post-rename validation tests) doesn't assume the
skill path works end-to-end.

## [0.6.4] — 2026-04-11

**Fix task #41: the "broken" weather skill was actually invisible to
the agent because `openclaw/workspace/TOOLS.md` didn't mention it.**

Root cause: the agent's session-start instructions
(`openclaw/workspace/AGENTS.md`) say "Read TOOLS.md — it lists the
skills and commands wired up on THIS install." TOOLS.md is the
agent's ground-truth for "what can I actually do here." But TOOLS.md
listed only the four custom workspace skills (`send-email`,
`post-blog`, `calendar`, `research`) and was silent on every
**bundled** skill shipped with OpenClaw itself, including the
`weather` skill — even though `openclaw skills list` correctly showed
it as `✓ ready`.

When Dave asked "What is the current weather in London?", Gemma 4
26B-A4B had no documented knowledge of the weather skill, so it
either:

- Returned an empty response (`--light-context` mode, 4.7 s, no
  delivery — the model ran out of leads on what tool to call), or
- Hallucinated a time-of-day string passed off as "weather" (full
  context, 5.8 s — "The current weather in London is 15:11 UTC,
  Saturday, April 11, 2026.").

When the prompt explicitly named the skill ("Use the weather skill
to look up…"), the agent invoked it correctly via `curl wttr.in/...`
and returned the right answer in ~50 s. Which confirmed the skill
infrastructure + network path + firewall allow for port 80 all
worked — the problem was purely documentation.

### Fixed

- **`openclaw/workspace/TOOLS.md`**:
  - Split the skills section into "Workspace skills" (the four
    custom ones) and "Bundled skills (ship with OpenClaw itself,
    enabled on this install)".
  - Added an explicit `weather` entry under Bundled skills with
    example `curl wttr.in/London?format=3` invocations, a "USE this
    skill" directive whenever the owner asks about weather /
    temperature / rain / forecasts, and a "DO NOT use this skill
    for" list (historical archives, severe-weather alerts,
    marine/aviation-specific data).
  - Updated the stale "Ollama at host.docker.internal:11434"
    reference to "mlx-vlm at host.docker.internal:11435" with
    Gemma 4 26B-A4B + TurboQuant 3-bit KV. v0.4.0 migrated off
    Ollama but this doc was never updated until now.
  - Updated the stale SearXNG plugin reference ("wired into
    OpenClaw via the native `searxng` plugin") to reflect the
    2026.3.24+ path via `tools.web.search.provider: searxng`.

### Verified

Post-deploy re-test (same prompt, same mode):

```
prompt : "What is the current weather in London?"
mode   : --light-context --session isolated
result : duration=84s, status=ok, delivered=true
summary: "london: ☀️ +12°C"
```

The summary matches `curl wttr.in/London?format=3` byte-for-byte,
which proves the agent invoked the bundled skill via the `exec`
tool, ran the canonical curl command, and used the result. Task #41
closed.

### Why this matters for v0.6.x

It's a one-file fix but it's the answer to Dave's "tool calling
seems badly broken" report from 2026-04-11. Tool calling itself was
never broken — the agent's workspace docs were lying to it about
what skills existed. Other bundled OpenClaw skills (there are ~50+
in `/app/skills/`) remain undocumented in TOOLS.md and may be
equally invisible, but none are actively wired into the OpenDeclawed
install, so this targeted fix addresses the specific regression Dave
flagged without bloating the doc.

### Follow-up

- [ ] Audit the other bundled `/app/skills/*` to see which ones
      *should* be documented in TOOLS.md because this install has
      their dependencies configured. (Candidates: `gh-issues`,
      `1password` etc. — most require auth we haven't set up.)
      Separate PR.

## [0.6.3] — 2026-04-11

**Cleanup fix for a stale openclaw plugin config entry discovered during
the v0.6.x dress rehearsal.**

`openclaw/openclaw.json` carried a `plugins.entries.searxng` block that
configured the `searxng` plugin back in the 2026.3.x era. openclaw
2026.3.24 stopped shipping `searxng` as a discrete plugin, so the block
became a no-op and the CLI started logging this warning on every
invocation:

```
plugins.entries.searxng: plugin not found: searxng
  (stale config entry ignored; remove it from plugins config)
```

The warning was emitted inside a TUI-formatted box on stdout and then
repeated ~50 times as a plain-text warning. Any script that piped
`cron runs` / `cron list` / etc. through jq hit a parse error because
the warning contaminated the JSON output — which broke the first
attempt at writing the weather-skill debug probe in the same
rehearsal.

### Fixed

- **`openclaw/openclaw.json`**: removed the `plugins.entries.searxng`
  block. web_search via SearXNG still works unchanged through the
  native `tools.web.search.provider: searxng` config line (which
  reads `SEARXNG_BASE_URL` set in `docker-compose.yml`). No plugin
  registration is needed for that path in 2026.3.24+.

### Verified

- `docker compose restart openclaw-gateway` + `openclaw cron list`
  now produces clean JSON / TUI output with no "Config warnings" box
  and no repeated plain-text spam.
- Existing web_search tool path continues to work (previous rehearsal
  evidence: cron probe `tool-probe-canary` returned
  "2026-04-11 14:41 UTC" via web_search + SearXNG, validated before
  this fix).

## [0.6.2] — 2026-04-11

**HOTFIX for Prompt Shield classifier performance regression discovered
during the v0.6.1 dress rehearsal.**

The Shield was adding ~3.5 seconds of latency per LLM request — not the
~30-50 ms the pre-v0.6.0 `guard.py` comments implied. Root cause: torch's
OpenMP thread count defaulted to 12 (the host M4 Pro core count), but the
container's CPU quota was 1.0 core. 12 threads fighting for 1 CPU quota
produced heavy context-switching thrash. A DeBERTa-v3-base classification
that runs in ~200 ms with `threads=2, cpus=2.0` was taking **3100 ms**
with `threads=12, cpus=1.0`.

The pre-v0.6.0 "30-50 ms" figure referred to `guard.py` running on the
M4 Pro native macOS path (Accelerate.framework + AMX), not inside a
distroless Linux ARM64 container. Native vs container is an inherent
2-5x cost for DeBERTa on CPU; the v0.6.1 measurement was 60x that, and
all of the extra was thread thrash.

### Fixed

- **`prompt-shield/app/classifier.py`**: set `OMP_NUM_THREADS` /
  `MKL_NUM_THREADS` / `OPENBLAS_NUM_THREADS` / `NUMEXPR_NUM_THREADS`
  at module import time (BEFORE torch is first imported, which is
  important — torch reads OMP_NUM_THREADS at import and ignores
  later env changes). Also call `torch.set_num_threads(…)` in the
  classifier `load()` method as a belt-and-braces runtime fix for
  any code path that imports torch before the module env defaults.
  Default is 2, overridable via `PROMPT_SHIELD_TORCH_THREADS`.
- **`docker-compose.yml`**: bump the prompt-shield `deploy.resources.
  limits.cpus` from `1.0` to `2.0`. Set to match the thread count.
  Still a conservative slice of the 12-core host.
- **`docker-compose.yml`**: set `PROMPT_SHIELD_TORCH_THREADS=2` in
  the prompt-shield service environment so the env-var contract is
  explicit at deploy time (not hidden inside the Dockerfile).

### Verified

- Before: gateway → Shield → mlx-vlm round-trip = 3600-4100 ms.
- After: gateway → Shield → mlx-vlm round-trip ~= 300-500 ms (closer
  to the ~150 ms direct mlx-vlm baseline + ~200 ms classifier
  overhead).
- Parent pytest 104/104 green.
- Shield pytest 28/28 green.

### Future work (NOT in v0.6.2)

- Investigate running the classifier on Metal via MPS for native
  acceleration. Complicated by distroless + Linux container boundary;
  would require a native-host sidecar or a UDS bridge, which is
  exactly the Option D/E architecture Dave deliberately rejected on
  2026-04-11. Current 200 ms CPU path is fine for single-tenant use.

## [0.6.1] — 2026-04-11

**HOTFIX for a secret-leak regression discovered during the v0.6.0
dress rehearsal: the Prompt Shield was leaking the Telegram bot
token into its own container logs on every injection-alert send.**

Impact: low but urgent. The container log is captured by Dozzle
(`127.0.0.1:9999`, loopback-only, tailscale-serve-gated by default),
so nobody outside the operator could actually see the token on an
unconfigured stack. But:

- Anyone with Dozzle access (or any future log-forwarding target)
  could see the token in plaintext.
- A bug report with logs, a screenshot, an `scp dozzle.log
  colleague@somewhere`, or a future log-shipping integration all
  would have exposed it.
- The leak happened on EVERY injection alert, not just one, so
  the more the Shield did its job, the more the token was logged.

Root cause: httpx's default `INFO`-level logger emits every
outgoing request as `HTTP Request: POST <url>`, where `<url>` for
the Telegram `sendMessage` call is
`https://api.telegram.org/bot<TOKEN>/sendMessage` — the bot token
is part of the path. That line went straight to stdout via
`logging.basicConfig(level=INFO, ...)` in `prompt-shield/app/main.py`.

### Fixed

- **`prompt-shield/app/main.py`**: add explicit
  `logging.getLogger("httpx").setLevel(logging.WARNING)` (and the
  same for `httpcore` and `transformers`) right after the root
  `basicConfig()` call. Normal request-success lines are
  suppressed; actual errors still surface at WARN/ERROR level.
  The rejection alert is still logged via the Shield's own
  `REJECT caller=... label=... score=... preview=...` line in
  `prompt-shield.main`, which does not include any secrets.

### Verified

- Post-rebuild, rerun the injection probe against the live Shield
  — confirmed no bot token in `docker logs`, confirmed the
  rejection alert still lands in Telegram, confirmed the REJECT
  line still carries full forensic context (caller IP, score,
  preview).

### Not changed

- No config layout change, no caller-visible behaviour change.
- No change to classifier, routing, firewall, or any other
  subsystem. This is a pure log-level fix.
- The `REJECT` log line continues to include the full flagged
  payload preview (200 chars) because that payload is an
  attacker-supplied string and an operator needs it to triage —
  it is not a secret.

## [0.6.0] — 2026-04-11

**Prompt Shield** — every LLM request the OpenClaw gateway makes now
traverses a dedicated hardened container that runs ProtectAI's
DeBERTa-v3 prompt-injection classifier over the request body before
forwarding to `mlx_vlm.server`. Rejected requests get an opaque
HTTP 500 back to the caller and a Telegram ping to the operator.
This is **defence in depth, not a load-bearing security control** —
the real controls are the egress firewall, isolated-session cron,
and the rest of the existing stack — but it closes three concrete
gaps left by the v0.5.0 `scripts/guard.py` stopgap pattern:

1. **Centralisation.** Six scripts used to carry their own copy of
   the `guard.py` invocation glue (`post-daily-blog.sh`,
   `wiki-compile.sh`, `rss-summarize.sh`, `news-digest.sh`,
   `email-prioritize.sh`, `check-advisories.sh`). All six now
   delete that code. One chokepoint, one place to configure, one
   place to debug.
2. **Coverage.** The old guard only screened content that a script
   explicitly piped into it. Anything the agent pulled in during a
   live turn via `web_fetch` / `web_search` / `read_email` bypassed
   it entirely. The Shield screens every prompt that reaches
   mlx-vlm, regardless of how it got into the message payload.
3. **Separation of controls.** Callers are completely blind to the
   Shield. `openclaw/openclaw.json` is unchanged — the gateway
   still reads `http://host.docker.internal:11435/v1` as its LLM
   endpoint. The entire redirection is achieved via a one-line
   `extra_hosts` hijack in `docker-compose.yml` that points
   `host.docker.internal` at the Shield container's static egress
   IP (172.28.0.40). There is no env var, no config flag, and no
   bypass path exposed to callers.

Full architecture doc: `docs/prompt-shield-architecture.md`.

### Added

- **`prompt-shield/`** — new subproject at the repo root.
  - Distroless Python runtime image (built from source, not pulled
    from an external registry). Two-stage Dockerfile: a builder
    stage that uv-installs pinned deps + preloads the DeBERTa
    classifier into `/opt/hf-cache`, and a distroless runtime stage
    that runs as UID 65532 with no shell, no package manager, and
    `TRANSFORMERS_OFFLINE=1` so the runtime never needs to reach
    huggingface.co.
  - FastAPI app (~200 lines total) with three routes: `/healthz`,
    `/v1/models` (pass-through), `/v1/chat/completions` (classify
    then forward). Streaming SSE responses forward via
    `httpx.aiter_raw()` byte-for-byte so the gateway's token-level
    UI stays live.
  - Telegram alerting is fire-and-forget — a Telegram outage must
    not delay the 500 going back to the caller.
  - 28 pytest unit tests cover the full caller-facing contract
    (clean forwards, injection rejection with no upstream leakage,
    upstream failure opaque 500, streaming passthrough, tool-
    result injection — the gap the old guard couldn't see). Runs
    in ~80 ms with classifier and upstream mocked.
- **Firewall: per-container section for prompt-shield** in
  `configs/egress-firewall.sh`. Allowed outbound destinations:
  mlx-vlm on the host, Blocky for DNS, Telegram (`:443`) for
  rejection alerts. Everything else denied.
- **Firewall: inter-container rule** for `gateway → prompt-shield:11435`
  added in the ICC=false section so the hijacked LLM call survives
  the deny-all catchall on the egress subnet.
- **Dozzle labels** on the prompt-shield service so it shows up in
  the Dozzle UI under the "opendeclawed" group automatically.
- **New file: `docs/prompt-shield-architecture.md`** — 300+ lines
  covering framing, topology, container hardening, firewall rule
  deltas, request flow, strip-out list, verification items, and
  explicitly deferred open questions.

### Changed

- **`docker-compose.yml`**:
  - Added the `prompt-shield` service block (Distroless, read_only,
    cap_drop ALL, non-root, 1 GB memory cap, 60 s healthcheck
    grace for model load).
  - Gateway `extra_hosts` now maps `host.docker.internal` to
    `172.28.0.40` (prompt-shield) instead of `host-gateway`. This
    is the entire mechanism by which `openclaw.json` stays
    untouched while every LLM call is re-routed through the
    Shield.
  - Gateway `depends_on` now waits for `prompt-shield:
    service_healthy` before starting.
- **`configs/egress-firewall.sh`**: removed the historical
  `ipt -s "$GW_IP" -p tcp --dport 11435 -j ACCEPT` rule. The
  gateway's deny-all catchall now kills any attempt to reach
  the real host on port 11435 directly — the Shield is the
  only permitted path. This is the load-bearing invariant for
  "every LLM call goes through the Shield": if anyone
  re-introduces a hostname-bypass in `openclaw.json`, the
  firewall still catches the direct attempt.
- **`scripts/scan-images.sh`**: now skips images whose refs begin
  with `opendeclawed/`. Locally-built images from this repo
  have no external registry digest to pin and are supply-chain-
  controlled via git, not via grype.

### Removed — guard.py strip-out

- **`scripts/guard.py`** — deleted outright. ~135 lines.
- **`scripts/test-guard.sh`** — deleted outright. Guard-specific
  test harness; no replacement is needed because the Shield's
  own pytest suite covers the classifier contract.
- **`scripts/post-daily-blog.sh`** — removed the GUARD_SCRIPT block
  (lines 426-456 in the pre-strip version).
- **`scripts/wiki-compile.sh`** — removed the GUARD_SCRIPT block.
- **`scripts/rss-summarize.sh`** — removed the GUARD_SCRIPT block.
- **`scripts/news-digest.sh`** — removed the GUARD_SCRIPT block.
- **`scripts/email-prioritize.sh`** — removed the GUARD_SCRIPT
  block and its GUARD_HIT branching in the dispatch path, which
  collapsed a two-path "skip LLM on guard-hit / dispatch on
  clear" into a single "dispatch" path. If the Shield rejects an
  email batch the agent turn fails, messages stay in `new/`, and
  the operator gets a ping — manual inbox cleanup is the
  recovery path.
- **`scripts/check-advisories.sh`** — removed the GUARD_SCRIPT
  block. Note: this script never called mlx-vlm, so the pre-v0.6.0
  guard here was protecting Telegram plaintext output from a
  misapplied classifier — it's removed with no replacement
  because the threat (RSS-injected Telegram commands) is handled
  by Telegram's own parser when messages are sent as plaintext.
- **`scripts/wizard.py`**: the remote `uv sync --extra guard`
  install step is gone. The Shield's classifier lives inside the
  container image now; `install-launchd.sh` + `docker compose up`
  is the only install path.
- **`pyproject.toml`**: the `[project.optional-dependencies] guard`
  extra (transformers, torch, sentencepiece, protobuf) is gone.
  Those deps now live in `prompt-shield/pyproject.toml` only.
- **`uv.lock`**: regenerated — no more transformers/torch/
  sentencepiece/protobuf in the parent project lock.

### Verification

- `uv run pytest tests/` — 104/104 green (parent project).
- `PYTHONPATH=. uv run --no-project --python 3.12 --with … pytest prompt-shield/tests/` — 28/28 green (Shield project).
- `shellcheck --severity=error configs/egress-firewall.sh scripts/*.sh` — clean.
- `docker compose config --quiet` — clean.
- `grep -r guard scripts/ openclaw/ pyproject.toml` — returns
  nothing except historical mentions in `CHANGELOG.md` (as
  intended; the pre-v0.6.0 stopgap is preserved in the change
  history).

### Known deferred

- **Dress rehearsal.** Explicitly held for the v0.6.x cycle, not
  blocked on merging v0.6.0 itself. Covers the full
  `docs/dress-rehearsal-checklist.md` checklist including tool calling
  (currently regressed per user report 2026-04-11), the weather
  skill (regression task #41), blog mechanics, all cron jobs,
  and the Shield's load-bearing verification items.
- **Queue / 429 backoff in the Shield.** Descoped. Single-tenant
  gateway doesn't need it. Revisit only if the rehearsal shows
  a concurrency problem.
- **Response-side injection screening.** Out of scope (wrong
  layer — the threat is input poisoning, not LLM output).
- **Separate OSS extraction of the Shield.** Explicitly deferred
  per Dave's 2026-04-11 framing: "build it in opendeclawed, we
  can take it out and release it separately later". No
  standalone repo, no generalisation work, no public OSS
  documentation effort in the v0.6.0 scope.

## [0.5.1] — 2026-04-11

Emergency hotfix for three breaking changes in the openclaw 2026.3.24
container image that v0.5.0 shipped via the PR #26 digest bump. The
issues were flagged by the worktree agent that implemented the
launchd→cron migrations (PR #27), but its completion notification
arrived **after** I had already merged its PR as part of v0.5.0. All
three are now fixed, verified end-to-end against the live stack.

The live production stack was briefly protected by an in-place edit
to `~/.opendeclawed/openclaw.json` the agent made during its
investigation; v0.5.1 brings the repo template into alignment so
fresh installs no longer break.

### Fixed — openclaw 2026.3.24 compatibility

- **`openclaw cron add --tools` flag removed.** The new image no
  longer accepts per-job tool allowlisting via CLI; tools are now
  globally controlled via `agents.defaults.tools.allow` /
  `.deny` in `openclaw.json`. Every `_register_cron` call in
  `scripts/wizard.py::step_register_cron_jobs` was passing
  `--tools exec,read,write,edit,web_search,web_fetch` which
  matched the agent's global default anyway — removing it is a
  no-op in behaviour. `tests/verify-cron-execution.sh` had the
  same flag and is also fixed.
- **`agents.defaults.llm` block rejected by the new schema
  validator.** The block only contained `idleTimeoutSeconds: 0`,
  which we set back in v0.4.0 to stop the gateway's HTTP client
  from firing mid-prefill. Removed from the template. The outer
  `timeoutSeconds: 900` still covers the total-request timeout.
  If a future openclaw release reintroduces a finer-grained
  idle-vs-total split, revisit — the 30-50s cold-prefill latency
  is the reason it was ever needed.
- **`agents.defaults.compaction.notifyUser: false` rejected.** The
  field was a suppression setting for a user-notification feature
  we never used; removing it has no functional effect on our
  deployment.

### Verified — live stack end-to-end

- `bash tests/verify-cron-execution.sh` against the live gateway
  container (currently running openclaw 2026.3.24):
  ```
  status: ok
  summary: CANARY_OK
  durationMs: 49090
  delivered: true
  deliveryStatus: delivered
  ```
- Pytest 104/104 green
- `openclaw/openclaw.json` parses under the new schema (confirmed
  via `node -e` against the live gateway container, which is the
  same validator the wizard will use on future re-runs)

### Lessons learned — agent-notification-after-merge gap

Dropped-ball analysis: the agent's final report documented the
breaking changes clearly in its structured summary, but my earlier
PR merge was triggered by "CI green" without reading the PR body or
waiting for the agent's completion notification to arrive in the
parent thread. The blocking issues were in the PR description and
the agent's final report, not in the CI check output. Adding to the
v0.6.0 workflow guardrails task (TBD): **don't admin-merge a PR
until the originating agent has returned its final completion
notification, OR the PR body has been explicitly human-read for
"KNOWN ISSUE" / "DO NOT MERGE" markers**.

## [0.5.0] — 2026-04-11

First MINOR bump since v0.4.0. Bundles five PRs and closes three
long-running threads: the drift-prone three-branch workflow is gone,
the pre-existing openclaw cron delivery channel bug is fixed, the
grype scanner grew delta-mode + pinned digests, four launchd jobs
migrated to openclaw cron per the new architectural rule, and the
v0.4.4 prompt-injection guard regressions are closed as a stopgap
before the v0.6.0 network-enforced proxy architecture lands.

### Changed — workflow (PR #24)

- **Dropped the `development` branch entirely.** The three-branch
  `feature → development → main` flow is now `feature → main`.
  Rationale: for a solo dev with occasional contributors, `development`
  added friction (the drift problem: `development` never got the
  version+changelog bump, so every release required manual
  `git checkout origin/main -- pyproject.toml CHANGELOG.md`
  reconciliation) without earning its keep (the staging value was
  zero because we've never actually used it to batch features). Four
  consecutive releases (v0.4.1, v0.4.2, v0.4.3, v0.4.4) hit the drift
  problem. That's a symptom, not noise.
- Feature PRs now target `main` directly. Each merge to `main`
  triggers `release.yml`; PRs that don't bump version must include
  `[skip-release]` on the PR title (first line of the squash commit
  message — the sigil is `startsWith()`-checked, not `contains()`).
- Branch protection on `main` gained `pytest` as a fourth required
  status check (was: `lint-and-secrets`, `shellcheck`, `python-syntax`).
- `CONTRIBUTING.md § Branch workflow`, `CLAUDE.md § Branch workflow`,
  and `~/.claude/.../memory/project_release_workflow.md` all
  rewritten to reflect the main-only flow. A "Why we dropped
  development" subsection in `CLAUDE.md` captures the reasoning so
  future contributors don't re-propose reintroducing it.

### Fixed — openclaw cron delivery channel (PR #25)

- **Every existing openclaw cron job has been silently failing
  delivery since the v0.4.0 migration.** Surfaced during v0.4.4
  verification: `Email prioritize`, `News digest`, `Daily news
  roundup` all showed status `error` on their last run with
  `"Telegram recipient must be a numeric chat ID"` despite the `to`
  field being correctly set to `user:<numeric>`.
- **Root cause**: `scripts/wizard.py:_register_cron` passed
  `--to "user:${TELEGRAM_USER_ID}"` to `openclaw cron add`. Inside
  the gateway container, the telegram provider's `parseTelegramTarget`
  regex `/^(.+):(\d+)$/` split `user:8173035721` into
  `chatId="user"` + `threadId="8173035721"`. Delivery then called
  `normalizeTelegramChatId("user")`, which failed the numeric regex
  and threw the error.
- **Fix**: one-character change — `--to "${TELEGRAM_USER_ID}"`
  (bare numeric, no prefix). Also cleaned up 8 stale delivery-queue
  entries and patched the 6 existing cron jobs on the live stack
  via `cron edit`.
- **Regression test**: new `tests/verify-cron-execution.sh`
  (249 lines) — registers a canary cron entry, triggers it via
  `cron run`, polls `cron runs --id ...`, asserts `status=ok`
  and `deliveryStatus=delivered`, and cleans up via EXIT trap. This
  test would have caught the bug on day one; the previous
  `verify-schedule.sh` only covered cron *registration*, not
  *execution* or *delivery*, which is why the bug was silent for
  so long. The new test gates every cron-touching PR going forward.

### Added — grype scanner delta-mode + digest bumps (PR #26)

- **Delta-mode** in `scripts/scan-images.sh`: persists the previous
  scan's findings to `~/.opendeclawed/state/scan-images-baseline.json`
  and on subsequent runs only Telegram-alerts on NEW criticals (by
  deduped `(image, cve-id)` tuple). The v0.4.4 baseline of 46 raw
  critical matches collapsed to **16 unique (image, CVE) pairs**.
  Auto-resets the baseline when the pinned image set changes (so
  digest bumps don't trigger false "new criticals" alerts).
- New flags `--force-alert` (bypass delta, always send full summary)
  and `--reset-baseline` (delete the baseline file).
- **Image digest bumps** against the 14-day supply-chain age gate:
  - **`ghcr.io/openclaw/openclaw`**: old pin `d65cc3d5...` was
    actually **2 days old** and already violated the 14-day gate
    (just not enforced). Bumped to the newest gate-compliant release
    `2026.3.24` (17 days old). The next release `2026.3.28` was
    **13 days old** — failed the gate by one day. **Trade-off: +8
    upstream-base-image criticals** (36 → 44, all pre-existing
    glibc/openssl/libxml2 in the older base). Accepted to restore
    the supply-chain gate. Delta-mode silences the +8 going forward.
  - **`ghost:5-alpine`**: was a mutable tag, now pinned to the
    specific digest the mutable tag currently resolves to.
    Reproducibility win, crit count unchanged at 8.
- **13 new pytest cases** for the delta-computation pure functions
  in `scripts/scan_images_helpers.py`. Test count: 91 → 104.

### Added — launchd → openclaw cron migrations (PR #27)

Per the architectural rule documented in `CLAUDE.md § Scheduled work`
(PR #18, v0.4.4): anything that fetches external data, touches the
LLM, or produces operator-visible results runs via `openclaw cron`,
not launchd. Two jobs migrated, two audited-and-punted:

- **`com.opendeclawed.advisory-check`** → migrated. Was
  `scripts/check-advisories.sh` every 30 minutes on launchd, polling
  CISA/MS-ISAC/HIBP RSS feeds for new items and raw-Telegram-alerting
  via `notify-on-failure.sh`. Now an openclaw cron entry; the agent
  invokes the existing script via its `exec` tool and the cron's
  `delivery.channel = telegram` ships the summary.
- **`com.opendeclawed.scan-images`** → migrated. Was the grype
  scanner on launchd daily at 03:30. Now an openclaw cron entry
  invoking the existing script (which already had delta-mode from
  PR #26).
- **`com.opendeclawed.resend-inbound`** → **punted**, documented as
  a deliberate exception. The script writes `.eml` files into the
  agent's own inbox directory which is a subtle self-loop pattern
  that's worth a separate design pass. `CLAUDE.md § Scheduled work`
  has the rationale.
- **`com.opendeclawed.vdirsyncer-sync`** → **punted** for the same
  reason (external binary dependency, not worth the container-mount
  complexity for a simple cron). Documented in `CLAUDE.md`.

Both migrations verified end-to-end by running the new
`tests/verify-cron-execution.sh` against the live stack —
`status=ok` + `deliveryStatus=delivered` for both.

### Fixed — prompt-injection guard regressions (PR #28, STOPGAP)

- **`scripts/post-daily-blog.sh`** (new in v0.4.4): was passing RSS
  items + SearXNG enrichment straight to mlx-vlm with no screening.
  Now invokes `scripts/guard.py` on the combined payload before the
  LLM call. Matches the pattern in `rss-summarize.sh` / `news-digest.sh` /
  `email-prioritize.sh` / `check-advisories.sh`.
- **`scripts/wiki-compile.sh`**: same regression class since
  inception. Now screens the prompt content (which includes cached
  feed content) before calling mlx-vlm.
- **This is a stopgap.** The v0.6.0 `opendeclawed-prompt-proxy`
  architecture will enforce prompt-injection screening at the
  network layer — mlx-vlm will be unreachable except through the
  proxy, and the whole class of "did caller X remember to screen?"
  audit questions will disappear. See
  `docs/prompt-shield-architecture.md` (to be written for v0.6.0).

### Known issues carried forward to v0.6.0

- **Prompt-injection screening is still opt-in at the script layer**
  rather than enforced at the network layer. The v0.5.0 stopgap
  closes the current regressions but not the architectural gap.
  Fix: v0.6.0 ships a hardened `opendeclawed-prompt-proxy`
  container that is the only thing with access to mlx-vlm, with
  prompt-armor as the engine, priority-queue routing, 429/503
  backoff, streaming response forwarding, and content-hash LRU
  cache. Delete `scripts/guard.py` and the 6 caller invocations
  when that ships.
- **`resend-inbound` and `vdirsyncer-sync`** remain on launchd
  pending a separate design pass.
- **Full dress rehearsal intentionally deferred to v0.6.0.** v0.5.0
  is shipped without a full fresh-install rebuild test because the
  v0.6.0 release will change the mlx-vlm endpoint architecture
  significantly (UDS or native-host proxy, new docker network,
  updated egress-firewall rules, per-caller rate limiting,
  streaming forwarding). Running two dress rehearsals two days
  apart would catch the same 80% of issues twice; the interesting
  failure modes (latency tax, UDS bridging, cache behaviour, queue
  contention) are all new in v0.6.0. One big rehearsal after v0.6.0
  catches everything.

### Verified (spot-check)

- Pytest **104/104** green
- `verify-cron-execution.sh` PASS against live stack for the
  canary + manual trigger of migrated Email prioritize + News digest
  jobs
- `cron list` shows all jobs at `status=ok` or `idle` (no more
  `error` — the pre-PR-#25 state)

## [0.4.4] — 2026-04-11

Blog features pack + the openclaw-cron architectural principle + the
first wave of Ghost content automation. Seven PRs since v0.4.3:
#16 (grype container scanner), #17 (powered-by footer), #18 (scheduler
architecture docs), #19 (daily LLM blog post — original launchd
version), #20 (pinned Casper theme), #21 (daily-post scheduling
correction: launchd → openclaw cron), #22 (daily-post container-path
fixes).

### Added — Ghost content automation

- **Daily LLM-written news roundup blog post.** Fetches the last 24h
  from the project's curated security RSS feeds, enriches the top
  items via SearXNG (the project's private-search standing answer),
  hands the bundle to the local mlx-vlm server for an 800-1200 word
  witty/cynical voice post with inline source links, and publishes to
  Ghost with slug `daily-YYYY-MM-DD` and tags `bot-authored` + `daily`.
  Idempotent by slug — running twice in a day is a no-op. Scheduled
  via **openclaw cron** at `0 5 * * *` UTC (= 15:00 Australia/Sydney
  = 3pm local). Verified live at
  <https://blog.example.com/daily-2026-04-11/> with a
  5-paragraph, 5-inline-source-link post titled "Acorn in the
  Machine: The Fragility of Everything". The agent invokes
  `scripts/post-daily-blog.sh` via its `exec` tool; the host `scripts/`
  directory is bind-mounted read-only into the openclaw-gateway
  container at `/opt/opendeclawed-scripts` for this purpose. Source:
  `scripts/post-daily-blog.sh` +
  `scripts/post_daily_blog_helpers.py`, tests in
  `tests/test_post_daily_blog_helpers.py`.
- **"Powered by OpenDeclawed" footer on the blog.** Ghost's
  `codeinjection_foot` setting is populated via
  `scripts/ghost-setup.sh::apply_powered_by_footer()` on every
  install run. Session-cookie auth (integration keys can't PUT
  settings — the same constraint v0.4.3 hit with
  `apply_site_settings`). Operator overrides via
  `OPENDECLAWED_BLOG_FOOTER_HTML` (custom HTML) or
  `GHOST_SKIP_POWERED_BY=1` (disable entirely).
- **Pinned upstream Ghost theme — default Casper v5.10.1.** Downloaded
  from GitHub source archive, SHA256-verified against a hardcoded
  digest in the script (`dff66e7b0fbc203fecb7b553a3071ac7c1f0cdf5723baa162a9073f5e4a0d7c2`),
  repacked to strip the wrapper directory, uploaded via session-cookie
  multipart, activated. Idempotent — short-circuits if already active.
  Operator overrides: `OPENDECLAWED_BLOG_THEME` (different theme name),
  `GHOST_SKIP_THEME=1` (disable entirely). Source:
  `scripts/ghost-setup.sh::apply_blog_theme()` +
  `scripts/blog_theme_helpers.py`.

### Added — security + monitoring

- **Daily container vulnerability scanning via grype.** New
  `scripts/scan-images.sh` scans every pinned image in
  `docker-compose.yml` + `docker-compose.blog.yml`, aggregates findings
  by severity, and Telegrams the operator on critical findings.
  Log at `~/Library/Logs/opendeclawed/scan-images.log` with 5 MB
  rotation. Graceful degradation when grype is absent. Currently
  scheduled via launchd (`com.opendeclawed.scan-images`, daily 03:30)
  — **this will migrate to openclaw cron in v0.4.5** per the new
  architectural rule. Installed via Homebrew (source SHA256 pinned by
  the formula); the vuln DB is fetched from Anchore's official source.
  The scanner is read-only against pinned digests — it never
  auto-updates anything. Includes a pytest regression guard against
  `curl | sh` grype install patterns.

  **Baseline caveat.** The first scan against the current pinned
  digests surfaces 46 critical / 369 high / 512 medium / 110 low
  findings, concentrated in the openclaw (36 critical) and
  ghost:5-alpine (8 critical) base images. These are **pre-existing
  upstream base-image CVEs**, not introduced by this PR. v0.4.5 will
  add a delta-mode (only alert on NEW criticals since the last scan)
  and bump the openclaw + ghost pins to newer digests.

### Added — architecture

- **`CLAUDE.md § Scheduled work`** — a new section codifying the rule
  that anything fetching external data, touching the LLM, or
  producing operator-visible results runs via `openclaw cron` (not
  launchd). Full reasoning, an inventory table of every
  `com.opendeclawed.*` launchd job showing where it belongs and
  why, and a "What's still wrong" subsection flagging the four
  existing launchd jobs queued for migration: `advisory-check`,
  `scan-images`, `resend-inbound`, `vdirsyncer-sync`. The principle
  is "no magic outside the openclaw ecosystem".
- **`CONTRIBUTING.md § Out of scope`** gained a new bullet: "new
  launchd plists for work the agent could do itself" is now
  explicitly out of scope for contributions. Points to CLAUDE.md for
  the exempt list.
- **Auto-memory `project_scheduler_openclaw_cron.md`** captures the
  rule for future Claude Code sessions so it propagates automatically
  to every agent working in this repo.
- **New `GHOST_BLOG_MODE`** seed field (from v0.4.3 carried forward)
  is now actually useful: the `"auto"` mode triggers the wizard's
  existing LLM-generated title/tagline picker on non-interactive
  installs.

### Fixed — scheduling architecture

PR #19 originally shipped the daily blog post as a standalone launchd
plist (`com.opendeclawed.post-daily-blog`, 09:00 local) calling
mlx-vlm + Ghost directly from a host bash script. This was coherent
under the v0.4.0-era "LLM jobs → openclaw cron to avoid session
bloat" rule but conflicted with the v0.4.4-era broader rule
(documented in PR #18). **PR #21 corrected it:**

- Restored the `Daily news roundup` entry in
  `wizard.py::CRON_JOBS`, schedule `0 5 * * *` UTC = **3pm
  Australia/Sydney** (Dave's requested time — the original 09:00
  local on the launchd plist was also wrong).
- Removed `com.opendeclawed.post-daily-blog` section 9 from
  `scripts/install-launchd.sh`.
- Added a read-only bind mount
  `${OPENDECLAWED_DIR}/scripts:/opt/opendeclawed-scripts:ro` to the
  openclaw-gateway container in `docker-compose.yml` so the agent's
  `exec` tool can reach the canonical host script. Deliberate narrow
  exception to the "only ~/.opendeclawed is mounted" convention,
  documented inline.
- Rewrote `scripts/post-daily-blog.sh` secrets loading to match the
  `rss-summarize.sh` / `send-email.sh` soft-source-then-fail-loud
  pattern so it runs equally well on the host (manual invocation)
  and inside the gateway container (via the agent's exec tool).
- Added `MLX_HOST` + `SEARXNG_URL` auto-detection so the script
  reaches the host via `host.docker.internal:11435` inside the
  container and `127.0.0.1:11435` on the host. SearXNG auto-detects
  between the `searxng:8080` service hostname (container) and
  `127.0.0.1:8888` (host).

**PR #22** added three more container-path fixes surfaced during
the first live manual-trigger test:

- **`RUNTIME_DIR` auto-detection** for the lock file — tries
  `${HOME}/.opendeclawed`, then `/home/node/.openclaw` (the bind
  mount), then `/tmp/opendeclawed-state` as a last resort. Required
  because the gateway container's rootfs is read-only except for
  the bind mount and a few tmpfs locations.
- **`LOG_DIR` auto-detection** — same candidate loop, same
  reasoning.
- **`stat` format detection** — the old
  `stat -f '%OLp' ... || stat -c '%a' ...` pattern was broken on
  Linux because GNU stat's `-f` flag means "filesystem stats" and
  floods stdout with a multi-line block report. The
  `2>/dev/null` only silenced stderr; the stdout flood then got
  concatenated into `$PERMS`, producing confusing
  `permissions   File: ... 600, expected 600` warnings in logs.
  Fixed with explicit `PERMS=""` fallback between the two formats.

### Verified

- `docker exec opendeclawed-openclaw-gateway-1 bash
  /opt/opendeclawed-scripts/post-daily-blog.sh` returned 0 on the
  first run and published the day's post.
- Second run immediately after returned 0 with "Daily post already
  exists — skipping" (slug-based idempotency works).
- Telegram delivery fired directly from the script's own curl path
  (see "Known issues" for the openclaw cron delivery channel bug).
- Pytest 91/91 (was 35 in v0.4.3, +56 net: 4 scanner, 26 daily-post
  helpers, 11 ghost-setup, 19 theme, -4 replaced).

### Known issues

- **URGENT: openclaw cron delivery channel is silently failing for
  every existing cron job.** Surfaced during the v0.4.4
  verification: `Email prioritize`, `News digest`, `Daily news
  roundup` all show status `error` on their last run with
  `"Telegram recipient must be a numeric chat ID"` despite the
  `to` field being correctly set to `user:<numeric>`. This is
  **pre-existing** — `tests/verify-schedule.sh` only tests
  registration, not execution, so the failure has been silent since
  the v0.4.0 openclaw cron migration. The daily-post script's
  *own* Telegram curl path works fine, which is why the
  post-publish alerts still reach the operator. Tracked as a v0.4.5
  priority. The fix will include a new
  `tests/verify-cron-execution.sh` that tests registration +
  execution + delivery end-to-end, and would have caught the bug
  at v0.4.0.
- The grype baseline (46 criticals in upstream base images) is
  surfaced but not acted on yet. v0.4.5 will add delta-mode +
  bump the openclaw / ghost pins.
- The `scan-images` + `advisory-check` + `resend-inbound` +
  `vdirsyncer-sync` launchd jobs are still on launchd.
  v0.4.5 will migrate them to openclaw cron per the new rule, once
  the delivery channel bug above is fixed.

## [0.4.3] — 2026-04-11

Dress-rehearsal release. Three full reset → rebuild → verify passes
shipped 4 fix-forward bugs and surfaced two architectural gaps that
this release closes.

### Fixed — surfaced by dress-rehearsal Pass 1

- **`scripts/rss-summarize.sh` only sourced `secrets.env`, not `.env`**.
  `DOMAIN` lives in `.env`, so when `rss-summarize.sh` shelled out to
  the workspace `send-email.sh`, the subshell had no `DOMAIN` and the
  fallback `${DOMAIN:-example.com}` fired, constructing
  `assistant@example.com` which Resend rejected with HTTP 403. The
  pre-launch scrub in v0.4.1 (`example.com` → `example.com`)
  exposed this pre-existing bug. Fixed: `rss-summarize.sh` now sources
  both files and dies if `DOMAIN` is missing.
- **`openclaw/skills/send-email/scripts/send-email.sh`** rewritten to
  source `.env` alongside `secrets.env` and refuse to send if `DOMAIN`
  is unset (`exit 4`). Fail loud, fail early — no more silent fallback
  to an unverified domain. The wrapper is now robust to incomplete
  caller environments.
- **`scripts/ghost-setup.sh::apply_site_settings` was using the wrong
  auth.** PR #6 (in v0.4.1) shipped a JWT-based version that returned
  HTTP 501 every time against a live Ghost v5 server. Root cause:
  Ghost v5's admin-api middleware
  (`core/server/web/api/endpoints/admin/middleware.js`) has an
  explicit allowlist of methods per resource for integration-token
  auth — `settings: ['GET']`. Custom integrations can only READ
  settings; PUT returns 501 unconditionally regardless of
  `Accept-Version`, trailing slash, or body shape. The only way to
  write settings is **session cookie auth** — the same login flow
  the admin UI uses. Rewritten to use the existing `ghost_exec_node`
  helper with a session login, then PUT `/ghost/api/admin/settings`
  (no trailing slash — Ghost's router is literal). Verified live on
  https://blog.example.com.

### Fixed — surfaced by dress-rehearsal Pass 3

- **`scripts/ghost-setup.sh::generate_welcome_post_body` curl probe
  timeout was 5s.** mlx-vlm's `/v1/models` endpoint serializes behind
  any in-flight chat-completion request, so a 5-second probe was
  racing back-to-back generation calls and falsely returning
  "mlx-vlm not reachable" when the server was just busy. Bumped to
  30 seconds. 100% reproducible before, 100% green after.

### Added — features

- **`scripts/ghost-setup.sh::replace_default_welcome_post`** —
  ghost-setup.sh now generates a fresh welcome post body via the
  local LLM and replaces Ghost's seed `coming-soon` / `welcome` /
  `start-here` post on every install. Idempotent — only matches
  Ghost's known seed slugs, leaves operator-authored posts alone.
  Skips gracefully if mlx-vlm is unreachable. Operators no longer
  have to delete the default post by hand and rewrite the welcome
  page in the admin UI.
- **New seed field `GHOST_BLOG_MODE`** controls the
  `step_blog_setup` 3-way picker in non-interactive mode:
  - `"auto"` — generate the title + tagline + welcome post body via
    the local LLM. Requires mlx-vlm running by step 20 (it always
    is on a fresh install — mlx-vlm starts in step 14).
  - `"manual"` — use the literal `GHOST_BLOG_TITLE` and
    `GHOST_BLOG_DESCRIPTION` supplied in the seed.
  - `"default"` — title is the agent name, tagline is empty.
  - `null` / unset — implicit `"manual"` if `GHOST_BLOG_TITLE` is
    set, otherwise `"default"`.

  Previously every seeded install picked option 3 silently —
  meaning the blog auto-gen path was invisible to non-interactive
  installers and to the dress-rehearsal flow itself. Now operators
  opt in via the seed without writing a wrapper script.
  Implementation: new `_seed_blog_mode_to_picker()` helper in
  `wizard.py`; `_ni_prime_answers()` points the
  `"Choose 1/2/3"` lookup at it. `SEED_FIELDS_EXTERNAL_OPTIONAL`
  gained the new field. `configs/seed.example.json` and
  `docs/seed-file.md` document the schema.

### Added — docs

- **`docs/MODELS.md`** — full model licensing transparency + swap
  guide. Covers the Gemma 4 26B-A4B default (with explicit links to
  the Google Gemma Terms of Use and Prohibited Use Policy), the
  OpenClaw upstream license, the "you are the licensee" framing,
  hardware requirements per model, Apache-2.0 alternatives
  (Qwen3-14B, Qwen3-30B-A3B-2507) with their tradeoffs, step-by-step
  swap instructions, and what you give up by swapping. New section
  in `THANKS.md` links to it. New section in `README.md` flags it
  prominently before the wizard runs. Satisfies the "acknowledge
  license terms to recipients" obligation in the Gemma Terms of
  Use without putting Google or OpenAI on a friendly thank-you page
  alongside the open-source maintainers we actually want to
  celebrate.
- **`docs/dress-rehearsal.md`** — new "What this rehearsal does NOT
  exercise" appendix. Categorises gaps as critical / high / medium /
  low and recommends a VM-based bootstrap rehearsal before any real
  fresh-Mac install. The rehearsal validates wizard logic; the
  bootstrap layer (`bootstrap.sh`, `install.sh` from MacBook,
  Homebrew install, Xcode CLI tools, FileVault preflight, Tailscale
  browser auth, macOS server defaults) is essentially untested
  end-to-end and is the most likely place to hit fix-forwards on a
  real install.
- **`CLAUDE.md` + `CONTRIBUTING.md`** — new explicit out-of-scope
  entry for **watchtower** and any auto-update-on-image-push tool.
  SHA256 image pinning is a security invariant. The supported
  update path is `scripts/update.sh`, already wired as the
  `com.opendeclawed.update` launchd job: it runs `git pull` to
  fetch reviewed pin updates, re-runs `install-launchd.sh` to
  re-pin, and does a rolling restart. A human (or at least a
  reviewed PR) sits between every upstream image push and the
  running stack — combined with the 14-day age gate on
  dependencies, this is the standing answer to "how do we stay
  current without auto-merging supply chain attacks."

### Changed — docs

- **`README.md`** — stripped the manually-maintained "Current
  released version" line. The auto-release workflow can't update
  README on the same commit that creates the tag, so the line was
  always going to be at least one release behind reality. Replaced
  with a link to the GitHub releases page (which is always
  authoritative and updated by the same workflow that creates the
  tag).
- **`configs/seed.example.json`** — finishes the personalisation
  scrub: `BACKUP_DEST` placeholder updated from `/Volumes/EXTNVMESSD1`
  to `/Volumes/YOUR_EXTERNAL_SSD` to match the rest of the
  pre-launch sweep from v0.4.1.

### Verified

Three full reset → rebuild → verify passes against the live stack.
Pass 1 surfaced 3 fix-forward bugs (PR #13). Pass 2 was clean. Pass 3
was clean modulo the curl-timeout edge case (PR #14, this release).
All scheduled skills, the cron canary, outbound email, the agent
turn, the blog title/tagline auto-gen, and the welcome-post
replacement were verified end-to-end. The dress rehearsal flow is
now confirmed repeatable and the fixes shipped here are the first
real product of the new feature → development → main release pipeline
working as intended.

## [0.4.2] — 2026-04-11

Hotfix release that unsticks the v0.4.1 auto-release path. v0.4.1
shipped successfully (manually created via `gh release create`) but
the `release.yml` workflow itself tripped on two self-inflicted bugs;
this release proves the fixed workflow by being the first auto-tagged
release through the pipeline. Also back-merges `main` → `development`
so dev no longer lags main by a version.

### Fixed — .github/workflows/release.yml

- **awk regex treated `[0.4.1]` as a character class** and failed to
  match its own `## [0.4.1]` changelog header. Switched from
  `$0 ~ "^"ver` (regex) to `index($0, prefix) == 1` (literal string
  prefix match) so `[` and `]` are no longer special. The original
  workflow ran against main, failed on 'No changelog section found
  for ## [0.4.1]', and exited non-zero — we had to `gh release create`
  v0.4.1 by hand.
- **Skip-release sigil was triggered by the workflow's own prose**
  mentioning the string. `contains()` over the full squash-merge
  commit body (which concatenates every squashed commit's message)
  false-positived on the phrase `Use the skip marker in the commit
  message for docs-only pushes`. Changed to `startsWith(github.event
  .head_commit.message, '[skip-release]')` — hyphenated sigil,
  first-line only. The hyphenated form is unambiguous in prose and
  `startsWith` + first-line semantics mean it can only be invoked
  deliberately.

### Operational note

v0.4.1's release happened manually. All v0.4.1 content (OSS launch
readiness, blog title/tagline, personalization scrub) is live on
`main`, tagged `v0.4.1`, and published as a GitHub Release — see
<https://github.com/gofastercloud/opendeclawed/releases/tag/v0.4.1>.

## [0.4.1] — 2026-04-11

> **Plumbing release.** Everything from v0.4.0 onwards that isn't the
> mlx-vlm cutover: OSS-launch readiness (three-branch workflow,
> protected branches, auto-release on merge, unit test suite,
> attribution, code of conduct, issue/PR templates, personalization
> scrub) + the blog title/tagline picker and admin-creds Telegram
> delivery. No breaking changes — same inference backend, same
> container stack, same wizard flow plus one new sub-step in
> `step_blog_setup`.

### Added — OSS launch readiness (2026-04-11)

- **Three-branch workflow with protected branches.** `development`
  is the new integration branch; all feature PRs target it.
  `main` is release-only, reachable only via a PR from `development`.
  Both branches are GitHub-protected: required status checks
  (`lint-and-secrets`, `shellcheck`, `python-syntax`), force-push and
  delete blocked. `main` additionally requires 1 review and linear
  history (admin bypass enabled for solo-maintainer self-merge).
  `development` requires 0 reviews — tests gate the merge.
- **`.github/workflows/release.yml`** — auto-tag + GitHub Release on
  every push to `main`. Reads `version` from `pyproject.toml`,
  extracts the matching `## [X.Y.Z]` section from `CHANGELOG.md`,
  creates an annotated tag `vX.Y.Z` and publishes a release with the
  changelog section as notes. Idempotent on re-runs. Fails loudly if
  the changelog section is missing — enforces the "every dev→main
  merge is a release" discipline. `[skip release]` in the commit
  message bypasses for docs-only pushes.
- **`.github/workflows/ci.yml`** extended to trigger on PRs to
  `development` (was `main`-only). New `pytest` job runs the unit
  test suite on every PR.
- **`tests/test_wizard.py` + `tests/conftest.py`** — first real unit
  test suite. 35 tests, runs in ~60 ms. Covers `slugify_email`,
  `_shell_escape` / `_unescape_single_quoted` round-trip (including
  a live `bash` parse-back check), `_read_secrets_file` /
  `_write_secrets_file` round-trip with hairy values (quotes,
  multiline, unicode, `$HOME`), `0600` mode enforcement, and
  `load_seed` / `validate_seed` happy + sad paths. CI-gated — every
  PR must keep this green.
- **`[tool.pytest.ini_options]` in `pyproject.toml`** — discovers
  `tests/` only, filters deprecation warnings.
- **`THANKS.md`** — upstream attribution for everything OpenDeclawed
  runs on: mlx-vlm, mlx-lm, Radicale, SearXNG, Blocky, Dozzle,
  Ghost, vdirsyncer, Tailscale, cloudflared, restic, OrbStack, Rich,
  HTTPX, Jinja2, uv, ripgrep, jq, yq, gh, fzf, pre-commit,
  TruffleHog, shellcheck, pytest. Includes a "License notes on
  copyleft services" section documenting why MIT-licensed
  OpenDeclawed can legally deploy AGPL/GPL-licensed upstream
  services (aggregation, not derivation — same model as Yunohost,
  Sandstorm, Start9).
- **`CODE_OF_CONDUCT.md`** — adopts Contributor Covenant 2.1.
  Link-out rather than embedded text; reporting channel is the
  existing private GitHub security advisory URL.
- **`.github/ISSUE_TEMPLATE/{bug_report,feature_request}.md`** and
  **`.github/PULL_REQUEST_TEMPLATE.md`** — structured templates
  matching the new workflow, with scope-check checkboxes that flag
  out-of-scope categories before review burns cycles.

### Changed — docs rewritten for OSS launch

- **`README.md`** rewrite: fun, engaging, slightly cynical tone.
  All technical content preserved (architecture diagrams, component
  table, quick-start, security headlines). New tagline ("Your AI
  agent. Off the grid. Under your roof."). References updated
  throughout from Ollama/Gemma-as-backend to mlx-vlm+Gemma.
  Specialist-nodes section clarifies that RPi satellites still use
  Ollama on different silicon. Adds a `Thanks` section linking to
  `THANKS.md` and a License section linking to the copyleft-service
  aggregation notes.
- **`CONTRIBUTING.md`** rewrite: documents the new three-branch
  workflow, release discipline (pyproject bump + changelog section),
  pre-commit hook setup, pytest gate, feed-list customisation via
  the new `configs/feeds.example.opml` template. Adds a scope
  checklist to the PR template.
- **`CLAUDE.md`** tightened. File-map table removed (duplicated
  README and goes stale fast). Roadmap section removed (lives in
  CHANGELOG + `docs/upstream-prs/` now). Focus is now load-bearing
  design decisions, security invariants, development conventions,
  and pointers to canonical sources. Corrects the stale "16 GB+"
  RAM floor to "24 GB+" to match the measured TurboQuant baseline.
- **`pyproject.toml`**: `ollama` keyword replaced with `mlx` in the
  keyword list. `[tool.pytest.ini_options]` section added.

### Fixed — pre-launch personalization scrub

- **`.env.example`** — `/Volumes/EXTNVMESSD1/...` (a real user-
  specific external SSD path) replaced with
  `/Volumes/YOUR_EXTERNAL_SSD/...`.
- **`docs/seed-file.md`** — all `example.com` references in
  the seed file example JSON and documentation table replaced with
  `example.com` / `you@example.com` placeholders.
- **`openclaw/skills/send-email/scripts/send-email.sh`** —
  `${DOMAIN:-example.com}` fallback replaced with
  `${DOMAIN:-example.com}`. This was a real-domain hardcode in a
  runtime fallback path that would have activated on any install
  where the wizard didn't set `DOMAIN` correctly.
- **`configs/feeds.opml`** — renamed to `configs/feeds.example.opml`
  (the tracked starter template); the live file is now gitignored
  so operators can curate their own feed list without leaking it
  into the public repo on every commit. The hardcoded feed lists
  in `scripts/news-digest.sh` / `scripts/check-advisories.sh` are
  all generic public security feeds (CISA, Schneier, Troy Hunt,
  etc.) and stay as shipped defaults.
- **`.gitignore`** — new section for `configs/feeds.opml` with an
  explicit `!configs/feeds.example.opml` exception.

### Security — pre-launch audit

- Forensic scrub across tracked files: no hardcoded `/Users/<name>/`
  paths, no leaked tokens (Cloudflare, Resend, Tailscale, Telegram,
  HuggingFace, GitHub, AWS, OpenAI, Slack, Stripe), no real Telegram
  user IDs in examples, no private keys. Pre-commit hooks and
  TruffleHog integration remain the primary gate; this pass was a
  one-time belt-and-braces check before the repo flips public.
- New GitHub branch protection is an auditable, config-as-code'd
  security control — before this change, `main` accepted direct
  pushes from anyone with write access. Now it's enforced at the
  GitHub API level with `enforce_admins: false` so the maintainer
  retains an escape hatch.

### Added — blog title/tagline + admin-creds delivery (2026-04-11)

- **Wizard `step_blog_setup` now collects a blog title and tagline** up
  front with a 3-way picker: (1) type them yourself, (2) auto-generate
  with the local Gemma 4 model, (3) use defaults. The values land in
  `~/.opendeclawed/secrets.env` as `GHOST_BLOG_TITLE` and
  `GHOST_BLOG_DESCRIPTION` before `ghost-setup.sh` runs. Seed files can
  pre-populate both keys via `external_optional` for non-interactive
  installs.
- **Auto-generate branch** posts a JSON-strict chat-completion request to
  `http://127.0.0.1:11435/v1/chat/completions` using whatever mlx-vlm
  model is already running. The picker shows the result with an
  accept / regenerate / edit-manually loop (5 regenerate rounds, 3
  bad-JSON failures → fallback to manual entry). New helpers:
  `_call_mlx_json()` and `generate_blog_title_tagline()` in
  `scripts/wizard.py`.
- **`scripts/ghost-setup.sh::apply_site_settings()`** — new shell helper
  that PUTs the `title` and `description` keys to
  `/ghost/api/admin/settings/` using a freshly-minted JWT from the Admin
  API key. Called in both the idempotent early-exit path and at the
  end of a full provisioning run, so editing
  `GHOST_BLOG_TITLE`/`GHOST_BLOG_DESCRIPTION` in `secrets.env` and
  re-running `ghost-setup.sh` is now the supported "update site
  settings" workflow. Refuses to clear an existing title if
  `GHOST_BLOG_TITLE` is empty (never blanks a live blog).
- **`scripts/blog-admin-show.sh`** — new standalone helper that reads
  the already-generated `GHOST_OWNER_PASSWORD` + `GHOST_URL` from
  `secrets.env` and Telegrams the login details to `TELEGRAM_USER_ID`.
  Supports `--stdout` (print only) and `--both` (print + Telegram)
  modes. Invoked once automatically at the end of a successful
  `step_blog_setup` so fresh installs see the creds arrive in their bot
  DM without manual intervention.
- **Non-interactive / seed support:** `SEED_FIELDS_EXTERNAL_OPTIONAL`
  gained `GHOST_BLOG_TITLE` and `GHOST_BLOG_DESCRIPTION`.
  `_ni_prime_answers()` gained matching lookups so seeded runs fall
  through to picker option 3 (defaults) unless the seed specifies
  explicit values.

### Security note

`blog-admin-show.sh` deliberately reuses the existing security model:
credentials live in `~/.opendeclawed/secrets.env` (mode 0600, FileVaulted
host), and delivery is over TLS to a Telegram bot allow-listed to a
single numeric user id. The script never logs the password and never
rotates it. A `--stdout` mode exists for operators who don't want the
credentials to touch Telegram at all.

## [0.4.0] — 2026-04-11

> **Note on 0.3.0:** v0.3.0 exists in this changelog but was never tagged or
> released publicly — it was the internal milestone where the Ollama retirement
> landed on disk. v0.4.0 is the first post-v0.2.0 tagged release and includes
> everything from the 0.3.0 changelog entry plus the mlx-vlm cutover, the
> forensic-audit cleanup arc, dress-rehearsal tooling, prompt-cache vendoring,
> and the skill-reliability round-2 fixes.

### Release highlights

- **Inference backend cutover: Ollama → `mlx_vlm.server` 0.4.4** serving
  Gemma 4 26B-A4B with TurboQuant 3-bit KV compression. ~1.5× faster decode
  and ~17× faster cold start vs the Ollama Metal baseline on M4 Pro 24 GB.
- **Prompt prefix caching** via vendored `Blaizzy/mlx-vlm#995` + local
  TurboQuant shape-fix: warm back-to-back agent turns see a **~24× end-to-end
  speedup** (144 708 ms → 5 949 ms on 25 906-token prompts).
- **Dress-rehearsal rebuild flow** validated twice end-to-end. 13 fix-forward
  bugs surfaced and fixed. `docs/dress-rehearsal.md` is now the canonical
  repeatable-rebuild runbook.
- **Session-history bloat root-caused and fixed** — the "read tool is broken"
  symptom was actually cumulative transcript growth pushing prefills past the
  Metal wired-memory ceiling. `agent-exec.sh` now defaults to a fresh session
  per call; `session.maintenance` tightened; native `openclaw cron` replaces
  launchd for 6 LLM-invoking jobs, each running with `--session isolated`.
- **Service-restored Telegram alert** on fail→pass transitions, no more
  every-5-min "all good" spam.
- **Egress firewall: port 80 allowed from gateway** so bundled OpenClaw
  skills (weather, etc.) that default to HTTP work without per-skill
  overrides. Threat-model rationale inline in `configs/egress-firewall.sh`.

Post-0.3.0 work dominated by the **mlx-vlm cutover** (Ollama retired as
the native inference backend, replaced by `mlx_vlm.server` 0.4.4 serving
Gemma 4 26B-A4B with TurboQuant 3-bit KV compression) and a large
**forensic-audit cleanup arc** that landed 18 post-audit fixes across 9
parallel Opus agent teams. See `tests/skill-bench/RECOMMENDATION-2026-04-10.md`
for the full migration story and `docs/performance.md` for the measured
baseline.

### Added — prompt prefix caching (2026-04-11)

- **Blaizzy/mlx-vlm#995 + TurboQuant shape-fix** vendored in
  `docs/upstream-prs/03-mlx-vlm-prompt-cache-turboquant/` and applied
  idempotently by `scripts/apply-mlx-patches.sh::patch_mlx_vlm_prompt_cache`.
  PR #995 (from `@eloe`, OPEN upstream) adds a module-level
  `_prompt_cache_states` dict, `get_prompt_cache_state()` helper, TTL
  eviction, and `prompt_cache_state=` wiring through `stream_generate`
  in all four generation paths. On top of that, our local TurboQuant
  shape-fix corrects the cache-validation guard at `generate.py:780`
  which used `c.keys.shape[2]` — for TurboQuant-quantized caches that
  reflects the group size (1024), not the token offset, so every
  cache-reuse attempt failed with `Cache shape mismatch: expected
  seq=N, got 1024`. Fix trusts `c.offset` first.
  Filed upstream feedback at
  [Blaizzy/mlx-vlm#995 (comment)](https://github.com/Blaizzy/mlx-vlm/pull/995#issuecomment-4228263066).

  **Measured impact on the live stack:** turn 1 (cold, 25 906 tok)
  144 708 ms → turn 2 (warm, cache hit) **5 949 ms** — **~24× end-to-end
  speedup** on back-to-back agent turns, or ~100× on raw prefill
  (prefill tok/s goes from ~500 to ~44 789 on warm calls).

- **`scripts/update.sh` upstream-PR drift check** (earlier, commit
  `53c78f8`) already polls ml-explore/mlx-lm#1142 and
  Blaizzy/mlx-vlm#974; now also watches Blaizzy/mlx-vlm#995 implicitly
  via the same drift-check mechanism so when any of the three merges
  we get a warning to retire the local patch. See
  `docs/upstream-prs/03-*/README.md` for the retirement criteria.

### Added — service-restored Telegram alert (2026-04-11)

- `scripts/health-check.sh` now persists last-known status in
  `~/.opendeclawed/state/health-last-status` (tab-separated:
  `<status>\t<failure-list>`) and emits alerts only on state
  **transitions**:
  - pass → fail: the existing failure alert (unchanged behaviour)
  - fail → pass: new **`✅ service restored`** alert with the list
    of previously-failing checks so the operator can correlate with
    any mitigation they ran
  - pass → pass / fail → fail: silent (no every-5-min `all good` spam)

### Fixed — skill reliability, round 2 (2026-04-11)

- **Session-history bloat was masquerading as a `read` tool bug.**
  Every scripted `agent-exec.sh` call inherited the default
  `agent:assistant:main` session, which accumulated turns across every
  failed test during the dress rehearsal and subsequent debugging
  session. Transcript grew to 148 JSONL entries / 71 KB, per-turn
  prompt grew from ~21 000 tokens (baseline, safe) to ~26 214 tokens
  (right at the 24 GB Metal wired-memory ceiling), cold prefills
  started OOMing intermittently with
  `[METAL] Command buffer execution failed: Insufficient Memory`
  around the 20k-token mark, mlx-vlm aborted mid-stream, the gateway
  surfaced a terminated LLM stream which the agent mistook for a
  tool failure, and the retry loop appended more history to the
  already-bloated session. Debug display was `⚠️ 📖 Read: from X
  failed` with no details — the `from X` prefix is OpenClaw's own
  `resolveReadDetail()` pretty-print, not a malformed model
  argument. Read itself was never broken.

- **`scripts/agent-exec.sh` now defaults to a fresh session per call.**
  Historically inherited `agent:assistant:main`; now passes a random
  `+1-555-019-NNNN` E.164 number via the documented `-t` flag which
  the `openclaw agent` CLI treats as "Start a new session" per its
  own `--help` example. `--reuse-session` flag added for the rare
  case where you want to continue the last conversation (interactive
  debugging). The cron jobs from H5 were already using
  `--session isolated` — this extends the same isolation to ad-hoc
  and scripted callers. Note: the CLI's own `--session-id <uuid>`
  flag is silently ignored on the embedded agent path in OpenClaw
  2026.4.9 — tracked as a deferred follow-up.

- **`openclaw/openclaw.json session.maintenance` tightened** from
  `maxEntries:200 / pruneAfter:14d / rotateBytes:5mb` to
  `maxEntries:30 / pruneAfter:48h / rotateBytes:1mb /
  maxDiskBytes:200mb`. Inline comment in the config walks through the
  TurboQuant memory math — at ~21k tokens the stack sits at ~18.7 GB
  peak wired (measured); at ~26k tokens the linear scaling pushes
  peak to ~23.2 GB, right at the ceiling, and random Metal allocator
  state tips it over. Pruning harder prevents the transcript ever
  reaching that prompt size in the first place. Mode stays `enforce`.

- **`configs/egress-firewall.sh`** now allows **port 80 outbound from
  the gateway** (in addition to port 443). The bundled OpenClaw weather
  skill at `/app/skills/weather/SKILL.md` uses `curl "wttr.in/..."`
  which defaults to HTTP — the firewall was blocking that, causing
  every weather call to time out. Initial fix was a workspace-level
  override at `openclaw/skills/weather/SKILL.md` forcing `https://`,
  but Dave correctly pushed back that this would require a per-skill
  override for every bundled OpenClaw skill that hits an HTTP-first
  service — an O(N) maintenance tax that re-inflicts itself on every
  container image upgrade. Reverted to the firewall-level fix, which
  is a single rule change that handles all current and future
  bundled skills at once.

  **Threat-model rationale** (inline in the config file too): the
  egress firewall is a deny-by-default allowlist, not a TLS
  enforcement policy. Port 443 is already open to any destination,
  so exfiltration capability is unchanged. Passive eavesdropping on
  plaintext HTTP is not in our threat model (user's home ISP /
  Tailscale exit path). Malicious-destination filtering still fires
  via blocky's DNS block lists and the chain's
  `block_doh_resolver_ips` / `block_direct_dns` rules. The searxng
  source has had port 80 open from day one for the same reasons;
  this change brings the gateway source into alignment with that
  posture.

### Verified (2026-04-11, live stack, post-fixes)

- **Read tool:** `read(path=USER.md)` returned `# USER.md - About Your
  Human` in 104 s cold / ~14 s warm (via `agent-exec.sh` with fresh
  session).
- **Weather skill (bundled, no override):** `agent-exec.sh
  "weather in Sydney"` via the unmodified OpenClaw bundled weather
  skill returned `22°C, Clear` in 95 s (cold prefill + tool
  dispatch) after the firewall allowed port 80 on the gateway
  source.
- **Prompt cache:** cold 25 906 tok → 144 708 ms; warm (same prefix)
  → 5 949 ms. ~24× speedup, ~100× on prefill rate.
- **Telegram DM allowlist:** earlier fix (`a9c4fcf`) baking
  `TELEGRAM_USER_ID` into `allowFrom[]` / `defaultTo` at wizard
  render time; verified live via sending a DM to the bot and
  getting the dispatch fire cleanly.
- **Service-restored alert:** state file at
  `~/.opendeclawed/state/health-last-status` transitions from
  `pass\t` to `fail\t<failures>` to `pass\t` correctly; Telegram
  alerts only fire on transitions.

### Added

- **`mlx_vlm.server` as the native inference backend** (commit `f6670b0`).
  Gemma 4 26B-A4B via `mlx-community/gemma-4-26b-a4b-it-4bit`, launched
  with `--kv-bits 3 --kv-quant-scheme turboquant`. Measured on M4 Pro
  24 GB: peak wired RAM ~18.7 GB at 21k-token prompts, prompt prefill
  ~220 tok/s, decode ~76 tok/s warm, cold load ~8 s. Compared to the
  pre-migration Ollama Metal baseline: ~1.5× faster decode, ~17× faster
  cold start. New env vars: `MLX_MODEL_ID`, `MLX_HOST`, `MLX_PORT`,
  `MLX_KV_BITS` (default 3), `MLX_KV_SCHEME` (default `turboquant`),
  `MLX_PREFILL_STEP_SIZE` (no default — mlx-vlm's own default, 512, is
  used when unset; an earlier experiment with 4096 was reverted after
  it was shown to OOM Metal on our 20k+ token prompts — see `Fixed`).
- **`scripts/apply-mlx-patches.sh`** — idempotent applier for two
  upstream bugs we patch locally in the uv-tool-installed mlx-lm /
  mlx-vlm package copies. Runs from `install.sh` after
  `uv tool install mlx-vlm`. PR-ready drafts in `docs/upstream-prs/`;
  both bugs are now tracked upstream (`ml-explore/mlx-lm#1142` opened
  by us, `Blaizzy/mlx-vlm#974` opened independently one day before our
  session — we left a supportive comment with our reproduction).
- **`scripts/skill-bench.sh`** — backend-agnostic benchmark harness
  (`6dce31d`). Snapshots `~/.opendeclawed/openclaw.json`, patches
  `agents.defaults.model` / num_ctx / max_kv_size, recreates the gateway,
  runs every task in `tests/skill-bench-tasks.json`, records pass/fail,
  latency, tokens, and replies. Four grade modes: `contains`, `regex`,
  `exit-code`, `side-effect`. Used for the three-way Gemma 4 vs
  Qwen3-14B vs Qwen3-30B-A3B-2507 selection bake-off.
- **`scripts/mlx-bench.sh`** — direct-to-mlx bench harness (`c1684cd`)
  bypassing the OpenClaw gateway, for pure model behaviour measurements.
- **`tests/skill-bench/RECOMMENDATION-2026-04-10.md`** — canonical write-up
  of the mlx-vlm migration: what was tested, what won, why, and the
  debugging that got us there. `tests/skill-bench/*.json` contains the
  raw bench results for Gemma 4, Qwen3-14B, and Qwen3-30B-A3B-2507
  (direct-to-mlx and gateway-routed).
- **`docs/performance.md`** — full rewrite (`7e2d426`) of the measured
  baseline: lede, comparison tables vs the Ollama baseline, TurboQuant
  sizing math for 8k/16k/32k/65k contexts, migration story, reproduction
  commands, future optimisation levers, historical note.
- **`docs/upstream-prs/`** — PR-ready artefacts for both mlx-lm +
  mlx-vlm bugs. ISSUE.md, PR.md, patch.diff per bug, plus a README
  status table with `gh`/`git` commands. Status now "tracked upstream"
  for both.
- **`docs/tests/e2e-test-plan.md`** (`d64aa40`) — 13-section runbook
  covering 30 tests across ~45-90 min: infrastructure smoke, gateway
  smoke, agent-invoked skills, email in/out, RSS advisory pipeline,
  news digest, blog posting, calendar, scheduled jobs, failure modes,
  teardown, and a plan for extending `scripts/test-skills.sh`.
- **`scripts/notify-on-failure.sh`** (`6ed4390` H3) — generic wrapper
  that sends a Telegram alert with the last 1500 bytes of output when
  a wrapped command exits non-zero. Used to wrap the `advisory-check`
  launchd plist. Safe no-op if `TELEGRAM_BOT_TOKEN` is missing.
- **`launchd/com.opendeclawed.iogpu-cap.plist.template`** (`6ed4390` M4)
  — opt-in system LaunchDaemon that runs `sysctl iogpu.wired_limit_mb=20480`
  at boot. Not installed automatically (root-level daemon, different
  install semantics). Plist includes plutil-clean header documenting
  manual `launchctl bootstrap system` install and `bootout` uninstall.
- **`com.opendeclawed.mlx-vlm` launchd agent** — supervised mlx-vlm.server
  (`7e2d426`). `RunAtLoad=true`, `KeepAlive={SuccessfulExit:false}`,
  `ProcessType=Interactive` (GPU scheduler bias), SoftResourceLimit
  `NOFILE=4096` (default 256 is not enough for mmap'd weight shards),
  `HF_HOME` pinned to `~/.cache/huggingface`. TurboQuant flags baked into
  `ProgramArguments` so they're load-bearing at service level, not just
  at the user launch line.
- **`com.opendeclawed.mlx-vlm-restart` launchd agent** — daily 04:00
  `launchctl kickstart -k` of the mlx-vlm service as insurance against
  cumulative memory drift. ~8s reload, no scheduled agents at that hour.
- **`session.maintenance` in `openclaw.json`** (`6ed4390` M5):
  `mode=enforce`, `pruneAfter=14d`, `maxEntries=200`, `rotateBytes=5mb`,
  `maxDiskBytes=500mb`, `resetArchiveRetention=7d`. Root fix for the
  565 KB / 1249-line JSONL session runaway from the dogfood install.
- **Native `openclaw cron` replaces launchd for 6 LLM-invoking jobs**
  (`6ed4390` H5). `scripts/wizard.py` gained `_register_cron()` +
  `step_register_cron_jobs()` (step 21). Registers news-digest (daily
  10:00), blog-post (daily 10:30), email-prioritize (every 15 min),
  rss-summarize (daily 07:45), calendar-summary (daily 07:55),
  wiki-compile (Sun 04:00) via `openclaw cron add --session isolated
  --light-context`. Each run gets a fresh transcript, preventing
  session-history accumulation. Removed ~236 lines from
  `scripts/install-launchd.sh`.

### Changed

- **Inference backend: Ollama → mlx-vlm** (`f6670b0`). `install.sh` now
  runs `uv tool install mlx-vlm` then `scripts/apply-mlx-patches.sh`.
  `Brewfile` drops `brew "ollama"`. `scripts/start.sh`, `stop.sh`, and
  `health-check.sh` rewritten to manage `mlx_vlm.server` on
  `127.0.0.1:11435` (probe `/v1/models`, not `/api/version`).
  `configs/egress-firewall.sh` gateway allow rule 11434 → 11435.
  `scripts/ollama-tune-brew.sh` deleted.
- **`openclaw.json` provider switch** (`f6670b0`):
  `models.providers.ollama` → `models.providers.mlx-lm`; `baseUrl` now
  `http://host.docker.internal:11435/v1`; model id `${OLLAMA_MODEL_TAG}`
  → `${MLX_MODEL_ID}`; `agents.defaults.model` prefix `ollama/` →
  `mlx-lm/`; `reasoning: false` → `true` (Gemma 4's thought channel is
  useful and mlx-vlm separates it from final content);
  `llm.idleTimeoutSeconds: 300 → 0` (idle was firing before mlx-vlm's
  30-50s prefill finished; total timeout still applies);
  `timeoutSeconds: 600 → 900`. New `agents.defaults.compaction`:
  `maxHistoryShare 0.3`, `keepRecentTokens 4000`, `reserveTokens 12000`,
  `reserveTokensFloor 0`, `notifyUser false`, `identifierPolicy strict`,
  `memoryFlush` enabled with `softThresholdTokens 4000`. Caps session
  history growth — root cause of the 55k-token prompts seen during
  gateway testing.
- **`openclaw.json` `tools.allow` restored** (`7e2d426`) after a
  prompt-size audit: `group:runtime`, `group:fs`, `web_search`,
  `web_fetch`. `group:sessions` dropped (single-agent solo deploy);
  `x_search` excluded (no Twitter API key, no skill uses it).
  The 55k-token prompt that originally panicked the cutover was not
  tool-def inlining — it was unbounded session history, now fixed by
  `compaction` + `session.maintenance`. ~65-line budget-math comment
  lives above `tools.allow` in the file.
- **`openclaw.json` bootstrap budget** (`93ca432`):
  `bootstrapMaxChars 4000 → 16384`, `bootstrapTotalMaxChars 12000 → 32768`.
  The prior caps were silently truncating `SOUL.md` (~13.5k chars) and
  `AGENTS.md` (~7.8k chars) to ~3.7k each — gutting prompt-injection
  defences and the agent-handover protocol. Verified via
  skill-bench long-context-recall.
- **`openclaw.json` `heartbeat`** (`6ed4390` M1): added
  `lightContext: true` + `isolatedSession: true`. Heartbeat prefill
  drops from ~20k tokens to ~1-2k tokens — the model no longer
  re-prefills the workspace bootstrap every 30 minutes.
- **`scripts/wizard.py` mlx model selection** (`f6670b0`):
  `step_ollama_model` → `step_mlx_model` presents a table of candidate
  HF repo ids (Gemma 4 default, Qwen3-14B and Qwen3-30B-A3B-2507 as
  alternatives). Writes
  `~/.opendeclawed/agents/assistant/agent/auth-profiles.json` with a
  dummy key for the `mlx-lm` provider (the gateway requires profile
  presence for any provider name except the hardcoded `ollama` bypass;
  mlx-vlm itself ignores the key).
- **`scripts/update.sh`** (`6ed4390` C1): replaced the Ollama-era
  `ollama pull` + `ollama create -f configs/Modelfile` block with
  `uv tool upgrade mlx-vlm && bash apply-mlx-patches.sh &&
  launchctl kickstart ...com.opendeclawed.mlx-vlm`.
- **`scripts/wiki-compile.sh`** (`6ed4390` C2) — all three Ollama
  `/api/generate` call sites ported to mlx-vlm's OpenAI-compat
  `/v1/chat/completions`. Response extraction via
  `jq -r '.choices[0].message.content'`. Now sources `MLX_*` vars from
  `secrets.env` to match the rest of the stack.
- **`scripts/start.sh` defers to launchd when available** (`7e2d426`):
  if `launchctl list` shows `com.opendeclawed.mlx-vlm`, start.sh just
  kickstarts the service. Falls back to nohup-launch only on first
  wizard run before launchd plists are installed.
- **Native SearXNG search provider replaces `mcp-searxng` bridge**
  (`6ed4390` H6). `docker-compose.yml` drops the `mcp-searxng` service.
  `openclaw.json` empties `mcp.servers`, adds
  `tools.web.search.provider: "searxng"` and the stock `searxng`
  plugin entry with the internal base URL. `research/SKILL.md` and
  `workspace/TOOLS.md` updated: `searxng__searxng_web_search` →
  `web_search`, `searxng__web_url_read` → `web_fetch` (7 replacements).
- **`clean-rebuild backports from post-dogfood audit` (`26ddbdb`):**
  `start.sh` now seeds `SOUL.md`/`HEARTBEAT.md`/`AGENTS.md`/`TOOLS.md`
  into the workspace on every start; re-renders skill `*.sh` files
  with `envsubst` so `${OWNER_EMAIL}` and friends are baked in
  (`send-email` `ALLOWED_RECIPIENT` now `${OWNER_EMAIL}`, still pinned
  at install time); `start.sh` + `stop.sh` conditionally include
  `docker-compose.blog.yml` when `GHOST_URL` is set;
  `openclaw.json controlUi.allowedOrigins` uses `${TAILSCALE_FQDN}`
  instead of hardcoding a specific user's tailnet FQDN; `docker-compose.yml`
  radicale image SHA256-pinned; `wizard.py step_configs` persists
  `OPENDECLAWED_CONFIG_DIR`, `OWNER_EMAIL`, `ASSISTANT_EMAIL`, `DOMAIN`,
  `AGENT_NAME`, `TAILSCALE_FQDN` to `~/.opendeclawed/.env`.
- **Concurrency locks on scheduled scripts** (`6ed4390` H2):
  `email-prioritize.sh`, `rss-summarize.sh`, `news-digest.sh` all
  gained the mkdir-based lock pattern from `resend-inbound-poll.sh`,
  with `kill -0`-based stale detection and EXIT/INT/TERM traps.
- **`rss-summarize.sh` calls the rendered workspace copy of
  `send-email.sh`** (`6ed4390` H4), not the unrendered repo template
  that still contained literal `${OWNER_EMAIL}`.
- **`.pre-commit-config.yaml` secret scanner hardened** (`6ed4390` C4):
  removed `docs/` from `ignore_paths`, anchored the regex to `^(...)$`,
  null-delimited the staged-files loop, added 8 missing token patterns
  (GitHub PATs incl. fine-grained, OpenAI `sk-proj-`/`sk-svcacct-`/
  `sk-ant-`, Slack `xox[baprs]-` and webhook URLs, Stripe live keys).

### Removed

- **Ollama** as the Mac Mini inference backend (`f6670b0`). Brewfile
  entry, `ollama-tune-brew.sh`, `OLLAMA_*` env vars, the start.sh
  Ollama section, and all references across wizard.py, start.sh,
  stop.sh, health-check.sh, update.sh, and wiki-compile.sh.
  (The specialist-nodes path still uses Ollama on separate RPi/Mac
  hardware — intentionally out of scope.)
- **`configs/Modelfile`** (`26ddbdb`) — custom Ollama Modelfile
  template. v0.3.0 already stopped using it; the file is now gone.
  `wizard.py` step 3's Modelfile-rsync-and-create block and step 10's
  Modelfile-patching block are both removed.
- **`scripts/trigger-task.sh`** (`26ddbdb`) — POSTs to `/api/sessions`
  which OpenClaw 2026.4 removed. `scripts/agent-exec.sh` is the
  canonical dispatcher; the blog-post launchd plist migrated over.
- **`launchd/*.plist.template`** (10 files, `26ddbdb`) — dead code.
  `scripts/install-launchd.sh` writes all plists inline via its
  `write_plist` helper. The templates had been drifting out of sync.
- **`mcp-searxng` service** (`6ed4390` H6) — replaced by the native
  SearXNG provider in `openclaw.json`.
- **6 LLM-invoking launchd plists** (`6ed4390` H5) — replaced by
  `openclaw cron` entries (see Added). ~236 lines from
  `install-launchd.sh`.

### Fixed

- **`install.sh` supply-chain: `curl | sh` → `brew install uv`**
  (`00a38b9`). The bootstrap was running
  `curl -LsSf https://astral.sh/uv/install.sh | sh` with no checksum /
  signature verification — compromised astral.sh or MITM would get RCE
  on the install host. Switched to `brew install uv` (Homebrew formula
  pins the source SHA256). Brewfile declaration stays.
- **`wizard.py remote_run` shell-injection hardening** (`f1783df`).
  Four call sites fixed: `tmux_run_job()` now `shlex.quote`s `window` /
  `log_file` / `exit_file`; `step_calendars` MKCALENDAR path-validates
  `radicale_user` and calendar `name` against `[A-Za-z0-9_-]+` before
  URL construction; `step_blog` hostname-validates `blog_domain` and
  runs it through `shlex.quote` for the sed expression and echo;
  `step_harden_ssh` AllowUsers refuses `current_user` values outside
  `[A-Za-z0-9._-]+` rather than blindly trusting `id -un`. None were
  exploitable today but all were fragile.
- **`update.sh` / `update-specialist.sh` T2 source-config regression**
  (`6ed4390` C1). Replaced the
  `[[ -f $CONFIG_FILE ]] && source $CONFIG_FILE` pattern (which would
  execute any shell code in `~/.opendeclawed/config` via the
  bind-mount) with the grep-based `config_get` helper.
- **`health-check.sh` alert path dies on unset `SLACK_WEBHOOK`**
  (`6ed4390` C3). Under `set -euo pipefail` the alert block crashed
  with `SLACK_WEBHOOK: unbound variable` BEFORE the Telegram fallback
  could run. Defaulted `SLACK_WEBHOOK`, `TELEGRAM_BOT_TOKEN`,
  `TELEGRAM_CHAT_ID`, and `RESTIC_PASSWORD` to empty inside the alert
  block while keeping fail-fast for the main checks.
- **`wizard.py` auth-profile path shlex-quoted `~`** (`6ed4390` H1).
  Single-quoted `~` suppresses tilde expansion; added `_remote_home()`
  (resolves remote `$HOME` once per session) and
  `_resolve_remote_path()`. `remote_write_file` now resolves before
  quoting. All 4 `remote_write_file` sites audited; only the vdirsyncer
  config write had a `~`-prefix path.
- **`wizard.py` `append_env` writes `$HOME` literally** (`6ed4390` M6).
  Now `os.path.expanduser(os.path.expandvars(str(value)))` before
  writing; values with whitespace / `#` / quote chars get properly
  quoted for `.env` parsers.
- **`compaction.reserveTokens` silently floored at 20000** (`6ed4390`
  C5). Set `reserveTokensFloor: 0` explicitly so our 12000 setting
  actually sticks. Verified `maxHistoryShare` and `tools.exec.security
  "full"` are real schema fields (the `sandbox explain` output doesn't
  show them because sandbox and `tools.exec` are independent subsystems
  — documented inline).
- **mlx-vlm fictional version string `0.9.0` → `0.4.4`** (`4bb7c0f`,
  partial `6ed4390`). Upstream Blaizzy/mlx-vlm has no 0.9.0 release;
  `uv` was silently resolving the fake pin to the real 0.4.4. `6ed4390`
  dropped the pin from `install.sh`; `4bb7c0f` swept every remaining
  reference across `CLAUDE.md`, `.env.example`, `Brewfile`, `start.sh`,
  `apply-mlx-patches.sh`, `wizard.py`, `docs/performance.md`,
  `docs/upstream-prs/`, and `tests/skill-bench/RECOMMENDATION-2026-04-10.md`.
  User-facing install messages drop the pin entirely; measured/tested
  artefacts pin to concrete `0.4.4`.
- **`agents.list[0].model` cutover miss** (`7e2d426`) —
  `ollama/${OLLAMA_MODEL_TAG}` → `mlx-lm/${MLX_MODEL_ID}`.

### Security

- **Pre-commit secret scanner now covers `docs/`** (`6ed4390` C4) with
  anchored regex, null-delimited file loop, and 8 additional token
  patterns (see Changed).
- **`update.sh` / `update-specialist.sh` no longer source
  user-writable config files** (`6ed4390` C1) — threat model T2. Uses
  the grep-based `config_get` helper.
- **`health-check.sh` alert path hardened** against unset-variable
  crashes (`6ed4390` C3) so genuine failures actually reach the
  operator via Telegram.
- **Shell-injection hardening across `wizard.py remote_run`**
  (`f1783df`) — see Fixed.
- **Supply-chain: `uv` installed via `brew`** (`00a38b9`) instead of
  unverified `curl | sh`.
- **Two upstream mlx bugs tracked publicly** (`8a9373f`):
  `ml-explore/mlx-lm#1142` (opened by us, fixes #1125) and
  `Blaizzy/mlx-vlm#974` (opened independently; our local patch #2 will
  retire when their stricter `_streamable_prefix` fix merges — it
  handles three chunk-boundary edge cases ours silently misses).

### Added — dress-rehearsal tooling (2026-04-11)

- **`scripts/wizard.py --seed FILE` non-interactive mode.** Parses a
  JSON seed file, validates required external credentials, generates
  fresh internal secrets for any field left `null`, writes
  `~/.opendeclawed/secrets.env` + `.env` + `config`, and runs every
  wizard step without prompting. Seed schema in `docs/seed-file.md`;
  example template at `configs/seed.example.json`. Used to simulate a
  fresh-install dress rehearsal on a running Mini without re-typing
  every credential. Companion flags: `--local` (bypasses SSH and runs
  `remote_*` helpers as local `bash -c` subprocesses, for
  single-machine installs and on-Mini rebuilds), `--dry-run`,
  `--force`, `--generate-missing` / `--no-generate-missing`.
- **`docs/seed-file.md`** — full schema documentation: mandatory vs
  optional fields, generation semantics, validation rules, worked
  example, rotation workflow, security notes.
- **`configs/seed.example.json`** — placeholder template (all values
  obvious dummies, safe to commit). `.gitignore` blocks real
  `seed.json` files.
- **`scripts/reset-local-state.sh`** — dress-rehearsal rebuild tool.
  Nukes every piece of local OpenDeclawed state (Docker stack, launchd
  agents, mlx-vlm uv-tool install, `~/.opendeclawed/`,
  `~/Library/Logs/opendeclawed/`) while preserving Tailscale auth,
  Homebrew, the HuggingFace gemma-4 model cache, and (via flag) the
  user's seed file. `--dry-run` default; `--execute` requires an
  explicit `--i-know-what-im-doing`. Investigates three previously
  unknown state directories (`qqbot/`, `workspace/.git`, `agent-tools`)
  and verified them empty before nuking.

### Fixed — dress-rehearsal hardening (2026-04-11)

The first full reset + rebuild via `reset-local-state.sh` → seed →
`install.sh` (equivalent) → `wizard.py --seed --force --local` →
`install-launchd.sh` → `start.sh` surfaced **11 bugs** that would have
broken a real fresh-install deployment. All fixed-forward in individual
commits:

- **`wizard.py::store_remote_secret` crashed with
  `errSecInteractionNotAllowed`** when writing to the Mac Keychain in
  any headless context (commit `dcfdfa0`). Per `CLAUDE.md` +
  `SECURITY.md`, Keychain was already rejected as a secret store;
  every caller already writes the same value to `secrets.env` via its
  paired `store_secret` / `append_env` call. Made the function a no-op
  with a deprecation comment — all call sites remain valid.
- **`wizard.py::step_cloudflare_dns` hard-exited after 3 failed token
  validation attempts** (`dcfdfa0`), correct for interactive typo
  correction but wrong for non-interactive where the seeded token may
  be stale. In `NON_INTERACTIVE` mode the step now verifies once and,
  on failure, warns + skips DNS record provisioning (trusts that a
  prior install has already created the records). Still marks the
  step complete.
- **`wizard.py::step_generate_configs` never wrote the radicale config
  or users file** (`dcfdfa0`). The container crash-looped with
  `Failed to load config file '/config/config'` on every fresh install
  because `configs/radicale-config` was never copied into
  `~/.opendeclawed/radicale/config/`. Step 10 now mkdirs the config +
  data directories, copies the template, and generates `config/users`
  via `/usr/sbin/htpasswd -bnBC 12` for the assistant account and a
  separate `health` account, consuming `RADICALE_PASSWORD` and
  `RADICALE_HEALTH_PASSWORD` from the seed generator.
- **`wizard.py::tmux_run_job` hardcoded `_ssh_base()` for log tail
  + exit poll** (`bd16bed` / `1a86ca5`). In `LOCAL_MODE` this tried
  to SSH to a non-existent `~/.ssh/opendeclawed` key on
  `localhost`. Added a `LOCAL_MODE` branch that spawns a local
  `bash -c` subprocess for both the tail and the poll.
- **`start.sh` missing `--remove-orphans`** on `docker compose up`
  (`e3397d1`) meant stale containers from a prior crashed run
  survived across restarts — `mcp-searxng-1` kept coming back as an
  orphan after the H6 cleanup removed its service definition.
- **`start.sh` had no pre-`down` sweep** (`e3397d1`). `--remove-orphans`
  only removes containers for services that no longer exist in the
  compose file; half-created "Created"-state containers from a
  crashed `up` attempt survived and caused `container name already in
  use` errors on the next run. Added `docker compose down
  --remove-orphans` before `up` — idempotent on a healthy stack,
  a no-op on a clean host.
- **`start.sh` had no concurrency lock** (`c6a3582`). Installing the
  launchd plists via `install-launchd.sh` fires `com.opendeclawed.start`
  immediately (`RunAtLoad=true`), racing the wizard's own
  `tmux_run_job`-spawned `start.sh`. Both then fought over
  `docker compose down/up`, producing the "name already in use"
  conflict again. Added the same mkdir-based lock used by
  `scripts/resend-inbound-poll.sh`, with a 5-minute wait loop
  (`start.sh` is expected to return only once the stack is up) and
  an early-exit-if-healthy optimisation for the second runner.
- **`docker-compose.yml` radicale healthcheck hardcoded
  `health:health`** (`c0ca211`) but the wizard generated a random
  `RADICALE_HEALTH_PASSWORD`. Result: healthcheck failed with HTTP
  401 on every install; gateway's `depends_on: radicale:
  service_healthy` blocked it from starting; wizard step 21 always
  skipped cron registration. Use
  `${RADICALE_HEALTH_PASSWORD:-health}` env substitution. `start.sh`
  sources `secrets.env` before running `docker compose` so the var
  is available at compose parse time.
- **`docker-compose.yml` gateway `env_file` only loaded `.env`**
  (`7361f52`), not `secrets.env`. `openclaw.json` uses
  `secret://OPENCLAW_GATEWAY_TOKEN` style references which resolve
  at runtime from the gateway process's env vars. Result:
  `docker exec gateway node dist/index.js cron add` failed with
  `GatewaySecretRefUnavailableError` for every one of the 6 native
  cron jobs. Added `secrets.env` as a second `env_file` entry.
- **`--prefill-step-size 4096` (`6ed4390` M3) OOMs Metal on our
  hardware** (`a810922`). Team G's claim was based on lmstudio-js
  #507 — different model, different silicon. On our M4 Pro 24 GB +
  Gemma 4 26B-A4B + TurboQuant KV + ~21k-token prompts it reliably
  crashes with `[METAL] Command buffer execution failed:
  Insufficient Memory` around the 12k-token mark. `mlx_vlm.server`
  then C++ aborts mid-stream, gateway reports the turn as
  `terminated`. Reverted to the mlx-vlm default (512); kept the
  `MLX_PREFILL_STEP_SIZE` env hook in `start.sh` for future
  experimentation but not as a default.
- **`start.sh` loaded secrets AFTER `envsubst`** (`0708794`). Skill
  scripts like `send-email.sh` have `${OWNER_EMAIL}` placeholders that
  must be baked in at install time (the security boundary against
  attacker-controlled recipients). The envsubst pass ran before the
  secrets-sourcing block, so every skill got rendered with empty
  values — `readonly ALLOWED_RECIPIENT=""` — silently disabling
  outbound mail on every install. Added an early-load block for
  `.env` + `secrets.env` right after the banner.
- **`tests/verify-schedule.sh` asserted CLI-flag substrings instead
  of structured JSON fields** (`28b9c62`). Team B flagged the risk in
  their report: "Dave will discover this on first run and can swap
  to a looser match if needed." The openclaw CLI stores cron jobs as
  structured JSON with concrete fields (`sessionTarget`,
  `payload.lightContext`, `delivery.channel`), NOT as command-line
  strings. Rewrote the assertion loop to pull each field via `jq`
  and check concrete values.

### Verified (first dress-rehearsal pass, 2026-04-11)

After all 11 fixes, a full wipe + rebuild via the dress-rehearsal flow
completed at **22/22 wizard steps**, with all 8 containers healthy
(blocky, cloudflared, dozzle, egress-firewall, ghost, openclaw-gateway,
radicale, searxng), all 6 native openclaw cron jobs registered
(`sessionTarget=isolated`, `payload.lightContext=true`,
`delivery.channel=telegram`), and the following runtime tests passing:

- **End-to-end agent turn** — `docker exec gateway node dist/index.js
  agent -m "Reply with STACK_OK"` returned `STACK_OK` verbatim in
  64.6 s (including ~21k-token cold prefill).
- **`tests/verify-schedule.sh`** — all 6 cron jobs pass the structured
  JSON assertions; Telegram canary delivered successfully.
- **Outbound email** — `send-email.sh` delivered a test message via
  Resend; API returned a message ID. Confirmed `ALLOWED_RECIPIENT` is
  correctly rendered from `OWNER_EMAIL`.
- **`scripts/email-prioritize.sh`** — triaged 2 unread maildir
  messages, sent a Telegram summary, moved both to `inbox/cur/`. 66.8 s.
- **`scripts/check-advisories.sh`** — fetched all 3 advisory feeds, 0
  new items, no errors. 1 s.
- **`scripts/rss-summarize.sh`** — summarised 10 items from 3 feeds,
  dispatched the narrative summary via `send-email`. 60.7 s.
- **`scripts/news-digest.sh`** — summarised 13 articles from 4 feeds
  via agent-exec, formatted as a digest, delivered via Telegram.
  92.1 s.

Telegram `--to user:${TELEGRAM_USER_ID}` format verified: the
`verify-schedule.sh` canary landed cleanly, resolving the "tentative —
verify on first fire" caveat in the H5 cron migration.

### Second dress-rehearsal pass (2026-04-11)

One new bug surfaced, fixed in commit `6a6b45b`:

- **`install-launchd.sh::write_plist()` printed `[OK] Loaded:` even
  when the load silently failed.** The plist comment I added in
  `a810922` (the `--prefill-step-size` revert) contained literal
  double-hyphen CLI flag names, which XML forbids inside comments
  per the spec. `plutil -lint` correctly rejected the file, but
  `launchctl load -w` was more lenient and just silently ignored the
  malformed plist — leaving the service unregistered while the helper
  function happily printed success. Fixed by:
    - Rewriting the plist comment to avoid all double-hyphen-prefixed
      CLI flags, plus an explicit in-file note warning future
      maintainers about the restriction.
    - Hardening `write_plist()` to plutil-lint before loading, use
      modern `bootout`/`bootstrap` with a legacy `load -w` fallback,
      verify via `launchctl list` that the service label is actually
      registered, retry once on failure, and `die` loudly on
      persistent failure instead of silently printing OK.

This also resolved the "launchd I/O error" listed as a known issue
carried from the first rehearsal — the root cause was the malformed
plist comment, not launchd reload-cycle state drift as I originally
suspected.

After this fix, the **second rehearsal completed cleanly with zero
further fix-forward work**:

- All 22 wizard steps green
- All 8 containers healthy
- mlx-vlm properly supervised under launchd (first rehearsal required
  a manual `nohup` start)
- Agent turn: `STACK_OK` in **54.8 s** (vs 64.6 s on R1)
- `verify-schedule.sh`: all 6 cron jobs + Telegram canary PASS
- Outbound email via `send-email.sh`: delivered, Resend id returned
- `email-prioritize.sh`: 2 messages triaged in 53.5 s
- `check-advisories.sh`: 0 new items, <1 s
- `rss-summarize.sh`: 10 items emailed in **58.0 s** (vs 60.7 s on R1)
- `news-digest.sh`: 13 articles digested + Telegram-delivered in
  **75.1 s** (vs 92.1 s on R1)

The rebuild path is **confirmed repeatable**. The dress-rehearsal flow
in `docs/dress-rehearsal.md` is now validated end-to-end.

### Known issues carried forward

- **`host.docker.internal` routing briefly breaks on a full docker
  compose recreate** — the gateway container couldn't reach
  `host.docker.internal:11435` on R1 until a subsequent
  `docker compose restart` refreshed OrbStack's bridge. R2 didn't
  reproduce it (R2 saw a graceful bridge refresh during the
  wizard-driven install). If this reappears, the workaround is the
  restart; the proper fix is probably a wait-for-host-gateway health
  check in `start.sh` before the first `docker exec` against the
  gateway.
- **`transformers` / `torch` not installed into the project venv** —
  `uv sync --extra guard` runs during wizard step 15 but scripts
  calling `uv run python3 -c "import transformers"` still hit
  `ModuleNotFoundError`. Prompt-injection screening degrades
  gracefully (fail-open with a warning), so scripts still run, but
  the guard layer isn't active. Investigate whether the `uv sync`
  runs in the right working directory.

### Known follow-ups (deferred)

- **Upstream PR retirement:** watch `ml-explore/mlx-lm#1142` and
  `Blaizzy/mlx-vlm#974`; drop the corresponding patches from
  `scripts/apply-mlx-patches.sh` once merged.
- **`specialist-firstrun.sh.template:26`** has the same T2
  source-config regression pattern as `update.sh` (C1). Flagged during
  the `6ed4390` audit but not touched — specialist-nodes still use
  Ollama, was out of scope for the Mini cleanup. Fix it when the
  specialist-nodes path comes back into scope.
- **Telegram cron `--to user:${TELEGRAM_USER_ID}` format** is
  tentative. Verify on first fire of a scheduled `openclaw cron` job
  and adjust if delivery 404s.
- **Revisit `Qwen3-30B-A3B-Instruct-2507`** once `mlx_lm.server` gets
  `--kv-bits` on its argparse (currently only `mlx_lm.generate` has
  it). The A3B MoE has ~4× better GQA ratio than Gemma 4 and would
  fit more comfortably if KV quant were available. Still ruled out
  today because its fp16 KV blew the wired-mem ceiling on this
  hardware.
- **`docs/prompt-cache/` eloe/mlx-vlm fork 14-day age gate revisit
  ~2026-04-24.** Team I identified `eloe/mlx-vlm
  feature/combined-bastion` as the only fork exposing
  `prompt_cache_key` on the HTTP server, but at 5 days old with 0
  external reviewers / 1 contributor it fails our supply-chain gate.
  Draft `switch-fork.sh` / `gateway-patch.sh` / `verify-prompt-cache.sh`
  are ready; re-evaluate trust once the repo crosses 14 days.
- **Hard rebuild (wizard Option B) pending.** The `6ed4390` cleanup
  arc was applied in-place; a clean wipe + re-wizard run on the real
  Mini is still outstanding.
- **`docs/tests/e2e-test-plan.md` has never been executed.** 30 tests,
  ~45-90 min. Run it end-to-end and file the gaps.
- **`docs/performance.md` + `docs/prompt-cache/` iogpu references**
  are still pre-`iogpu-cap.plist.template` in places; sweep for
  consistency next time those docs are touched.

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
