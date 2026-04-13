#!/usr/bin/env bash
# scripts/install-launchd.sh — Generate and install launchd agents for yabby.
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
YABBY_DIR="$(dirname "$SCRIPT_DIR")"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs/yabby"

# Detect the shell PATH that includes Homebrew (needed for launchd which has minimal PATH)
BREW_PREFIX="$(brew --prefix 2>/dev/null || echo '/opt/homebrew')"
LAUNCHD_PATH="${HOME}/.local/bin:${BREW_PREFIX}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

printf "\n${BOLD}=== yabby — launchd Agent Installer ===${RESET}\n\n"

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

# ── 0. com.yabby.mlx-tool ─────────────────────────────────────────────
# Run mlx_lm.server as a supervised launchd service. KeepAlive=true so crashes
# are restarted automatically. Started before everything else because start.sh
# now just checks that mlx-lm is up (rather than launching it itself).
#
# Resource limits: mmap'd model weight shards can easily push past the default
# NOFILE=256 ulimit macOS gives to launchd jobs. Bump soft+hard to 4096.
#
# ProcessType=Interactive biases macOS's scheduler toward giving this process
# GPU time even when the system is under other load.
#
# HF_HOME is pinned explicitly so the model cache lives where the user expects
# it (and so the launchd PATH search doesn't end up using /var/root/.cache).
#
# GPU wired memory: bootstrap.sh sets iogpu.wired_limit_mb via sysctl
# (dynamically calculated as total_memory - YABBY_GPU_RESERVE_GB, default
# reserve 4 GB) and persists it in /etc/sysctl.conf. The value is applied
# system-wide before this plist is ever loaded. If you need to override it
# post-install:
#   sudo sysctl iogpu.wired_limit_mb=VALUE
#   sudo sed -i '' 's/^iogpu.wired_limit_mb=.*/iogpu.wired_limit_mb=VALUE/' /etc/sysctl.conf
# Dual-model architecture (v0.8.0): two mlx_lm.server instances.
#   Port 11435: tool model (Qwen3-8B, 4.3 GB) — agent cron, tool calling
#   Port 11436: reasoning model (Qwen3.5-9B, 5.6 GB) — blog, digest, wiki
# Both loaded simultaneously (~10 GB total), leaving ~10 GB for KV caches.
MLX_TOOL_MODEL="${MLX_TOOL_MODEL:-mlx-community/Qwen3-8B-4bit}"
MLX_REASON_MODEL="${MLX_REASON_MODEL:-mlx-community/Qwen3.5-9B-4bit}"

# Common server flags for both instances
MLX_LM_COMMON_ARGS="--kv-bits 3 --kv-group-size 64 --prefill-step-size 2048 --prompt-cache-size 2"

write_plist "com.yabby.mlx-tool" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.mlx-tool</string>

    <key>ProgramArguments</key>
    <array>
        <string>${HOME}/.local/bin/mlx_lm.server</string>
        <string>--model</string>
        <string>${MLX_TOOL_MODEL}</string>
        <string>--host</string>
        <string>127.0.0.1</string>
        <string>--port</string>
        <string>11435</string>
        <string>--kv-bits</string>
        <string>3</string>
        <string>--kv-group-size</string>
        <string>64</string>
        <string>--prefill-step-size</string>
        <string>2048</string>
        <string>--prompt-cache-size</string>
        <string>2</string>
        <string>--chat-template-args</string>
        <string>{\"enable_thinking\": false}</string>
        <string>--temp</string>
        <string>0.1</string>
        <string>--max-tokens</string>
        <string>512</string>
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
    <string>${LOG_DIR}/mlx-lm-tool.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/mlx-lm-tool.err.log</string>
</dict>
</plist>"

# ── 0b. com.yabby.mlx-reason (reasoning model, port 11436) ───────────
write_plist "com.yabby.mlx-reason" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.mlx-reason</string>

    <key>ProgramArguments</key>
    <array>
        <string>${HOME}/.local/bin/mlx_lm.server</string>
        <string>--model</string>
        <string>${MLX_REASON_MODEL}</string>
        <string>--host</string>
        <string>127.0.0.1</string>
        <string>--port</string>
        <string>11436</string>
        <string>--kv-bits</string>
        <string>3</string>
        <string>--kv-group-size</string>
        <string>64</string>
        <string>--prefill-step-size</string>
        <string>2048</string>
        <string>--prompt-cache-size</string>
        <string>1</string>
        <string>--chat-template-args</string>
        <string>{\"enable_thinking\": false}</string>
    </array>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>

    <key>ProcessType</key>
    <string>Interactive</string>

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
    <string>${LOG_DIR}/mlx-reason.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/mlx-reason.err.log</string>
</dict>
</plist>"

# ── 0c. com.yabby.mlx-restart ────────────────────────────────────────
# Daily kickstart of both mlx services at 03:00 to mitigate cumulative
# memory drift / Metal heap fragmentation.
write_plist "com.yabby.mlx-restart" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.mlx-restart</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>-c</string>
        <string>echo \"[mlx-restart] kickstarting at \$(date)\" &amp;&amp; /bin/launchctl kickstart -k \"gui/\$(id -u)/com.yabby.mlx-tool\" &amp;&amp; sleep 5 &amp;&amp; /bin/launchctl kickstart -k \"gui/\$(id -u)/com.yabby.mlx-reason\"</string>
    </array>

    <key>RunAtLoad</key>
    <false/>

    <key>KeepAlive</key>
    <false/>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>3</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/mlx-restart.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/mlx-restart.log</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${LAUNCHD_PATH}</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>
</dict>
</plist>"

# ── 1. com.yabby.start ─────────────────────────────────────────────────
# Runs start.sh at login. KeepAlive=false: start.sh exits after launching the
# Docker stack, so launchd should not restart it.
write_plist "com.yabby.start" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.start</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${YABBY_DIR}/scripts/start.sh</string>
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
    <string>${YABBY_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/start.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/start.log</string>
</dict>
</plist>"

# ── 2. com.yabby.health ────────────────────────────────────────────────
# 5-minute health monitoring. Sends Slack/Telegram alerts on failure.
write_plist "com.yabby.health" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.health</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${YABBY_DIR}/scripts/health-check.sh</string>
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
    <string>${YABBY_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/health.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/health.log</string>
</dict>
</plist>"

# ── 3. com.yabby.backup ────────────────────────────────────────────────
# Hourly restic backup at :00 of every hour.
write_plist "com.yabby.backup" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.backup</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${YABBY_DIR}/scripts/backup.sh</string>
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
    <string>${YABBY_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/backup.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/backup.log</string>
</dict>
</plist>"

# ── 4. com.yabby.tailscale ─────────────────────────────────────────────
# Ensures Tailscale is up at login. --advertise-exit-node is conditional.
# Check config to decide whether to add the flag.
CONFIG_FILE="${HOME}/.yabby/config"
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

write_plist "com.yabby.tailscale" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.tailscale</string>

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

# ── 5. com.yabby.resend-inbound ────────────────────────────────────────
# Every 60 seconds: poll Resend for newly received emails and drop them into
# the maildir at ~/.yabby/inbox/new. OpenClaw reads from there.
# Resend's rate limit is 5 req/sec/team — a single poll uses 1 list call + N
# retrievals, so 1/min sits well under that even with bursty inbound.
write_plist "com.yabby.resend-inbound" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.resend-inbound</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${YABBY_DIR}/scripts/resend-inbound-poll.sh</string>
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
    <string>${YABBY_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/resend-inbound-poll.log</string>
</dict>
</plist>"

# ── 5. com.yabby.update ────────────────────────────────────────────────
# Weekly update: Sunday 03:00. Pulls latest git, re-pins images, rolling restart.
write_plist "com.yabby.update" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.update</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BREW_PREFIX}/bin/bash</string>
        <string>${YABBY_DIR}/scripts/update.sh</string>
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
    <string>${YABBY_DIR}</string>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/update.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/update.log</string>
</dict>
</plist>"

# ── 6. com.yabby.scan-images ──────────────────────────────────────────────
# Daily grype scan. Moved back from openclaw cron (v0.5.0) to launchd in
# v0.7.6: the slim gateway container doesn't have grype/yq/jq/docker.
# The script writes structured results to ~/.yabby/tool-results/grype/
# which is mounted read-only into the gateway container for agent alerting.
# The script also Telegrams directly on NEW/RESOLVED criticals (delta mode).
write_plist "com.yabby.scan-images" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.scan-images</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/scan-images.sh</string>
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
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/scan-images-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/scan-images-launchd.log</string>
</dict>
</plist>"

# ── 7. com.yabby.check-advisories ────────────────────────────────────────
# Advisory RSS poller. Moved back from openclaw cron for same reason as
# scan-images: needs python3 which the slim gateway container lacks.
# Writes results to ~/.yabby/tool-results/advisories/ for agent consumption.
write_plist "com.yabby.check-advisories" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.check-advisories</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/check-advisories.sh</string>
    </array>

    <key>StartInterval</key>
    <integer>1800</integer>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/advisory-check-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/advisory-check-launchd.log</string>
</dict>
</plist>"

# ── 8. com.yabby.daily-blog ──────────────────────────────────────────────
# Daily blog post generation. Needs python3 + mlx-vlm (both on host).
# Writes/publishes directly to Ghost, notifies via Telegram.
write_plist "com.yabby.daily-blog" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.daily-blog</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/post-daily-blog.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>5</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/daily-blog-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/daily-blog-launchd.log</string>
</dict>
</plist>"

# ── 9. com.yabby.news-digest ──────────────────────────────────────────────
# Daily news digest. Fetches digest-tier RSS feeds, builds a structured
# prompt, dispatches to OpenClaw agent for LLM generation, delivers to
# Telegram. Moved from openclaw cron in v0.7.9: complex multi-step
# generation works better as a host-side script than an agent turn.
write_plist "com.yabby.news-digest" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.news-digest</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/news-digest.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>10</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/news-digest-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/news-digest-launchd.log</string>
</dict>
</plist>"

# ── 10. com.yabby.wiki-compile ────────────────────────────────────────────
# Mon/Wed/Fri wiki compilation. Reads feed cache, scores articles, calls
# mlx-vlm directly for wiki page generation, writes to ~/.yabby/wiki/.
write_plist "com.yabby.wiki-compile" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.wiki-compile</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/wiki-compile.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <array>
        <dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>4</integer><key>Minute</key><integer>0</integer></dict>
        <dict><key>Weekday</key><integer>3</integer><key>Hour</key><integer>4</integer><key>Minute</key><integer>0</integer></dict>
        <dict><key>Weekday</key><integer>5</integer><key>Hour</key><integer>4</integer><key>Minute</key><integer>0</integer></dict>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/wiki-compile-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/wiki-compile-launchd.log</string>
</dict>
</plist>"

# ── 11. com.yabby.check-image-updates ────────────────────────────────────
# Daily image update checker. Compares SHA256-pinned digests against
# upstream registries. Writes results to ~/.yabby/tool-results/image-updates/.
# The agent reads these results and cross-references with grype scan data
# to recommend which updates to apply.
write_plist "com.yabby.check-image-updates" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.check-image-updates</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${YABBY_DIR}/scripts/check-image-updates.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>4</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/check-image-updates-launchd.log</string>

    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/check-image-updates-launchd.log</string>
</dict>
</plist>"

# ── History note ──────────────────────────────────────────────────────────
# scan-images, check-advisories, daily-blog migrated FROM openclaw cron
# TO launchd in v0.7.6: the slim gateway container lacks python3/grype/yq.
# check-image-updates added in v0.7.7 as a pure host-side script (uses
# docker manifest inspect). All four write structured results to
# ~/.yabby/tool-results/ which is mounted read-only into the gateway.

# ── 11. com.yabby.vdirsyncer-sync ─────────────────────────────────────
# Every 15 minutes: sync iCal feeds into Radicale via vdirsyncer.
# Config: ~/.config/vdirsyncer/config (materialised by wizard).
write_plist "com.yabby.vdirsyncer-sync" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
    <key>Label</key>
    <string>com.yabby.vdirsyncer-sync</string>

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
printf "  com.yabby.mlx-tool         — mlx_lm.server tool model (Qwen3-8B, :11435, KeepAlive)\n"
printf "  com.yabby.mlx-reason       — mlx_lm.server reasoning model (Qwen3.5-9B, :11436, KeepAlive)\n"
printf "  com.yabby.mlx-restart      — daily kickstart of both mlx-lm servers at 03:00\n"
printf "  com.yabby.start            — runs start.sh at login\n"
printf "  com.yabby.health           — health check every 5 minutes\n"
printf "  com.yabby.backup           — restic backup every hour\n"
printf "  com.yabby.tailscale        — tailscale up at login\n"
printf "  com.yabby.resend-inbound   — Resend inbound poll every 60 seconds\n"
printf "  com.yabby.update           — weekly update (Sun 03:00)\n"
printf "  com.yabby.vdirsyncer-sync  — vdirsyncer calendar sync every 15 min\n"
printf "\n"
printf "${BOLD}Scheduled jobs now running via native OpenClaw cron:${RESET}\n"
printf "  news-digest, daily-news-roundup, calendar-summary,\n"
printf "  email-prioritize, rss-summarize, wiki-compile,\n"
printf "  advisory-check, container-vuln-scan — all registered via\n"
printf "  the wizard's step_register_cron_jobs step and visible via:\n"
printf "      docker exec yabby-openclaw-gateway-1 node dist/index.js cron list\n"
printf "\n"
printf "${BOLD}Optional: system-level VRAM cap${RESET}\n"
printf "  launchd/com.yabby.iogpu-cap.plist.template — raise\n"
printf "  iogpu.wired_limit_mb to 20 GB. NOT installed automatically\n"
printf "  (system-level, requires sudo). See plist header for install steps.\n"
printf "\n${BOLD}Logs:${RESET} %s\n" "$LOG_DIR"
printf "\n${BOLD}To check status:${RESET}\n"
printf "  launchctl list | grep yabby\n"
printf "\n${BOLD}To unload all agents:${RESET}\n"
printf "  for plist in %s/com.yabby.*.plist; do launchctl unload \"\$plist\"; done\n" \
  "$LAUNCH_AGENTS_DIR"
printf "\n${GREEN}${BOLD}launchd agents installed and loaded.${RESET}\n\n"
