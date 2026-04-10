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
LAUNCHD_PATH="${BREW_PREFIX}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

printf "\n${BOLD}=== OpenDeclawed — launchd Agent Installer ===${RESET}\n\n"

mkdir -p "$LAUNCH_AGENTS_DIR"
mkdir -p "$LOG_DIR"

# ── Helper: write a plist from a heredoc ──────────────────────────────────────
write_plist() {
  local label="$1"
  local content="$2"
  local dest="${LAUNCH_AGENTS_DIR}/${label}.plist"

  printf "%s" "$content" > "$dest"
  info "Written: ${dest}"

  # Unload if already loaded (idempotent re-install)
  launchctl unload "$dest" 2>/dev/null || true
  launchctl load -w "$dest"
  ok "Loaded: ${label}"
}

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

    <!-- Homebrew PATH so ollama, docker, tailscale are found -->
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

# ── 8. com.opendeclawed.news-digest ──────────────────────────────────────────
# Fetches digest-tier feeds and posts synthesis task to OpenClaw at 10:00 daily.
write_plist "com.opendeclawed.news-digest" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.news-digest</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/news-digest.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>10</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/news-digest.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/news-digest.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>"

# ── 9. com.opendeclawed.blog-post ────────────────────────────────────────────
# Daily automated blog post at 10:30. Runs after news-digest has refreshed the
# feed cache (10:00), so the agent has fresh context to draw on.
# Only runs if GHOST_ADMIN_API_KEY is in Keychain (skips silently otherwise).
write_plist "com.opendeclawed.blog-post" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.blog-post</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/trigger-task.sh</string>
        <string>--wait</string>
        <string>Write and publish a blog post based on today's security news. Use the feed cache at ~/.opendeclawed/feed-cache/ for context and supplement with web research. Target: 800-1200 words, technical security audience. After writing, publish to the Ghost blog using scripts/post-to-blog.sh. Confirm via Telegram when published.</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>10</integer>
        <key>Minute</key>
        <integer>30</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/blog-post.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/blog-post.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>"

# ── 7. com.opendeclawed.calendar-summary ─────────────────────────────────────
# Posts calendar summary task at 07:55 local time daily.
# Uses agent-exec.sh (not trigger-task.sh) because OpenClaw 2026.4.x removed
# the /api/sessions HTTP endpoint trigger-task.sh targets. agent-exec.sh
# shells into the gateway container and runs `openclaw agent` directly.
write_plist "com.opendeclawed.calendar-summary" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.calendar-summary</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/agent-exec.sh</string>
        <string>--channel</string>
        <string>telegram</string>
        <string>--deliver</string>
        <string>Send me my calendar summary for today via Telegram. Include all events with time, location or join link if present, and any back-to-back conflicts. Flag anything starting within 2 hours. If the day is clear, say so briefly.</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>7</integer>
        <key>Minute</key>
        <integer>55</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/calendar-summary.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/calendar-summary.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>"

# ── 7b. com.opendeclawed.email-prioritize ────────────────────────────────────
# Triage any new messages that resend-inbound-poll dropped into the maildir.
# Runs every 15 minutes between 06:00 and 22:00 local time. Moves processed
# messages from inbox/new/ → inbox/cur/ with a Seen flag.
write_plist "com.opendeclawed.email-prioritize" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.email-prioritize</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/email-prioritize.sh</string>
    </array>
    <key>StartInterval</key>
    <integer>900</integer>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/email-prioritize.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/email-prioritize.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>"

# ── 7c. com.opendeclawed.rss-summarize ───────────────────────────────────────
# Daily 07:45 local time: LLM summary of the last 24h of advisory feeds,
# delivered via email (not Telegram — Telegram already gets per-item alerts).
write_plist "com.opendeclawed.rss-summarize" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.rss-summarize</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/rss-summarize.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>7</integer>
        <key>Minute</key>
        <integer>45</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/rss-summarize.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/rss-summarize.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>"

# ── 10. com.opendeclawed.wiki-compile ────────────────────────────────────────
# Weekly LLM knowledge base compilation. Calls Ollama directly (not via OpenClaw).
# Runs Sunday 04:00 — after update (03:00), before news digest (10:00).
# Lint pass runs automatically on the first Sunday of each month.
write_plist "com.opendeclawed.wiki-compile" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.opendeclawed.wiki-compile</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${OPENDECLAWED_DIR}/scripts/wiki-compile.sh</string>
        <string>compile</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>0</integer>
        <key>Hour</key>
        <integer>4</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/wiki-compile.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/wiki-compile.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
    <key>RunAtLoad</key>
    <false/>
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
printf "  com.opendeclawed.start            — runs start.sh at login\n"
printf "  com.opendeclawed.health           — health check every 5 minutes\n"
printf "  com.opendeclawed.backup           — restic backup every hour\n"
printf "  com.opendeclawed.tailscale        — tailscale up at login\n"
printf "  com.opendeclawed.resend-inbound   — Resend inbound poll every 60 seconds\n"
printf "  com.opendeclawed.update           — weekly update (Sun 03:00)\n"
printf "  com.opendeclawed.advisory-check   — advisory RSS poll every 30 min\n"
printf "  com.opendeclawed.calendar-summary — calendar digest at 07:55 daily\n"
printf "  com.opendeclawed.news-digest      — news digest at 10:00 daily\n"
printf "  com.opendeclawed.blog-post        — automated blog post at 10:30 daily\n"
printf "  com.opendeclawed.email-prioritize — LLM inbox triage every 15 min\n"
printf "  com.opendeclawed.rss-summarize    — advisory summary email 07:45 daily\n"
printf "  com.opendeclawed.wiki-compile     — LLM wiki compile Sun 04:00 (lint monthly)\n"
printf "  com.opendeclawed.vdirsyncer-sync  — vdirsyncer calendar sync every 15 min\n"
printf "\n${BOLD}Logs:${RESET} %s\n" "$LOG_DIR"
printf "\n${BOLD}To check status:${RESET}\n"
printf "  launchctl list | grep opendeclawed\n"
printf "\n${BOLD}To unload all agents:${RESET}\n"
printf "  for plist in %s/com.opendeclawed.*.plist; do launchctl unload \"\$plist\"; done\n" \
  "$LAUNCH_AGENTS_DIR"
printf "\n${GREEN}${BOLD}launchd agents installed and loaded.${RESET}\n\n"
