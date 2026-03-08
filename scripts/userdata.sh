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
mkdir -p /etc/openclaw
chown openclaw:openclaw /etc/openclaw
chmod 0750 /etc/openclaw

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
# 8. Block IMDS access from Docker containers
# ---------------------------------------------------------------------------
log "Configuring container egress firewall (DOCKER-USER chain)"
# The DOCKER-USER chain is the correct place for custom rules -- Docker
# preserves it across daemon restarts. Rules are evaluated in order.
#
# Strategy: flush and rebuild to guarantee correct ordering on every boot.
# The chain always ends with RETURN (Docker's default) so host traffic
# and non-Docker traffic is unaffected.

iptables -F DOCKER-USER

# 1. Allow established/related connections (responses to inbound ALB requests)
iptables -A DOCKER-USER -i docker+ -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# 2. Block link-local range (IMDS at 169.254.169.254, DHCP tricks)
iptables -A DOCKER-USER -i docker+ -d 169.254.0.0/16 -j DROP

# 3. Block RFC1918 private ranges (prevent lateral movement to VPC resources)
iptables -A DOCKER-USER -i docker+ -d 10.0.0.0/8 -j DROP
iptables -A DOCKER-USER -i docker+ -d 172.16.0.0/12 -j DROP
iptables -A DOCKER-USER -i docker+ -d 192.168.0.0/16 -j DROP

# 4. Drop all other outbound from Docker containers (no internet access)
iptables -A DOCKER-USER -i docker+ -j DROP

# 5. Default RETURN for non-Docker traffic
iptables -A DOCKER-USER -j RETURN

# Persist iptables rules across reboots
if command -v iptables-save &>/dev/null; then
    mkdir -p /etc/sysconfig
    iptables-save > /etc/sysconfig/iptables
fi

log "Container egress firewall configured -- all outbound blocked"

# ---------------------------------------------------------------------------
# 9. OpenClaw Docker Compose -- security-hardened
# ---------------------------------------------------------------------------
log "Writing OpenClaw security configuration"
mkdir -p /etc/openclaw/config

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
      "notes_write",
      "web_search",
      "web_browse"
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
      "skills_remove"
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

# Create empty skills allowlist (no skills permitted by default)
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

log "Writing OpenClaw Docker Compose configuration"
cat > /etc/openclaw/docker-compose.yml << 'COMPOSEEOF'
services:
  openclaw:
    # TODO: Replace with a sha256 digest once a known-good build is verified:
    #   image: ghcr.io/openclaw/openclaw@sha256:<digest>
    #   To get the digest: docker manifest inspect ghcr.io/openclaw/openclaw:v0.25-stable | jq -r '.digest'
    image: ghcr.io/openclaw/openclaw:v0.25-stable
    container_name: openclaw
    restart: unless-stopped
    read_only: true
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    tmpfs:
      - /tmp:size=256m,noexec,nosuid,nodev
      - /run:size=64m,noexec,nosuid,nodev
    ports:
      - "127.0.0.1:18789:18789"
    environment:
      - OPENCLAW_HOST=127.0.0.1
      - OPENCLAW_PORT=18789
      # Prevent AWS SDK credential discovery via IMDS
      - AWS_EC2_METADATA_DISABLED=true
      - AWS_EC2_METADATA_V1_DISABLED=true
      # Prevent any AWS SDK usage -- no credentials provided
      - AWS_DEFAULT_REGION=
      - AWS_ACCESS_KEY_ID=
      - AWS_SECRET_ACCESS_KEY=
      - AWS_SESSION_TOKEN=
    volumes:
      - openclaw-data:/data
      - /var/log/openclaw:/var/log/openclaw
      - /etc/openclaw/config/openclaw.json:/home/openclaw/.openclaw/openclaw.json:ro
      - /etc/openclaw/config/skills.allowlist.json:/home/openclaw/.openclaw/skills.allowlist.json:ro
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    networks:
      - openclaw-net
    deploy:
      resources:
        limits:
          memory: 1536m
          cpus: "1.5"

networks:
  openclaw-net:
    driver: bridge

volumes:
  openclaw-data:
COMPOSEEOF

chown -R openclaw:openclaw /etc/openclaw

# ---------------------------------------------------------------------------
# 10. Gateway token rotation (weekly cron)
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
# 11. ClawSec security monitoring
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
for f in /etc/openclaw/config/openclaw.json /etc/openclaw/docker-compose.yml; do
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
# 12. dnf-automatic -- security updates only, auto-apply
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
# 13. Sysctl hardening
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
# 14. Disable unnecessary services
# ---------------------------------------------------------------------------
log "Disabling unnecessary services"
for svc in bluetooth avahi-daemon cups; do
    if systemctl list-unit-files "${svc}.service" &>/dev/null; then
        systemctl disable --now "${svc}.service" 2>/dev/null || true
    fi
done

# ---------------------------------------------------------------------------
# 15. Install and configure auditd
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
# 16. CIS file permissions
# ---------------------------------------------------------------------------
log "Enforcing CIS file permissions"
chmod 0644 /etc/passwd
chmod 0644 /etc/group
chmod 0600 /etc/shadow
chmod 0600 /etc/gshadow

# ---------------------------------------------------------------------------
# 17. Signal completion
# ---------------------------------------------------------------------------
if command -v /opt/aws/bin/cfn-signal &>/dev/null; then
    INSTANCE_ID=$(ec2-metadata -i | cut -d' ' -f2 2>/dev/null || \
                  curl -sf http://169.254.169.254/latest/meta-data/instance-id)
    REGION=$(ec2-metadata -z | cut -d' ' -f2 | sed 's/.$//' 2>/dev/null || \
             curl -sf http://169.254.169.254/latest/meta-data/placement/region)
    /opt/aws/bin/cfn-signal --success true \
        --region "${REGION}" \
        --stack "${REGION}" \
        --resource "Instance" 2>/dev/null || true
fi

log "OpenDeclawed instance provisioning complete"
