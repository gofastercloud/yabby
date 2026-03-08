# Sidecar Stack Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Replace the single-container OpenClaw deployment with a 5-service sidecar stack (OpenClaw, LiteLLM, Blocky, SearXNG, egress-firewall) that provides filtered outbound access, DNS threat filtering, self-hosted search, and Bedrock LLM backend.

**Architecture:** All services defined in a single docker-compose.yml written by userdata.sh. Two Docker networks (internal + egress) with per-container iptables rules. Secrets fetched from AWS Secrets Manager at boot. Egress-firewall sidecar maintains iptables rules in a loop.

**Tech Stack:** Docker Compose v2, Blocky DNS, LiteLLM (Bedrock backend), SearXNG, iptables, AWS Secrets Manager, bash

**Design doc:** `docs/plans/2026-03-08-sidecar-stack-design.md`

---

### Task 1: Write Blocky DNS Config

**Files:**
- Create: `configs/blocky-config.yml`

**Step 1: Create the Blocky config file**

Adapted from `master` branch `examples/blocky-config.yml` with added DoH-bypass denylist.

```yaml
# configs/blocky-config.yml
upstream:
  default:
    - https://cloudflare-dns.com/dns-query
    - https://dns.quad9.net/dns-query

port: 53

blocking:
  denylists:
    threats:
      - https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts
      - https://urlhaus.abuse.ch/downloads/hostfile/
      - https://phishing.army/download/phishing_army_blocklist.txt
      - https://gitlab.com/quidsup/notrack-blocklists/-/raw/master/notrack-malware.txt
      - https://v.firebog.net/hosts/RPiList-Malware.txt
      - https://v.firebog.net/hosts/RPiList-Phishing.txt
    cryptomining:
      - https://raw.githubusercontent.com/hoshsadiq/adblock-nocoin-list/master/hosts.txt
      - https://zerodot1.gitlab.io/CoinBlockerLists/hosts_browser
    doh-bypass:
      - |
        # Block DoH providers to prevent DNS bypass
        cloudflare-dns.com
        dns.google
        dns.quad9.net
        doh.opendns.com
        dns.adguard.com
        doh.cleanbrowsing.org
        dns.nextdns.io
        doh.mullvad.net
  allowlists:
    safe:
      - |
        # Messaging platforms
        api.slack.com
        wss-primary.slack.com
        wss-backup.slack.com
        api.telegram.org
        # Google Workspace
        imap.gmail.com
        smtp.gmail.com
        www.googleapis.com
        oauth2.googleapis.com
        accounts.google.com
        # CalDAV (iCloud)
        caldav.icloud.com
        # Bedrock (LiteLLM)
        bedrock-runtime.ap-southeast-2.amazonaws.com
        sts.ap-southeast-2.amazonaws.com
        # Search engines (SearXNG)
        www.google.com
        www.bing.com
        duckduckgo.com
        html.duckduckgo.com
        search.brave.com
        en.wikipedia.org
        # ClawSec advisories
        clawsec.prompt.security
  clientGroupsBlock:
    default:
      - threats
      - cryptomining
    # Apply DoH-bypass denylist to OpenClaw only (not Blocky itself)
    172.28.0.10/32:
      - threats
      - cryptomining
      - doh-bypass
  blockType: zeroIP
  refreshPeriod: 4h

queryLog:
  type: console

caching:
  minTime: 5m
  maxTime: 30m
  prefetching: true
```

**Step 2: Commit**

```bash
git add configs/blocky-config.yml
git commit -m "feat: add Blocky DNS firewall config with DoH-bypass denylist"
```

---

### Task 2: Write LiteLLM Config for Bedrock

**Files:**
- Create: `configs/litellm-config.yml`

**Step 1: Create the LiteLLM config**

```yaml
# configs/litellm-config.yml
# LiteLLM proxy config for AWS Bedrock
# Uses EC2 instance role credentials (no API keys needed)
model_list:
  - model_name: "claude-sonnet"
    litellm_params:
      model: "bedrock/anthropic.claude-sonnet-4-6-20250514"
      aws_region_name: "ap-southeast-2"
  - model_name: "claude-haiku"
    litellm_params:
      model: "bedrock/anthropic.claude-haiku-4-5-20251001"
      aws_region_name: "ap-southeast-2"

litellm_settings:
  drop_params: true
  set_verbose: false
  num_retries: 2
  request_timeout: 120
  telemetry: false

general_settings:
  master_key: "sk-openclaw-litellm-local"
```

**Step 2: Commit**

```bash
git add configs/litellm-config.yml
git commit -m "feat: add LiteLLM config for Bedrock backend"
```

---

### Task 3: Write SearXNG Config

**Files:**
- Create: `configs/searxng-settings.yml`

**Step 1: Create SearXNG settings**

Copy from `master` branch `examples/searxng-settings.yml`, same content. Agent-optimized: JSON API enabled, only text search engines, no image/video.

```yaml
# configs/searxng-settings.yml
use_default_settings: true

general:
  instance_name: "OpenDeclawed Search"
  debug: false
  donation_url: false
  contact_url: false
  enable_metrics: false

search:
  formats:
    - html
    - json
  safe_search: 0
  autocomplete: ""
  default_lang: "en"

server:
  bind_address: "0.0.0.0"
  port: 8080
  secret_key: "GENERATED_AT_BOOT"
  public_instance: false
  limiter: true
  image_proxy: false

ui:
  static_use_hash: true
  default_theme: simple
  results_on_new_tab: false

engines:
  - name: google
    engine: google
    shortcut: g
    disabled: false
  - name: bing
    engine: bing
    shortcut: b
    disabled: false
  - name: duckduckgo
    engine: duckduckgo
    shortcut: ddg
    disabled: false
  - name: wikipedia
    engine: wikipedia
    shortcut: wp
    disabled: false
  - name: brave
    engine: brave
    shortcut: br
    disabled: false
  - name: google images
    engine: google_images
    disabled: true
  - name: bing images
    engine: bing_images
    disabled: true
  - name: google videos
    engine: google_videos
    disabled: true
  - name: bing videos
    engine: bing_videos
    disabled: true
```

**Step 2: Commit**

```bash
git add configs/searxng-settings.yml
git commit -m "feat: add SearXNG agent-optimized search config"
```

---

### Task 4: Rewrite userdata.sh — Secrets Fetch

**Files:**
- Modify: `scripts/userdata.sh` (insert after step 7 Docker daemon hardening, before step 8 iptables)

**Step 1: Add secrets fetch section**

Insert new section 8 after Docker daemon hardening (current step 7). This replaces the old inline gateway token generation. All subsequent section numbers shift.

```bash
# ---------------------------------------------------------------------------
# 8. Fetch secrets from Secrets Manager
# ---------------------------------------------------------------------------
log "Fetching secrets from Secrets Manager"
REGION=$(ec2-metadata -z | cut -d' ' -f2 | sed 's/.$//' 2>/dev/null || \
         curl -sf http://169.254.169.254/latest/meta-data/placement/region)

fetch_secret() {
    local secret_id="$1"
    aws secretsmanager get-secret-value \
        --region "${REGION}" \
        --secret-id "${secret_id}" \
        --query 'SecretString' \
        --output text 2>/dev/null || echo ""
}

SLACK_BOT_TOKEN=$(fetch_secret "/openclaw/slack/bot-token")
TELEGRAM_BOT_TOKEN=$(fetch_secret "/openclaw/telegram/bot-token")
GMAIL_IMAP_PASSWORD=$(fetch_secret "/openclaw/gmail/imap-password")
CALDAV_CREDENTIALS=$(fetch_secret "/openclaw/caldav/credentials")
GDRIVE_OAUTH_TOKEN=$(fetch_secret "/openclaw/gdrive/oauth-token")
OWNER_EMAIL=$(fetch_secret "/openclaw/owner/email")
OWNER_MOBILE=$(fetch_secret "/openclaw/owner/mobile")
SEARXNG_SECRET=$(openssl rand -hex 16)
LITELLM_MASTER_KEY="sk-openclaw-litellm-local"

# Write .env file for docker-compose (secrets never in compose yaml)
cat > /etc/openclaw/.env << ENVEOF
SLACK_BOT_TOKEN=${SLACK_BOT_TOKEN}
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
GMAIL_IMAP_PASSWORD=${GMAIL_IMAP_PASSWORD}
CALDAV_CREDENTIALS=${CALDAV_CREDENTIALS}
GDRIVE_OAUTH_TOKEN=${GDRIVE_OAUTH_TOKEN}
OWNER_EMAIL=${OWNER_EMAIL}
OWNER_MOBILE=${OWNER_MOBILE}
SEARXNG_SECRET=${SEARXNG_SECRET}
LITELLM_MASTER_KEY=${LITELLM_MASTER_KEY}
ENVEOF
chmod 0600 /etc/openclaw/.env
chown openclaw:openclaw /etc/openclaw/.env

log "Secrets fetched and .env written"
```

**Step 2: Run shellcheck on userdata.sh**

Run: `shellcheck scripts/userdata.sh`
Expected: No errors (warnings OK)

**Step 3: Commit**

```bash
git add scripts/userdata.sh
git commit -m "feat: fetch secrets from Secrets Manager at boot"
```

---

### Task 5: Rewrite userdata.sh — Iptables (Egress Firewall)

**Files:**
- Modify: `scripts/userdata.sh` (replace current step 8 iptables section)

**Step 1: Replace the iptables section**

The current flush-and-rebuild approach in userdata runs once at boot. Replace it with writing a firewall script that the egress-firewall container will run in a loop instead. The host-level rules are removed — all firewall management moves to the container.

Remove the entire current "8. Block IMDS access from Docker containers" section (lines 190-226 in current file). Replace with a simpler note:

```bash
# ---------------------------------------------------------------------------
# 9. Container egress firewall
# ---------------------------------------------------------------------------
# Firewall rules are managed by the egress-firewall container (see
# docker-compose.yml). It runs with NET_ADMIN capability and rebuilds
# the DOCKER-USER iptables chain every 60s. No host-level rules needed.
log "Container firewall will be managed by egress-firewall sidecar"
```

**Step 2: Commit**

```bash
git add scripts/userdata.sh
git commit -m "refactor: move iptables management to egress-firewall container"
```

---

### Task 6: Rewrite userdata.sh — Write Config Files

**Files:**
- Modify: `scripts/userdata.sh` (replace config writing sections)

**Step 1: Replace the openclaw.json, Blocky, LiteLLM, and SearXNG config writing**

After the secrets fetch section, write all config files to disk. The Blocky, LiteLLM, and SearXNG configs are written inline in userdata (not fetched from the repo, since repo files aren't on the instance).

The openclaw.json changes:
- Remove `web_search` and `web_browse` from tools allow list
- Add `models.bedrockDiscovery.enabled: false` (already done)
- Add LLM provider config pointing to `http://litellm:4000/v1`

Write Blocky config to `/etc/openclaw/config/blocky-config.yml`.
Write LiteLLM config to `/etc/openclaw/config/litellm-config.yml`.
Write SearXNG config to `/etc/openclaw/config/searxng-settings.yml`.

The content matches Tasks 1-3 above exactly.

**Step 2: Commit**

```bash
git add scripts/userdata.sh
git commit -m "feat: write Blocky, LiteLLM, SearXNG configs in userdata"
```

---

### Task 7: Rewrite userdata.sh — Docker Compose (5-Service Stack)

**Files:**
- Modify: `scripts/userdata.sh` (replace docker-compose.yml section)

**Step 1: Replace the docker-compose.yml heredoc**

The new compose file defines 5 services with two networks. Key patterns from `master`:
- `x-hardened-defaults` YAML anchor for DRY security config
- Static IPs for iptables source matching
- Health checks with dependency ordering: egress-firewall → blocky → litellm/searxng → openclaw
- All containers use `dns: 172.27.0.53` (Blocky)
- `env_file: /etc/openclaw/.env` for secrets injection into openclaw

```yaml
x-hardened-defaults: &hardened-defaults
  security_opt:
    - no-new-privileges:true
  cap_drop:
    - ALL
  ipc: private
  restart: unless-stopped
  logging:
    driver: json-file
    options:
      max-size: 10m
      max-file: "3"

services:
  egress-firewall:
    image: alpine:3.19
    container_name: openclaw-egress-firewall
    network_mode: host
    cap_add: [NET_ADMIN, NET_RAW]
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    ipc: private
    restart: unless-stopped
    entrypoint: /bin/sh -c '<FIREWALL_SCRIPT>'
    healthcheck:
      test: ["CMD-SHELL", "iptables -C DOCKER-USER -d 10.0.0.0/8 -j DROP 2>/dev/null"]
      interval: 10s
      timeout: 5s
      retries: 6
      start_period: 15s
    deploy:
      resources:
        limits:
          memory: 32m
          cpus: "0.05"

  blocky:
    <<: *hardened-defaults
    image: spx01/blocky:v0.24
    container_name: openclaw-blocky
    command: ["--config", "/app/config/config.yml"]
    networks:
      openclaw-internal:
        ipv4_address: 172.27.0.53
      openclaw-egress:
        ipv4_address: 172.28.0.53
    volumes:
      - /etc/openclaw/config/blocky-config.yml:/app/config/config.yml:ro
    tmpfs:
      - /tmp:size=64m,noexec,nosuid,nodev
    read_only: true
    cap_add: [NET_BIND_SERVICE]
    user: "65534:65534"
    healthcheck:
      test: ["CMD", "/app/blocky", "healthcheck", "--port", "53"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s
    depends_on:
      egress-firewall:
        condition: service_healthy
    deploy:
      resources:
        limits:
          memory: 64m
          cpus: "0.1"

  litellm:
    <<: *hardened-defaults
    image: ghcr.io/berriai/litellm:main-stable
    container_name: openclaw-litellm
    command: ["--config", "/app/config.yaml", "--port", "4000"]
    networks:
      openclaw-internal:
        ipv4_address: 172.27.0.20
      openclaw-egress:
        ipv4_address: 172.28.0.20
    dns:
      - 172.27.0.53
    volumes:
      - /etc/openclaw/config/litellm-config.yml:/app/config.yaml:ro
    environment:
      - LITELLM_MASTER_KEY=${LITELLM_MASTER_KEY}
      - LITELLM_LOG_LEVEL=info
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid,nodev
    user: "65534:65534"
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness')"]
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 20s
    depends_on:
      egress-firewall:
        condition: service_healthy
      blocky:
        condition: service_healthy
    deploy:
      resources:
        limits:
          memory: 256m
          cpus: "0.25"

  searxng:
    <<: *hardened-defaults
    image: searxng/searxng:latest
    container_name: openclaw-searxng
    networks:
      openclaw-internal:
        ipv4_address: 172.27.0.30
      openclaw-egress:
        ipv4_address: 172.28.0.30
    dns:
      - 172.27.0.53
    volumes:
      - /etc/openclaw/config/searxng-settings.yml:/etc/searxng/settings.yml:ro
    environment:
      - SEARXNG_SECRET=${SEARXNG_SECRET}
    tmpfs:
      - /tmp:size=64m,noexec,nosuid,nodev
    read_only: true
    user: "65534:65534"
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:8080/healthz || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s
    depends_on:
      egress-firewall:
        condition: service_healthy
      blocky:
        condition: service_healthy
    deploy:
      resources:
        limits:
          memory: 256m
          cpus: "0.25"

  openclaw:
    <<: *hardened-defaults
    image: ghcr.io/openclaw/openclaw:v0.25-stable
    container_name: openclaw
    networks:
      openclaw-internal:
        ipv4_address: 172.27.0.10
      openclaw-egress:
        ipv4_address: 172.28.0.10
    dns:
      - 172.27.0.53
    ports:
      - "127.0.0.1:18789:18789"
    env_file:
      - /etc/openclaw/.env
    environment:
      - OPENCLAW_HOST=0.0.0.0
      - OPENCLAW_PORT=18789
      - AWS_EC2_METADATA_DISABLED=true
      - AWS_EC2_METADATA_V1_DISABLED=true
      - AWS_DEFAULT_REGION=
      - AWS_ACCESS_KEY_ID=
      - AWS_SECRET_ACCESS_KEY=
      - AWS_SESSION_TOKEN=
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid,nodev
      - /run:size=64m,noexec,nosuid,nodev
    volumes:
      - openclaw-data:/data
      - /var/log/openclaw:/var/log/openclaw
      - /etc/openclaw/config/openclaw.json:/home/openclaw/.openclaw/openclaw.json:ro
      - /etc/openclaw/config/skills.allowlist.json:/home/openclaw/.openclaw/skills.allowlist.json:ro
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:18789/health || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
    depends_on:
      litellm:
        condition: service_healthy
      searxng:
        condition: service_healthy
    deploy:
      resources:
        limits:
          memory: 1024m
          cpus: "1.0"

networks:
  openclaw-internal:
    driver: bridge
    internal: true
    ipam:
      config:
        - subnet: 172.27.0.0/24
  openclaw-egress:
    driver: bridge
    ipam:
      config:
        - subnet: 172.28.0.0/24

volumes:
  openclaw-data:
```

The egress-firewall entrypoint script (inline in compose YAML) implements the iptables rules from the design doc Section 3, adapted from `master` branch. Key differences from master:
- Per-container source IP rules for IMDS (allow LiteLLM 172.28.0.20, block OpenClaw 172.28.0.10)
- Port-restricted egress: Blocky/LiteLLM/SearXNG port 443 only, OpenClaw port 443 + 993
- DoH IP blocking for OpenClaw only (Blocky exempted)

**Step 2: Commit**

```bash
git add scripts/userdata.sh
git commit -m "feat: 5-service docker-compose with egress firewall and health checks"
```

---

### Task 8: Rewrite userdata.sh — Startup and Health Check

**Files:**
- Modify: `scripts/userdata.sh` (add startup section before cfn-signal)

**Step 1: Add docker compose up and health wait**

Insert before the cfn-signal section:

```bash
# ---------------------------------------------------------------------------
# N. Start OpenClaw sidecar stack
# ---------------------------------------------------------------------------
log "Starting OpenClaw sidecar stack"
cd /etc/openclaw && docker compose up -d

# Wait for OpenClaw health check (up to 3 minutes)
log "Waiting for OpenClaw to become healthy..."
HEALTH_OK=0
for i in $(seq 1 36); do
    if curl -sf http://127.0.0.1:18789/health >/dev/null 2>&1; then
        HEALTH_OK=1
        break
    fi
    sleep 5
done

if [ "${HEALTH_OK}" -eq 1 ]; then
    log "OpenClaw is healthy"
else
    log "WARN: OpenClaw health check did not pass within 3 minutes"
    log "Container status:"
    docker compose -f /etc/openclaw/docker-compose.yml ps
    docker compose -f /etc/openclaw/docker-compose.yml logs --tail=20
fi
```

**Step 2: Commit**

```bash
git add scripts/userdata.sh
git commit -m "feat: add docker compose startup and health check wait"
```

---

### Task 9: Update Integrity Baseline

**Files:**
- Modify: `scripts/userdata.sh` (update integrity check to cover new config files)

**Step 1: Add new config files to integrity baseline**

Update the integrity baseline loop to include all config files:

```bash
for f in \
    /etc/openclaw/config/openclaw.json \
    /etc/openclaw/docker-compose.yml \
    /etc/openclaw/config/blocky-config.yml \
    /etc/openclaw/config/litellm-config.yml \
    /etc/openclaw/config/searxng-settings.yml \
; do
```

**Step 2: Commit**

```bash
git add scripts/userdata.sh
git commit -m "fix: expand integrity baseline to cover all sidecar configs"
```

---

### Task 10: Update repo config files and tests

**Files:**
- Modify: `tests/snapshots/test_compute_stack/test_snapshot/compute_stack.json` (snapshot update)

**Step 1: Run tests to verify nothing broke**

Run: `uv run python -m pytest tests/ -q`
Expected: 71 passed

Snapshot tests may need updating if the userdata hash changed (it will, since we modified userdata.sh). Update snapshots:

Run: `uv run python -m pytest tests/ --snapshot-update -q`

**Step 2: Run tests again to confirm**

Run: `uv run python -m pytest tests/ -q`
Expected: All pass

**Step 3: Commit**

```bash
git add tests/
git commit -m "fix: update snapshots for sidecar stack userdata changes"
```

---

### Task 11: Final validation and push

**Step 1: Review the complete userdata.sh**

Read the full file, verify section numbering is sequential, no syntax errors in heredocs.

**Step 2: Run shellcheck**

Run: `shellcheck scripts/userdata.sh`
Expected: No errors

**Step 3: Verify docker-compose syntax**

Run: `docker compose -f /dev/stdin config < <(sed -n '/^services:/,/^$/p' scripts/userdata.sh)` or manually review the YAML.

**Step 4: Commit any final fixes**

**Step 5: Push**

```bash
git push origin main
```
