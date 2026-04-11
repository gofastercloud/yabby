#!/usr/bin/env bash
# scripts/install-launchd.sh — Generate and install launchd agents for OpenDeclawed.
#
# Generates personalised plist files from templates, using the actual paths of
# this installation. Installs them to ~/Library/LaunchAgents/ and loads them.
#
# Run this once after initial setup, and again after moving the project directory.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()   { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs/opendeclawed"

# Detect the shell PATH that includes Homebrew (needed for launchd which has minimal PATH)
BREW_PREFIX="$(brew --prefix 2>/dev/null || echo '/opt/homebrew')"
LAUNCHD_PATH="${HOME}/.local/bin:${BREW_PREFIX}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

printf "\n${BOLD}=== OpenDeclawed — launchd Agent Installer ===${RESET}\n\n"

mkdir -p "$LAUNCH_AGENTS_DIR"
mkdir -p "$LOG_DIR"

# ── Helper: write a plist from a heredoc ──────────────────────────────────────
# launchctl's load/unload API can return "Input/output error" (exit 5) after
# rapid reload cycles within a single session — the dress-rehearsal rebuild
# hit this reproducibly. We handle it with:
#   1. `launchctl bootout` first (modern API; ignore "no such process" errors).
#   2. Brief sleep so launchd's internal state settles.
#   3. `launchctl bootstrap` (modern API).
#   4. Fall back to legacy `launchctl load -w` if bootstrap fails.
#   5. Retry once with a longer sleep if the first attempt fails.
#   6. Verify the service is actually registered via `launchctl list` and
#      fail loudly if it's missing — no silent [OK] on failed loads.
write_plist() {
  local label="$1"
  local content="$2"
  local dest="${LAUNCH_AGENTS_DIR}/${label}.plist"
  local domain="gui/$(id -u)"

  printf "%s" "$content" > "$dest"
  info "Written: ${dest}"

  # plutil-lint in case the heredoc produced something malformed.
  if ! plutil -lint "$dest" >/dev/null 2>&1; then
    die "plist ${dest} is malformed — refusing to load"
  fi

  local attempt
  for attempt in 1 2; do
    # Tear down any prior load. Both commands tolerate "not loaded".
    launchctl bootout "${domain}/${label}" 2>/dev/null || true
    launchctl unload "$dest" 2>/dev/null || true
    sleep 0.5

    # Try modern bootstrap first; fall back to legacy load -w.
    if launchctl bootstrap "$domain" "$dest" 2>/dev/null \
       || launchctl load -w "$dest" 2>/dev/null; then
      # Verify the service is actually registered (accept whatever PID it has).
      if launchctl list 2>/dev/null | awk '{print $3}' | grep -qx "$label"; then
        ok "Loaded: ${label}"
        return 0
      fi
    fi

    if (( attempt < 2 )); then
      warn "load attempt ${attempt} for ${label} didn't stick — retrying in 2s"
      sleep 2
    fi
  done

  die "Failed to load ${label} after 2 attempts. Check 'launchctl print-disabled ${domain}' and 'launchctl error 5' for the underlying issue."
}

# ── 0. com.opendeclawed.mlx-vlm ──────────────────────────────────────────────
# Run mlx_vlm.server as a supervised launchd service. KeepAlive=true so crashes
# are restarted automatically. Started before everything else because start.sh
# now just checks that mlx-vlm is up (rather than launching it itself).
#
# Resource limits: mmap'd model weight shards can easily push past the default
# NOFILE=256 ulimit macOS gives to launchd jobs. Bump soft+hard to 4096.
#
# ProcessType=Interactive biases macOS's scheduler toward giving this process
# GPU time even when the system is under other load.
#
# HF_HOME is pinned explicitly so the model cache lives where the user expects
# it (and so the launchd PATH search doesn't end up using /var/root/.cache).
MLX_MODEL_ID_DEFAULT="${MLX_MODEL_ID:-mlx-community/gemma-4-26b-a4b-it-4bit}"
write_plist "com.opendeclawed.mlx-vlm" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.mlx-vlm</string>

    <key>ProgramArguments</key>
    <array>
        <string>${HOME}/.local/bin/mlx_vlm.server</string>
        <string>--model</string>
        <string>${MLX_MODEL_ID_DEFAULT}</string>
        <string>--host</string>
        <string>127.0.0.1</string>
        <string>--port</string>
        <string>11435</string>
        <string>--kv-bits</string>
        <string>3</string>
        <string>--kv-quant-scheme</string>
        <string>turboquant</string>
        <!-- Default prefill step size is used. An earlier experiment
             overrode it to 4096 (807ebf5 M3) but that reliably OOMed Metal
             on our M4 Pro 24 GB stack at ~20k token prompts; reverted in
             b06d9cd. See docs/performance.md for measured baselines.
             NOTE: double hyphens are forbidden inside XML comments per
             the spec, so CLI flag names with leading double hyphens must
             not appear in prose comments in this plist. -->
    </array>

    <!-- Start immediately when loaded -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Restart on crash, not on clean exit -->
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>

    <!-- Interactive bias for GPU scheduling priority -->
    <key>ProcessType</key>
    <string>Interactive</string>

    <!-- Bump NOFILE — mmap'd weight shards hit the default 256 ceiling -->
    <key>SoftResourceLimits</key>
    <dict>
        <key>NumberOfFiles</key>
        <integer>4096</integer>
    </dict>
    <key>HardResourceLimits</key>
    <dict>
        <key>NumberOfFiles</key>
        <integer>4096</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
        <key>HF_HOME</key>
        <string>${HOME}/.cache/huggingface</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${HOME}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/mlx-vlm.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/mlx-vlm.err.log</string>
</dict>
</plist>"

# ── 0b. com.opendeclawed.mlx-vlm-restart ─────────────────────────────────────
# Daily kickstart of the mlx-vlm service at 04:00 to mitigate any cumulative
# memory drift / Metal heap fragmentation. Cheap insurance — a full reload
# takes ~8 s and we have no active agents at 04:00 local. Points at the user
# domain via gui/\$UID/... — launchctl's manage-target syntax.
write_plist "com.opendeclawed.mlx-vlm-restart" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.mlx-vlm-restart</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>-c</string>
        <string>echo \"[mlx-vlm-restart] kickstarting at \$(date)\" &amp;&amp; /bin/launchctl kickstart -k \"gui/\$(id -u)/com.opendeclawed.mlx-vlm\"</string>
    </array>

    <key>RunAtLoad</key>
    <false/>

    <key>KeepAlive</key>
    <false/>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>4</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/mlx-vlm-restart.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/mlx-vlm-restart.log</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
</dict>
</plist>"

# ── 1. com.opendeclawed.start ─────────────────────────────────────────────────
# Runs start.sh at login. KeepAlive=false: start.sh exits after launching the
# Docker stack, so launchd should not restart it.
write_plist "com.opendeclawed.start" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.start</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/start.sh</string>
    </array>

    <!-- Run at login -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Do not restart after exit — start.sh is a one-shot launcher -->
    <key>KeepAlive</key>
    <false/>

    <!-- Homebrew + uv tool PATH so mlx_vlm.server, docker, tailscale are found -->
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/start.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/start.log</string>
</dict>
</plist>"

# ── 2. com.opendeclawed.health ────────────────────────────────────────────────
# 5-minute health monitoring. Sends Slack/Telegram alerts on failure.
write_plist "com.opendeclawed.health" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.health</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/health-check.sh</string>
    </array>

    <!-- Run every 5 minutes -->
    <key>StartInterval</key>
    <integer>300</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/health.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/health.log</string>
</dict>
</plist>"

# ── 3. com.opendeclawed.backup ────────────────────────────────────────────────
# Hourly restic backup at :00 of every hour.
write_plist "com.opendeclawed.backup" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.backup</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/backup.sh</string>
    </array>

    <!-- Every hour on the hour -->
    <key>StartCalendarInterval</key>
    <dict>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/backup.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/backup.log</string>
</dict>
</plist>"

# ── 4. com.opendeclawed.tailscale ─────────────────────────────────────────────
# Ensures Tailscale is up at login. --advertise-exit-node is conditional.
# Check config to decide whether to add the flag.
CONFIG_FILE="${HOME}/.opendeclawed/config"
TAILSCALE_EXIT_NODE="false"
if [[ -f "$CONFIG_FILE" ]]; then
  # Read TAILSCALE_EXIT_NODE explicitly — never source the config file
  # (threat model T2: config may contain attacker-controlled values).
  _ts_val="$(grep -m1 '^TAILSCALE_EXIT_NODE=' "$CONFIG_FILE" 2>/dev/null \
    | cut -d= -f2- | tr -d "\"'")"
  [[ "$_ts_val" == "true" ]] && TAILSCALE_EXIT_NODE="true"
fi

# `tailscale up` requires mentioning ALL non-default flags every time, which
# breaks on re-login when the admin console has set flags we don't know about.
# `tailscale set` only changes what you specify and is safe to re-run. The
# node is already authenticated at this point (initial wizard handled `up`),
# so we only need to reconcile our declared flags.
if [[ "${TAILSCALE_EXIT_NODE:-false}" == "true" ]]; then
  TS_ARGS="tailscale set --accept-routes --advertise-exit-node=true"
  info "Tailscale will advertise as exit node (TAILSCALE_EXIT_NODE=true)"
else
  TS_ARGS="tailscale set --accept-routes --advertise-exit-node=false"
  info "Tailscale will NOT advertise as exit node (set TAILSCALE_EXIT_NODE=true to change)"
fi

write_plist "com.opendeclawed.tailscale" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.tailscale</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>-c</string>
        <string>${TS_ARGS}</string>
    </array>

    <!-- Run at login -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Do not restart — tailscale up is a one-shot command -->
    <key>KeepAlive</key>
    <false/>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/tailscale.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/tailscale.log</string>
</dict>
</plist>"

# ── 5. com.opendeclawed.resend-inbound ────────────────────────────────────────
# Every 60 seconds: poll Resend for newly received emails and drop them into
# the maildir at ~/.opendeclawed/inbox/new. OpenClaw reads from there.
# Resend's rate limit is 5 req/sec/team — a single poll uses 1 list call + N
# retrievals, so 1/min sits well under that even with bursty inbound.
write_plist "com.opendeclawed.resend-inbound" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.resend-inbound</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/resend-inbound-poll.sh</string>
    </array>

    <key>StartInterval</key>
    <integer>60</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>
</dict>
</plist>"

# ── 5. com.opendeclawed.update ────────────────────────────────────────────────
# Weekly update: Sunday 03:00. Pulls latest git, re-pins images, rolling restart.
write_plist "com.opendeclawed.update" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.update</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/update.sh</string>
    </array>

    <!-- Weekly: Sunday at 03:00 -->
    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>0</integer>
        <key>Hour</key>
        <integer>3</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/update.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/update.log</string>
</dict>
</plist>"

# ── 6. com.opendeclawed.advisory-check ───────────────────────────────────────
# Advisory RSS poller: ACSC, CISA, MS-ISAC, HIBP. Immediate Telegram alert.
write_plist "com.opendeclawed.advisory-check" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.advisory-check</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/notify-on-failure.sh</string>
        <string>advisory-check</string>
        <string>--</string>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/check-advisories.sh</string>
    </array>
    <key>StartInterval</key>
    <integer>1800</integer>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/advisory-check.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/advisory-check.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>"

# ── 7. com.opendeclawed.scan-images ──────────────────────────────────────────
# Daily 03:30: grype vulnerability scan of the SHA256-pinned compose images.
# Wrapped in notify-on-failure.sh so a non-zero exit (either crit findings or
# a scanner error) also pings Telegram with the tail of stdout. Scheduled
# between the hourly backup at :00 and the mlx-vlm kickstart at 04:00.
write_plist "com.opendeclawed.scan-images" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.scan-images</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/notify-on-failure.sh</string>
        <string>scan-images</string>
        <string>--</string>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/scan-images.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>3</integer>
        <key>Minute</key>
        <integer>30</integer>
    </dict>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>${OPENDECLAWED_DIR}</string>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/scan-images.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/scan-images.log</string>
</dict>
</plist>"

# ── 8,10 removed ─────────────────────────────────────────────────────────────
# The news-digest, calendar-summary, email-prioritize, rss-summarize, and
# wiki-compile plists were deleted in the migration from launchd-driven
# scheduled LLM turns to native OpenClaw cron. The wizard's
# `step_register_cron_jobs` registers these as `openclaw cron add` entries
# with `--session isolated --light-context`, which prevents the scheduled
# turns from polluting the main agent session (the root cause of the 565 KB
# session JSONL runaway hit during the dogfood install). See
# `scripts/wizard.py::step_register_cron_jobs` and
# `tests/skill-bench/RECOMMENDATION-2026-04-10.md` for details.
#
# post-daily-blog (section 9 below) is the exception: it calls mlx-vlm
# DIRECTLY and the Ghost Admin API DIRECTLY, without ever touching the
# gateway container or an agent session. The reason the other LLM-
# invoking jobs moved to openclaw cron (session JSONL runaway) doesn't
# apply here, so a plain launchd plist is the right fit.

# ── 9. com.opendeclawed.post-daily-blog ──────────────────────────────────────
# Daily at 09:00 local time: fetch RSS + SearXNG, hand to mlx-vlm,
# publish to Ghost with slug=daily-YYYY-MM-DD and tag=bot-authored,
# send a Telegram link on success. Idempotent by slug — running twice in
# a day is a no-op. Wrapped in notify-on-failure.sh so a non-zero exit
# (mlx-vlm down, Ghost down, LLM garbage output, etc.) also alerts via
# Telegram. See scripts/post-daily-blog.sh for the pipeline details.
write_plist "com.opendeclawed.post-daily-blog" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.post-daily-blog</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/notify-on-failure.sh</string>
        <string>post-daily-blog</string>
        <string>--</string>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/post-daily-blog.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>9</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/post-daily-blog.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/post-daily-blog.log</string>
</dict>
</plist>"

# ── 11. com.opendeclawed.vdirsyncer-sync ─────────────────────────────────────
# Every 15 minutes: sync iCal feeds into Radicale via vdirsyncer.
# Config: ~/.config/vdirsyncer/config (materialised by wizard).
write_plist "com.opendeclawed.vdirsyncer-sync" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.vdirsyncer-sync</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>-c</string>
        <string>vdirsyncer sync 2>&amp;1</string>
    </array>

    <!-- Every 15 minutes -->
    <key>StartInterval</key>
    <integer>900</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/vdirsyncer-sync.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/vdirsyncer-sync.log</string>
</dict>
</plist>"

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Installed Agents ===${RESET}\n"
printf "  com.opendeclawed.mlx-vlm          — mlx_vlm.server supervised (KeepAlive, TurboQuant)\n"
printf "  com.opendeclawed.mlx-vlm-restart  — daily kickstart of mlx-vlm at 04:00\n"
printf "  com.opendeclawed.start            — runs start.sh at login\n"
printf "  com.opendeclawed.health           — health check every 5 minutes\n"
printf "  com.opendeclawed.backup           — restic backup every hour\n"
printf "  com.opendeclawed.tailscale        — tailscale up at login\n"
printf "  com.opendeclawed.resend-inbound   — Resend inbound poll every 60 seconds\n"
printf "  com.opendeclawed.update           — weekly update (Sun 03:00)\n"
printf "  com.opendeclawed.advisory-check   — advisory RSS poll every 30 min (wrapped in notify-on-failure)\n"
printf "  com.opendeclawed.scan-images      — daily container vuln scan at 03:30 (grype, notify-on-failure)\n"
printf "  com.opendeclawed.post-daily-blog  — daily LLM blog post at 09:00 (mlx-vlm + Ghost + Telegram)\n"
printf "  com.opendeclawed.vdirsyncer-sync  — vdirsyncer calendar sync every 15 min\n"
printf "\n"
printf "${BOLD}LLM-invoking scheduled jobs are now native OpenClaw cron:${RESET}\n"
printf "  news-digest, calendar-summary, email-prioritize,\n"
printf "  rss-summarize, wiki-compile — all registered via the wizard's\n"
printf "  step_register_cron_jobs step and visible via:\n"
printf "      docker exec opendeclawed-openclaw-gateway-1 node dist/index.js cron list\n"
printf "\n"
printf "${BOLD}Optional: system-level VRAM cap${RESET}\n"
printf "  launchd/com.opendeclawed.iogpu-cap.plist.template — raise\n"
printf "  iogpu.wired_limit_mb to 20 GB. NOT installed automatically\n"
printf "  (system-level, requires sudo). See plist header for install steps.\n"
printf "\n${BOLD}Logs:${RESET} %s\n" "$LOG_DIR"
printf "\n${BOLD}To check status:${RESET}\n"
printf "  launchctl list | grep opendeclawed\n"
printf "\n${BOLD}To unload all agents:${RESET}\n"
printf "  for plist in %s/com.opendeclawed.*.plist; do launchctl unload \"\$plist\"; done\n" \
  "$LAUNCH_AGENTS_DIR"
printf "\n${GREEN}${BOLD}launchd agents installed and loaded.${RESET}\n\n"
