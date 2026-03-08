#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# OpenDeclawed EC2 UserData -- Amazon Linux 2023 (Graviton / ARM64)
# Provisioning version: 2026-03-08
#
# Idempotent: safe to re-run on an already-provisioned instance.
# ---------------------------------------------------------------------------
set -euo pipefail

LOG_TAG="[openclaw-userdata]"
log() { echo "${LOG_TAG} $(date '+%Y-%m-%dT%H:%M:%S%z') $*"; }

log "Starting OpenDeclawed instance provisioning"

# ---------------------------------------------------------------------------
# Detect architecture for correct binary downloads
# ---------------------------------------------------------------------------
ARCH=$(uname -m)
case "${ARCH}" in
    aarch64) COMPOSE_ARCH="linux-aarch64" ;;
    x86_64)  COMPOSE_ARCH="linux-x86_64" ;;
    *)       log "ERROR: Unsupported architecture ${ARCH}"; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# Detect AWS region (needed for secrets fetch and cfn-signal)
# ---------------------------------------------------------------------------
REGION=$(ec2-metadata -z 2>/dev/null | cut -d' ' -f2 | sed 's/.$//' || \
         curl -sf http://169.254.169.254/latest/meta-data/placement/region)

# ---------------------------------------------------------------------------
# 1. Security updates
# ---------------------------------------------------------------------------
log "Applying security updates"
dnf update -y --security

# ---------------------------------------------------------------------------
# 2. Install Docker
# ---------------------------------------------------------------------------
if ! command -v docker &>/dev/null; then
    log "Installing Docker"
    dnf install -y docker
fi
systemctl enable --now docker

# ---------------------------------------------------------------------------
# 3. Install Docker Compose v2 plugin
# ---------------------------------------------------------------------------
COMPOSE_VERSION="v2.32.4"
COMPOSE_PLUGIN="/usr/local/lib/docker/cli-plugins/docker-compose"
if [ ! -x "${COMPOSE_PLUGIN}" ]; then
    log "Installing Docker Compose ${COMPOSE_VERSION} plugin"
    mkdir -p /usr/local/lib/docker/cli-plugins
    curl -SL \
        "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-${COMPOSE_ARCH}" \
        -o "${COMPOSE_PLUGIN}"
    # Verify checksum -- update these when bumping COMPOSE_VERSION
    COMPOSE_SHA256_FILE=$(mktemp)
    curl -SL \
        "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/checksums.txt" \
        -o "${COMPOSE_SHA256_FILE}"
    EXPECTED_SHA=$(grep "docker-compose-${COMPOSE_ARCH}" "${COMPOSE_SHA256_FILE}" | awk '{print $1}')
    ACTUAL_SHA=$(sha256sum "${COMPOSE_PLUGIN}" | awk '{print $1}')
    rm -f "${COMPOSE_SHA256_FILE}"
    if [ "${EXPECTED_SHA}" != "${ACTUAL_SHA}" ]; then
        log "ERROR: Docker Compose checksum mismatch! Expected=${EXPECTED_SHA} Got=${ACTUAL_SHA}"
        rm -f "${COMPOSE_PLUGIN}"
        exit 1
    fi
    log "Docker Compose checksum verified: ${ACTUAL_SHA}"
    chmod +x "${COMPOSE_PLUGIN}"
fi
log "Docker Compose version: $(docker compose version)"

# ---------------------------------------------------------------------------
# 4. Install and configure CloudWatch Agent
# ---------------------------------------------------------------------------
if ! rpm -q amazon-cloudwatch-agent &>/dev/null; then
    log "Installing CloudWatch Agent"
    dnf install -y amazon-cloudwatch-agent
fi

cat > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json << 'CWEOF'
{
  "agent": {
    "metrics_collection_interval": 60,
    "run_as_user": "cwagent"
  },
  "metrics": {
    "namespace": "OpenDeclawed/EC2",
    "append_dimensions": {
      "InstanceId": "${aws:InstanceId}"
    },
    "metrics_collected": {
      "cpu": {
        "measurement": [
          "cpu_usage_idle",
          "cpu_usage_user",
          "cpu_usage_system"
        ],
        "totalcpu": true
      },
      "mem": {
        "measurement": [
          "mem_used_percent",
          "mem_available_percent"
        ]
      },
      "disk": {
        "measurement": [
          "used_percent"
        ],
        "resources": ["*"],
        "ignore_file_system_types": ["tmpfs", "devtmpfs", "overlay"]
      }
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/var/log/messages",
            "log_group_name": "/openclaw/system/messages",
            "log_stream_name": "{instance_id}",
            "retention_in_days": 90
          },
          {
            "file_path": "/var/log/openclaw/*.log",
            "log_group_name": "/openclaw/application",
            "log_stream_name": "{instance_id}/{file_name}",
            "retention_in_days": 90
          },
          {
            "file_path": "/var/log/openclaw/security-alerts.log",
            "log_group_name": "/openclaw/security-alerts",
            "log_stream_name": "{instance_id}",
            "retention_in_days": 365
          }
        ]
      }
    }
  }
}
CWEOF

systemctl enable --now amazon-cloudwatch-agent

# ---------------------------------------------------------------------------
# 5. SSM Agent (pre-installed on AL2023 -- ensure running)
# ---------------------------------------------------------------------------
log "Ensuring SSM Agent is running"
systemctl enable --now amazon-ssm-agent
systemctl is-active amazon-ssm-agent || { log "ERROR: SSM agent not running"; exit 1; }

# ---------------------------------------------------------------------------
# 6. Create openclaw user
# ---------------------------------------------------------------------------
if ! id openclaw &>/dev/null; then
    log "Creating openclaw user"
    useradd -r -m -s /bin/bash openclaw
fi
usermod -aG docker openclaw

# Create application log directory
mkdir -p /var/log/openclaw
chown openclaw:openclaw /var/log/openclaw
chmod 0750 /var/log/openclaw

# Create config directory
mkdir -p /etc/openclaw/config
chown openclaw:openclaw /etc/openclaw /etc/openclaw/config
chmod 0750 /etc/openclaw /etc/openclaw/config

# ---------------------------------------------------------------------------
# 7. Docker daemon hardening
# ---------------------------------------------------------------------------
log "Hardening Docker daemon configuration"
mkdir -p /etc/docker
cat > /etc/docker/daemon.json << 'DOCKEREOF'
{
  "icc": false,
  "no-new-privileges": true,
  "userns-remap": "default",
  "userland-proxy": false,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
DOCKEREOF

systemctl restart docker

# ---------------------------------------------------------------------------
# 8. Container egress firewall
# ---------------------------------------------------------------------------
# Firewall rules are managed by the egress-firewall container (see
# docker-compose.yml). It runs with NET_ADMIN capability and rebuilds
# the DOCKER-USER iptables chain every 60s. No host-level rules needed.
log "Container firewall will be managed by egress-firewall sidecar"

# ---------------------------------------------------------------------------
# 9. Fetch secrets from Secrets Manager
# ---------------------------------------------------------------------------
log "Fetching secrets from Secrets Manager"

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

# ---------------------------------------------------------------------------
# 10. Write sidecar stack configuration files
# ---------------------------------------------------------------------------
log "Writing OpenClaw sidecar stack configuration"

# --- Blocky DNS config (no variable expansion needed) ---
cat > /etc/openclaw/config/blocky-config.yml << 'BLOCKYEOF'
# Blocky DNS firewall configuration for OpenDeclawed sidecar stack.
# Provides DNS-level threat filtering, cryptomining blocking, and
# DoH-bypass prevention for the OpenClaw container.

upstreams:
  groups:
    default:
      - https://cloudflare-dns.com/dns-query
      - https://dns.quad9.net/dns-query

ports:
  dns: 53

blocking:
  denylists:
    threats:
      - https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts
      - https://urlhaus.abuse.ch/downloads/hostfile/
      - https://phishing.army/download/phishing_army_blocklist.txt
      - https://raw.githubusercontent.com/notracking/hosts-blocklists/master/hostnames.txt
      - https://raw.githubusercontent.com/RPiList/specials/master/Blocklisten/malware
      - https://raw.githubusercontent.com/RPiList/specials/master/Blocklisten/Phishing-Angriffe
    cryptomining:
      - https://raw.githubusercontent.com/nicehash/NoCoin/master/hosts.txt
      - https://zerodot1.gitlab.io/CoinBlockerLists/hosts
    doh-bypass:
      - |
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
        api.slack.com
        wss-primary.slack.com
        wss-backup.slack.com
        api.telegram.org
        imap.gmail.com
        smtp.gmail.com
        www.googleapis.com
        oauth2.googleapis.com
        accounts.google.com
        caldav.icloud.com
        bedrock-runtime.ap-southeast-2.amazonaws.com
        sts.ap-southeast-2.amazonaws.com
        www.google.com
        www.bing.com
        duckduckgo.com
        html.duckduckgo.com
        search.brave.com
        en.wikipedia.org
        clawsec.prompt.security

  clientGroupsBlock:
    default:
      - threats
      - cryptomining
    172.28.0.10/32:
      - threats
      - cryptomining
      - doh-bypass

  blockType: zeroIp
  loading:
    refreshPeriod: 4h

queryLog:
  type: console

caching:
  minTime: 5m
  maxTime: 30m
  prefetching: true
BLOCKYEOF
chmod 0600 /etc/openclaw/config/blocky-config.yml
chown openclaw:openclaw /etc/openclaw/config/blocky-config.yml

# --- LiteLLM config (no variable expansion needed) ---
cat > /etc/openclaw/config/litellm-config.yml << 'LITELLMEOF'
# LiteLLM proxy configuration for OpenDeclawed sidecar stack.
# Routes model requests to AWS Bedrock (ap-southeast-2).

model_list:
  - model_name: claude-sonnet
    litellm_params:
      model: bedrock/anthropic.claude-sonnet-4-6-20250514
      aws_region_name: ap-southeast-2

  - model_name: claude-haiku
    litellm_params:
      model: bedrock/anthropic.claude-haiku-4-5-20251001
      aws_region_name: ap-southeast-2

litellm_settings:
  drop_params: true
  set_verbose: false
  num_retries: 2
  request_timeout: 120
  telemetry: false

general_settings:
  master_key: sk-openclaw-litellm-local
LITELLMEOF
chmod 0600 /etc/openclaw/config/litellm-config.yml
chown openclaw:openclaw /etc/openclaw/config/litellm-config.yml

# --- SearXNG config (needs SEARXNG_SECRET expansion) ---
cat > /etc/openclaw/config/searxng-settings.yml << SEARXNGEOF
# SearXNG agent-optimized configuration for OpenDeclawed sidecar stack.
# Provides JSON search API for AI agent web search.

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
  secret_key: "${SEARXNG_SECRET}"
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
    disabled: false

  - name: bing
    engine: bing
    disabled: false

  - name: duckduckgo
    engine: duckduckgo
    disabled: false

  - name: wikipedia
    engine: wikipedia
    disabled: false

  - name: brave
    engine: brave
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
SEARXNGEOF
chmod 0600 /etc/openclaw/config/searxng-settings.yml
chown openclaw:openclaw /etc/openclaw/config/searxng-settings.yml

# --- OpenClaw JSON config ---
# Generate gateway token and persist to a file for rotation
GATEWAY_TOKEN_FILE="/etc/openclaw/config/.gateway-token"
if [ ! -f "${GATEWAY_TOKEN_FILE}" ]; then
    openssl rand -hex 32 > "${GATEWAY_TOKEN_FILE}"
fi
chmod 600 "${GATEWAY_TOKEN_FILE}"
chown openclaw:openclaw "${GATEWAY_TOKEN_FILE}"
GATEWAY_TOKEN=$(cat "${GATEWAY_TOKEN_FILE}")

cat > /etc/openclaw/config/openclaw.json << OCEOF
{
  "gateway": {
    "auth": {
      "mode": "trusted-proxy",
      "token": "${GATEWAY_TOKEN}"
    },
    "bind": "lan",
    "port": 18789,
    "trustedProxies": ["10.0.0.0/16"],
    "controlUi": {
      "allowedOrigins": ["https://claw.threatkrew.io"],
      "allowInsecureAuth": false,
      "dangerouslyDisableDeviceAuth": false,
      "dangerouslyAllowHostHeaderOriginFallback": false
    },
    "http": {
      "securityHeaders": {
        "strictTransportSecurity": true
      }
    }
  },
  "channels": {
    "telegram": {
      "dmPolicy": "allowlist"
    },
    "slack": {
      "dmPolicy": "allowlist"
    }
  },
  "tools": {
    "allow": [
      "messages_send",
      "messages_read",
      "contacts_list",
      "contacts_read",
      "calendar_read",
      "notes_read",
      "notes_write"
    ],
    "deny": [
      "gateway",
      "cron",
      "sessions_spawn",
      "sessions_send",
      "exec",
      "shell",
      "terminal",
      "code_exec",
      "skills_install",
      "skills_remove",
      "web_search",
      "web_browse"
    ],
    "exec": {
      "security": "deny",
      "host": "sandbox"
    },
    "fs": {
      "workspaceOnly": true
    },
    "elevated": {
      "enabled": false
    }
  },
  "agents": {
    "defaults": {
      "sandbox": {
        "mode": "all",
        "scope": "session",
        "workspaceAccess": "ro",
        "docker": {
          "network": "none",
          "dangerouslyAllowReservedContainerTargets": false,
          "dangerouslyAllowExternalBindSources": false,
          "dangerouslyAllowContainerNamespaceJoin": false
        }
      }
    }
  },
  "models": {
    "bedrockDiscovery": {
      "enabled": false
    }
  },
  "browser": {
    "ssrfPolicy": {
      "dangerouslyAllowPrivateNetwork": false
    }
  },
  "discovery": {
    "mdns": {
      "mode": "off"
    }
  },
  "logging": {
    "redactSensitive": "all",
    "file": "/var/log/openclaw/openclaw.log"
  },
  "session": {
    "dmScope": "per-channel-peer"
  },
  "skills": {
    "clawHub": {
      "enabled": false
    },
    "allowlist": {
      "enabled": true,
      "path": "/home/openclaw/.openclaw/skills.allowlist.json"
    }
  }
}
OCEOF
chmod 600 /etc/openclaw/config/openclaw.json
chown openclaw:openclaw /etc/openclaw/config/openclaw.json

# --- Skills allowlist (no skills permitted by default) ---
if [ ! -f /etc/openclaw/config/skills.allowlist.json ]; then
    cat > /etc/openclaw/config/skills.allowlist.json << 'ALLOWEOF'
{
  "version": 1,
  "description": "OpenDeclawed approved skills allowlist. Add skills only after vetting.",
  "skills": []
}
ALLOWEOF
    chmod 600 /etc/openclaw/config/skills.allowlist.json
    chown openclaw:openclaw /etc/openclaw/config/skills.allowlist.json
fi

# ---------------------------------------------------------------------------
# 11. Docker Compose -- 5-service sidecar stack
# ---------------------------------------------------------------------------
log "Writing OpenClaw Docker Compose configuration"
cat > /etc/openclaw/docker-compose.yml << 'COMPOSEEOF'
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
      max-size: "10m"
      max-file: "3"

services:
  # -------------------------------------------------------------------------
  # egress-firewall: Maintains DOCKER-USER iptables chain for per-container
  # egress control. Runs on host network with NET_ADMIN capability.
  # -------------------------------------------------------------------------
  egress-firewall:
    image: alpine:3.19
    container_name: openclaw-egress-firewall
    network_mode: host
    cap_add:
      - NET_ADMIN
      - NET_RAW
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    ipc: private
    restart: unless-stopped
    entrypoint:
      - /bin/sh
      - -c
      - |
        apk add --no-cache iptables ip6tables

        SENTINEL="openclaw-egress-managed"

        install_rules() {
          # Check sentinel to avoid redundant flushes
          if iptables -C DOCKER-USER -m comment --comment "$${SENTINEL}" -j RETURN 2>/dev/null; then
            return 0
          fi

          echo "[egress-firewall] Installing iptables rules"
          iptables -F DOCKER-USER

          # --- IPv4 DOCKER-USER chain ---

          # 1. ACCEPT established/related (responses to outbound requests)
          iptables -A DOCKER-USER -i docker+ -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

          # 2. Allow DNS to Blocky (172.27.0.53) and Docker resolver (127.0.0.11)
          iptables -A DOCKER-USER -i docker+ -d 172.27.0.53 -p udp --dport 53 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -d 172.27.0.53 -p tcp --dport 53 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -d 127.0.0.11 -p udp --dport 53 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -d 127.0.0.11 -p tcp --dport 53 -j ACCEPT

          # 3. DROP all other DNS (force containers through Blocky)
          iptables -A DOCKER-USER -i docker+ -p udp --dport 53 -j DROP
          iptables -A DOCKER-USER -i docker+ -p tcp --dport 53 -j DROP

          # 4. DoH resolver IPs: allow from Blocky egress IP, block from others
          for DOH_IP in 8.8.8.8 8.8.4.4 1.1.1.1 1.0.0.1 9.9.9.9 149.112.112.112 208.67.222.222 208.67.220.220 94.140.14.14 94.140.15.15 76.76.2.0 76.76.10.0; do
            iptables -A DOCKER-USER -i docker+ -s 172.28.0.53 -d "$${DOH_IP}" -j ACCEPT
            iptables -A DOCKER-USER -i docker+ -d "$${DOH_IP}" -j DROP
          done

          # 5. Allow inter-container on internal network (172.27.0.0/24)
          iptables -A DOCKER-USER -i docker+ -s 172.27.0.0/24 -d 172.27.0.0/24 -p tcp --dport 4000 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.27.0.0/24 -d 172.27.0.0/24 -p tcp --dport 18789 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.27.0.0/24 -d 172.27.0.0/24 -p tcp --dport 8080 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.27.0.0/24 -d 172.27.0.0/24 -p icmp -j ACCEPT

          # 6. Allow ICMP on egress network (172.28.0.0/24)
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.0/24 -d 172.28.0.0/24 -p icmp -j ACCEPT

          # 7. DROP to Docker default gateway
          iptables -A DOCKER-USER -i docker+ -d 172.17.0.1 -j DROP

          # 8. ACCEPT Docker default bridge (172.17.0.0/24)
          iptables -A DOCKER-USER -i docker+ -s 172.17.0.0/24 -d 172.17.0.0/24 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -d 172.17.0.0/24 -j ACCEPT

          # 9. ACCEPT LiteLLM (172.28.0.20) to IMDS (169.254.169.254)
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.20 -d 169.254.169.254 -j ACCEPT

          # 10. DROP OpenClaw (172.28.0.10) to link-local
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.10 -d 169.254.0.0/16 -j DROP

          # 11. DROP all to RFC1918
          iptables -A DOCKER-USER -i docker+ -d 10.0.0.0/8 -j DROP
          iptables -A DOCKER-USER -i docker+ -d 192.168.0.0/16 -j DROP
          iptables -A DOCKER-USER -i docker+ -d 172.16.0.0/12 -j DROP

          # 12. DROP link-local, multicast, reserved
          iptables -A DOCKER-USER -i docker+ -d 169.254.0.0/16 -j DROP
          iptables -A DOCKER-USER -i docker+ -d 224.0.0.0/4 -j DROP
          iptables -A DOCKER-USER -i docker+ -d 240.0.0.0/4 -j DROP

          # 13. Port-restricted egress per container
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.53 -p tcp --dport 443 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.20 -p tcp --dport 443 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.30 -p tcp --dport 443 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.10 -p tcp --dport 443 -j ACCEPT
          iptables -A DOCKER-USER -i docker+ -s 172.28.0.10 -p tcp --dport 993 -j ACCEPT

          # 14. DROP all remaining from docker+
          iptables -A DOCKER-USER -i docker+ -j DROP

          # 15. Sentinel + RETURN
          iptables -A DOCKER-USER -m comment --comment "$${SENTINEL}" -j RETURN

          # --- IPv6 DOCKER-USER chain ---
          ip6tables -F DOCKER-USER 2>/dev/null || true
          ip6tables -A DOCKER-USER -i docker+ -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
          ip6tables -A DOCKER-USER -i docker+ -p udp --dport 53 -j DROP
          ip6tables -A DOCKER-USER -i docker+ -p tcp --dport 53 -j DROP
          ip6tables -A DOCKER-USER -i docker+ -d fc00::/7 -j DROP
          ip6tables -A DOCKER-USER -i docker+ -d fe80::/10 -j DROP
          ip6tables -A DOCKER-USER -i docker+ -d ff00::/8 -j DROP
          ip6tables -A DOCKER-USER -i docker+ -j RETURN

          echo "[egress-firewall] Rules installed"
        }

        # Install rules immediately, then re-check every 60s
        install_rules
        while true; do
          sleep 60
          install_rules
        done
    healthcheck:
      test: ["CMD-SHELL", "iptables -C DOCKER-USER -d 10.0.0.0/8 -j DROP 2>/dev/null"]
      interval: 10s
      timeout: 5s
      retries: 6
      start_period: 15s
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    deploy:
      resources:
        limits:
          memory: 32m
          cpus: "0.05"

  # -------------------------------------------------------------------------
  # blocky: DNS firewall with threat/cryptomining/DoH-bypass filtering
  # -------------------------------------------------------------------------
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
    cap_add:
      - NET_BIND_SERVICE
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

  # -------------------------------------------------------------------------
  # litellm: LLM proxy routing to AWS Bedrock via instance role
  # -------------------------------------------------------------------------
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

  # -------------------------------------------------------------------------
  # searxng: Self-hosted metasearch engine for agent web search
  # -------------------------------------------------------------------------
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

  # -------------------------------------------------------------------------
  # openclaw: AI agent platform
  # -------------------------------------------------------------------------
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
COMPOSEEOF

chown -R openclaw:openclaw /etc/openclaw

# ---------------------------------------------------------------------------
# 12. Gateway token rotation (weekly cron)
# ---------------------------------------------------------------------------
log "Configuring gateway token rotation"
cat > /etc/cron.weekly/openclaw-rotate-token << 'ROTATEEOF'
#!/usr/bin/env bash
# Rotate OpenClaw gateway token weekly
set -euo pipefail
TOKEN_FILE="/etc/openclaw/config/.gateway-token"
CONFIG_FILE="/etc/openclaw/config/openclaw.json"

OLD_TOKEN=$(cat "${TOKEN_FILE}")
NEW_TOKEN=$(openssl rand -hex 32)

# Atomic replacement of token in config
sed -i "s/${OLD_TOKEN}/${NEW_TOKEN}/" "${CONFIG_FILE}"
printf '%s' "${NEW_TOKEN}" > "${TOKEN_FILE}"

# Restart OpenClaw to pick up new token
cd /etc/openclaw && docker compose restart openclaw

logger -t openclaw-rotate-token "Gateway token rotated successfully"
ROTATEEOF
chmod 0700 /etc/cron.weekly/openclaw-rotate-token

# ---------------------------------------------------------------------------
# 13. ClawSec security monitoring
# ---------------------------------------------------------------------------
log "Installing ClawSec security monitoring"

# Install Node.js (required for ClawSec)
if ! command -v node &>/dev/null; then
    dnf install -y nodejs
fi

# Install ClawSec suite for drift detection, integrity verification, and CVE monitoring
# Run as openclaw user to install into the correct home directory
su - openclaw -c 'npx clawhub@latest install clawsec-suite 2>/dev/null' || {
    log "WARN: ClawSec installation failed -- will retry on next boot"
}

# Create integrity baseline for critical config files
log "Creating integrity baseline for OpenClaw configuration"
BASELINE_DIR="/etc/openclaw/config/.integrity"
mkdir -p "${BASELINE_DIR}"
for f in \
    /etc/openclaw/config/openclaw.json \
    /etc/openclaw/docker-compose.yml \
    /etc/openclaw/config/blocky-config.yml \
    /etc/openclaw/config/litellm-config.yml \
    /etc/openclaw/config/searxng-settings.yml \
; do
    if [ -f "$f" ]; then
        sha256sum "$f" > "${BASELINE_DIR}/$(basename "$f").sha256"
    fi
done
chmod 0700 "${BASELINE_DIR}"
chown -R openclaw:openclaw "${BASELINE_DIR}"

# Integrity check cron (runs every 15 minutes)
cat > /etc/cron.d/openclaw-integrity << 'INTEGRITYEOF'
*/15 * * * * root /usr/local/bin/openclaw-integrity-check
INTEGRITYEOF

cat > /usr/local/bin/openclaw-integrity-check << 'ICHECKEOF'
#!/usr/bin/env bash
# Verify OpenClaw config file integrity against baseline
set -euo pipefail
BASELINE_DIR="/etc/openclaw/config/.integrity"
ALERT=0

for baseline in "${BASELINE_DIR}"/*.sha256; do
    [ -f "${baseline}" ] || continue
    if ! sha256sum --quiet -c "${baseline}" 2>/dev/null; then
        FILENAME=$(basename "${baseline}" .sha256)
        logger -t openclaw-integrity -p auth.crit \
            "INTEGRITY VIOLATION: ${FILENAME} has been modified outside of provisioning"
        ALERT=1
    fi
done

if [ "${ALERT}" -eq 1 ]; then
    # Log to CloudWatch via application log
    echo "[$(date -Iseconds)] SECURITY ALERT: Configuration integrity check FAILED" \
        >> /var/log/openclaw/security-alerts.log
fi
ICHECKEOF
chmod 0700 /usr/local/bin/openclaw-integrity-check

# ---------------------------------------------------------------------------
# 14. dnf-automatic -- security updates only, auto-apply
# ---------------------------------------------------------------------------
log "Configuring dnf-automatic for security updates"
dnf install -y dnf-automatic

cat > /etc/dnf/automatic.conf << 'DNFEOF'
[commands]
upgrade_type = security
apply_updates = yes
random_sleep = 360

[emitters]
emit_via = stdio

[command]
download_updates = yes
DNFEOF

systemctl enable --now dnf-automatic-install.timer

# ---------------------------------------------------------------------------
# 15. Sysctl hardening
# ---------------------------------------------------------------------------
log "Applying sysctl hardening"
cat > /etc/sysctl.d/99-openclaw-hardening.conf << 'SYSEOF'
# Docker requires ip_forward=1 for container networking.
# Do NOT set ip_forward=0 -- it breaks Docker bridge routing.
# net.ipv4.ip_forward = 1  (managed by Docker daemon)

# Enable SYN cookies to mitigate SYN flood attacks
net.ipv4.tcp_syncookies = 1

# Reject ICMP redirects (prevent MITM)
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0

# Don't send ICMP redirects
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

# Enable reverse path filtering (anti-spoofing)
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# Ignore ICMP broadcast requests
net.ipv4.icmp_echo_ignore_broadcasts = 1

# Log martian packets
net.ipv4.conf.all.log_martians = 1

# Disable source routing
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0

# TCP timestamps (mitigate TIME-WAIT assassination)
net.ipv4.tcp_timestamps = 1
SYSEOF

sysctl --system

# ---------------------------------------------------------------------------
# 16. Disable unnecessary services
# ---------------------------------------------------------------------------
log "Disabling unnecessary services"
for svc in bluetooth avahi-daemon cups; do
    if systemctl list-unit-files "${svc}.service" &>/dev/null; then
        systemctl disable --now "${svc}.service" 2>/dev/null || true
    fi
done

# ---------------------------------------------------------------------------
# 17. Install and configure auditd
# ---------------------------------------------------------------------------
log "Configuring auditd"
dnf install -y audit

cat > /etc/audit/rules.d/openclaw.rules << 'AUDITEOF'
# Watch OpenClaw configuration directory
-w /etc/openclaw -p wa -k openclaw-config

# Watch openclaw home directory
-w /home/openclaw -p wa -k openclaw-home

# Watch runtime secrets mount point
-w /run/secrets -p r -k openclaw-secrets

# Watch sensitive system files
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/sudoers -p wa -k actions
-w /etc/sudoers.d/ -p wa -k actions

# Docker daemon config
-w /etc/docker -p wa -k docker-config
-w /var/run/docker.sock -p r -k docker-socket

# Docker Compose config
-w /etc/openclaw/docker-compose.yml -p wa -k openclaw-compose
AUDITEOF

systemctl enable --now auditd
# Reload rules without restarting the service
augenrules --load 2>/dev/null || true

# ---------------------------------------------------------------------------
# 18. CIS file permissions
# ---------------------------------------------------------------------------
log "Enforcing CIS file permissions"
chmod 0644 /etc/passwd
chmod 0644 /etc/group
chmod 0600 /etc/shadow
chmod 0600 /etc/gshadow

# ---------------------------------------------------------------------------
# 19. Start OpenClaw sidecar stack
# ---------------------------------------------------------------------------
log "Starting OpenClaw sidecar stack"
cd /etc/openclaw && docker compose up -d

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

# ---------------------------------------------------------------------------
# 20. Signal completion
# ---------------------------------------------------------------------------
if command -v /opt/aws/bin/cfn-signal &>/dev/null; then
    INSTANCE_ID=$(ec2-metadata -i | cut -d' ' -f2 2>/dev/null || \
                  curl -sf http://169.254.169.254/latest/meta-data/instance-id)
    /opt/aws/bin/cfn-signal --success true \
        --region "${REGION}" \
        --stack "${REGION}" \
        --resource "Instance" 2>/dev/null || true
fi

log "OpenDeclawed instance provisioning complete"
