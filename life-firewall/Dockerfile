# life-firewall — OpenDeclawed self-hosted mail + calendar bridge.
# Stalwart receives inbound SMTP on port 25 (MX → static IP → here),
# stores mail in local IMAP (143), serves CalDAV on 8080, and relays
# outbound through Resend. vdirsyncer pulls read-only iCal feeds on a cron.
#
# Multi-stage: copy Stalwart binary from the official image into a clean
# Debian base so we can add Python tooling without the image bloat of
# building from scratch. Both stages must be ARM64-compatible.

# ── Stage 1: extract Stalwart binaries ────────────────────────────────────
FROM stalwartlabs/stalwart:latest AS stalwart-bin

# ── Stage 2: runtime image ─────────────────────────────────────────────────
# python:3.12-slim-bookworm is ARM64-native and gives us pip + a minimal
# Debian base. We use uv to install vdirsyncer into a fixed virtual env.
FROM python:3.12-slim-bookworm

# Copy Stalwart binary (compiled for linux/arm64 in the official image)
COPY --from=stalwart-bin /usr/local/bin/stalwart /usr/local/bin/stalwart

# System packages:
#   supervisor     — process manager for stalwart + vdirsyncer cron
#   curl           — health-check polling in entrypoint + HEALTHCHECK
#   gettext-base   — provides envsubst for config template rendering
#   openssl        — token + password generation in entrypoint
#   ca-certificates — TLS verification for Resend relay + iCal HTTPS fetches
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        supervisor \
        curl \
        gettext-base \
        openssl \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Install uv (pinned), then use it to install vdirsyncer into an isolated venv.
# uv is faster and safer than pip for a production image.
# Version pinned — bump deliberately, not via floating ranges.
COPY --from=ghcr.io/astral-sh/uv:0.4.30 /uv /usr/local/bin/uv

RUN uv venv /opt/vdirsyncer-venv \
    && uv pip install --python /opt/vdirsyncer-venv/bin/python \
       "vdirsyncer==0.19.2" \
       "requests-oauthlib==1.3.1" \
    && ln -s /opt/vdirsyncer-venv/bin/vdirsyncer /usr/local/bin/vdirsyncer

# Non-root runtime user. UID 1000 matches typical Docker host mapping.
# Stalwart requires a writable home for some runtime state.
RUN groupadd -g 1000 lifefw \
    && useradd -u 1000 -g lifefw -d /home/lifefw -m -s /bin/sh lifefw

# Persistent data directory (mounted as Docker volume at runtime).
# /data holds: Stalwart RocksDB, admin token, owner/agent passwords,
# DKIM private key, and vdirsyncer status files.
RUN mkdir -p /data \
    && chown lifefw:lifefw /data

# Stalwart config directory (generated at startup from template)
RUN mkdir -p /etc/stalwart \
    && chown lifefw:lifefw /etc/stalwart

# Supervisor log directory (supervisor itself runs as root, programs as lifefw)
RUN mkdir -p /var/log/supervisor

# Copy configs and scripts
COPY configs/stalwart.toml.template /etc/stalwart/config.toml.template
COPY configs/vdirsyncer.conf.template /etc/life-firewall/vdirsyncer.conf.template
COPY supervisord.conf /etc/supervisor/conf.d/life-firewall.conf
COPY vdirsyncer-cron.sh /usr/local/bin/vdirsyncer-cron.sh
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh /usr/local/bin/vdirsyncer-cron.sh

# Ports:
#   25   — SMTP inbound (MX delivery from Cloudflare)
#   143  — IMAP (OpenClaw agent reads mail here)
#   587  — SMTP submission (outbound, authenticated, relays to Resend)
#   8080 — HTTP (Stalwart admin API + CalDAV endpoint)
EXPOSE 25 143 587 8080

HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=90s \
    CMD curl -sf http://127.0.0.1:8080/healthz/live || exit 1

# entrypoint runs as root to generate configs, then drops to lifefw before
# exec-ing supervisord (which then starts child processes as lifefw).
ENTRYPOINT ["/entrypoint.sh"]
