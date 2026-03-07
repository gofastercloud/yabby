#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# OpenDeclawed EC2 UserData -- Amazon Linux 2023
#
# Idempotent: safe to re-run on an already-provisioned instance.
# ---------------------------------------------------------------------------
set -euo pipefail

LOG_TAG="[openclaw-userdata]"
log() { echo "${LOG_TAG} $(date '+%Y-%m-%dT%H:%M:%S%z') $*"; }

log "Starting OpenDeclawed instance provisioning"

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
COMPOSE_PLUGIN="/usr/local/lib/docker/cli-plugins/docker-compose"
if [ ! -x "${COMPOSE_PLUGIN}" ]; then
    log "Installing Docker Compose v2 plugin"
    mkdir -p /usr/local/lib/docker/cli-plugins
    curl -SL \
        "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64" \
        -o "${COMPOSE_PLUGIN}"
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
# 7. dnf-automatic -- security updates only, auto-apply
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
# 8. Sysctl hardening
# ---------------------------------------------------------------------------
log "Applying sysctl hardening"
cat > /etc/sysctl.d/99-openclaw-hardening.conf << 'SYSEOF'
# Disable IP forwarding -- not a router
net.ipv4.ip_forward = 0

# Enable SYN cookies to mitigate SYN flood attacks
net.ipv4.tcp_syncookies = 1

# Reject ICMP redirects (prevent MITM)
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0

# Enable reverse path filtering (anti-spoofing)
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# Ignore ICMP broadcast requests
net.ipv4.icmp_echo_ignore_broadcasts = 1

# Log martian packets
net.ipv4.conf.all.log_martians = 1
SYSEOF

sysctl --system

# ---------------------------------------------------------------------------
# 9. Disable unnecessary services
# ---------------------------------------------------------------------------
log "Disabling unnecessary services"
for svc in bluetooth avahi-daemon cups; do
    if systemctl list-unit-files "${svc}.service" &>/dev/null; then
        systemctl disable --now "${svc}.service" 2>/dev/null || true
    fi
done

# ---------------------------------------------------------------------------
# 10. Install and configure fail2ban
# ---------------------------------------------------------------------------
log "Installing fail2ban"
dnf install -y fail2ban

cat > /etc/fail2ban/jail.local << 'F2BEOF'
[DEFAULT]
bantime  = 3600
findtime = 600
maxretry = 5

[sshd]
enabled = true
port    = ssh
logpath = /var/log/secure
backend = systemd
F2BEOF

systemctl enable --now fail2ban

# ---------------------------------------------------------------------------
# 11. Install and configure auditd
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
AUDITEOF

systemctl enable --now auditd
# Reload rules without restarting the service
augenrules --load 2>/dev/null || true

# ---------------------------------------------------------------------------
# 12. CIS file permissions
# ---------------------------------------------------------------------------
log "Enforcing CIS file permissions"
chmod 0644 /etc/passwd
chmod 0644 /etc/group
chmod 0600 /etc/shadow
chmod 0600 /etc/gshadow

# ---------------------------------------------------------------------------
# 13. Signal completion
# ---------------------------------------------------------------------------
# Attempt cfn-signal if the helper is available (installed by cfn-bootstrap).
# Otherwise log success -- CloudFormation CreationPolicy can rely on the
# status check alarm for health verification.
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
