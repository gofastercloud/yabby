# life-firewall — air-gapped email/calendar bridge for OpenDeclawed.
# Runs Stalwart (IMAP/SMTP/CalDAV), fetchmail (inbound email sync),
# and vdirsyncer (calendar sync). Personal account credentials stay
# isolated in this container — never exposed to the OpenClaw agent.

FROM stalwartlabs/stalwart@sha256:dcf575db2d53d9ef86d6ced8abe4ba491984659a0f8862cc6079ee7b41c3c568 AS stalwart-bin

FROM python@sha256:31c0807da611e2e377a2e9b566ad4eb038ac5a5838cbbbe6f2262259b5dc77a0

# Copy Stalwart binaries
COPY --from=stalwart-bin /usr/local/bin/stalwart /usr/local/bin/stalwart
COPY --from=stalwart-bin /usr/local/bin/stalwart-cli /usr/local/bin/stalwart-cli

# Install sync tools + supervisor + healthcheck deps
RUN apt-get update && apt-get install -y --no-install-recommends \
    fetchmail vdirsyncer supervisor curl gettext-base \
    && rm -rf /var/lib/apt/lists/*

# Non-root user (fetchmail refuses to run as root)
RUN groupadd -r lifefw && useradd -r -g lifefw -d /home/lifefw -m -s /bin/sh lifefw

# Create directories
RUN mkdir -p /opt/stalwart/data /opt/stalwart/etc \
    /home/lifefw/.vdirsyncer/status \
    /var/log/supervisor /run/fetchmail \
    && chown -R lifefw:lifefw /opt/stalwart /home/lifefw /run/fetchmail

# Copy configs and scripts
COPY entrypoint.sh /entrypoint.sh
COPY supervisord.conf /etc/supervisord.conf
COPY configs/ /etc/life-firewall/
RUN chmod +x /entrypoint.sh

USER lifefw

EXPOSE 1143 1465 8080

HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=60s \
    CMD curl -sf http://127.0.0.1:8080/healthz/live || exit 1

ENTRYPOINT ["/entrypoint.sh"]
