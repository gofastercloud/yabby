#!/bin/sh
# vdirsyncer-cron.sh — run vdirsyncer sync every 10 minutes.
# Managed by supervisord; runs as lifefw.
# Exists as a separate script to avoid multi-line command= quoting issues in
# supervisord.conf (supervisord's ini parser doesn't handle multi-line values).

set -eu

log() { printf '[vdirsyncer-cron] %s %s\n' "$(date '+%H:%M:%S')" "$*"; }

VDIRSYNCER_CONFIG="/data/vdirsyncer.conf"
ICAL_FLAG="/data/.ical-configured"
INTERVAL=600  # seconds between syncs

# Initial delay: give Stalwart time to accept CalDAV connections after supervisord
# starts both programs simultaneously. Stalwart has priority=10 but still needs
# a few seconds to bind ports and initialise RocksDB.
log "Waiting 30s for Stalwart to be ready..."
sleep 30

while true; do
    # Check whether any iCal feeds were configured at startup.
    ICAL_COUNT=0
    if [ -f "$ICAL_FLAG" ]; then
        ICAL_COUNT=$(cat "$ICAL_FLAG")
    fi

    if [ "$ICAL_COUNT" -gt 0 ]; then
        log "Syncing $ICAL_COUNT iCal feed(s)..."
        if vdirsyncer --config "$VDIRSYNCER_CONFIG" sync 2>&1; then
            log "Sync complete"
        else
            log "Sync failed (will retry in ${INTERVAL}s)"
        fi
    else
        # No feeds configured — idle silently. Log once every ~hour (6 cycles)
        # so the container logs aren't completely empty but aren't noisy either.
        : # no-op; supervisord will restart the loop if it crashes
    fi

    sleep "$INTERVAL"
done
