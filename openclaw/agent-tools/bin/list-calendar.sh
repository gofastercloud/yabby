#!/usr/bin/env bash
# list-calendar.sh — Agent-facing calendar event listing.
#
# Lists upcoming events from the local Radicale CalDAV server. Read-only.
#
# Usage:
#   list-calendar.sh [days]
#
# `days` defaults to 7 (next week). Output is one event per line:
#   YYYY-MM-DD HH:MM | summary
set -euo pipefail

DAYS="${1:-7}"
if ! [[ "$DAYS" =~ ^[0-9]+$ ]]; then
  echo "list-calendar: days must be a positive integer" >&2
  exit 1
fi

# ── Secrets ──────────────────────────────────────────────────────────────────
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$SECRETS_FILE"; set +a
fi

RADICALE_URL="${RADICALE_URL:-http://127.0.0.1:5232}"
RADICALE_USER="${RADICALE_USER:-assistant}"

if [[ -z "${RADICALE_PASSWORD:-}" ]]; then
  echo "list-calendar: RADICALE_PASSWORD not set" >&2
  exit 2
fi

# ── Discover calendars ───────────────────────────────────────────────────────
# PROPFIND Depth:1 against the user principal returns one href per calendar
# collection plus the principal itself.
DISCOVER_XML="$(curl -sS -u "${RADICALE_USER}:${RADICALE_PASSWORD}" \
  -X PROPFIND -H "Depth: 1" \
  "${RADICALE_URL}/${RADICALE_USER}/")"

CALENDARS="$(printf '%s' "$DISCOVER_XML" | python3 -c '
import sys, re
xml = sys.stdin.read()
hrefs = re.findall(r"<href>(/[^<]+)</href>", xml)
# Keep only direct children of /<user>/ that look like collections
# (trailing slash, not the user principal itself, not items)
out = []
seen = set()
for h in hrefs:
    if h.count("/") == 3 and h.endswith("/"):
        if h in seen: continue
        seen.add(h)
        out.append(h)
print("\n".join(out))')"

if [[ -z "$CALENDARS" ]]; then
  echo "list-calendar: no calendars found for user ${RADICALE_USER}" >&2
  exit 3
fi

# ── Compute time window ──────────────────────────────────────────────────────
START_TS="$(date -u +%Y%m%dT%H%M%SZ)"
END_TS="$(date -u -v+"${DAYS}"d +%Y%m%dT%H%M%SZ 2>/dev/null || date -u -d "+${DAYS} days" +%Y%m%dT%H%M%SZ)"

REPORT_BODY="<?xml version='1.0' encoding='utf-8'?>
<C:calendar-query xmlns:D='DAV:' xmlns:C='urn:ietf:params:xml:ns:caldav'>
  <D:prop><C:calendar-data/></D:prop>
  <C:filter>
    <C:comp-filter name='VCALENDAR'>
      <C:comp-filter name='VEVENT'>
        <C:time-range start='${START_TS}' end='${END_TS}'/>
      </C:comp-filter>
    </C:comp-filter>
  </C:filter>
</C:calendar-query>"

# ── Query each calendar, parse VEVENT blocks ─────────────────────────────────
# stdlib-only RRULE expansion. Handles FREQ=DAILY/WEEKLY/MONTHLY/YEARLY +
# INTERVAL/COUNT/UNTIL/BYDAY (the common iCloud/Google patterns). More exotic
# RRULE constructs (BYSETPOS, BYWEEKNO, FREQ=SECONDLY/MINUTELY/HOURLY) fall
# back to single-occurrence handling. The container ships no icalendar or
# python-dateutil so we cannot use a real iCal library here.
ALL_XML="$(while IFS= read -r cal; do
  curl -sS -u "${RADICALE_USER}:${RADICALE_PASSWORD}" \
    -X REPORT -H "Depth: 1" -H "Content-Type: application/xml" \
    --data "$REPORT_BODY" \
    "${RADICALE_URL}${cal}" 2>/dev/null
done <<< "$CALENDARS")"

ALL_OUT="$(printf '%s' "$ALL_XML" | DAYS_ARG="$DAYS" python3 -c '
import os, re, sys, html
from datetime import datetime, timedelta, timezone

days = int(os.environ.get("DAYS_ARG", "7"))
now = datetime.now(timezone.utc)
window_end = now + timedelta(days=days)

WEEKDAY = {"MO":0,"TU":1,"WE":2,"TH":3,"FR":4,"SA":5,"SU":6}

try:
    from zoneinfo import ZoneInfo
except Exception:
    ZoneInfo = None

def parse_dt(s, tzid=None):
    """Parse YYYYMMDD or YYYYMMDDTHHMMSS[Z]. Returns timezone-aware UTC.
    If tzid is given and not Z-suffixed, interpret the local time in that TZ."""
    s = s.strip()
    for fmt in ("%Y%m%dT%H%M%SZ", "%Y%m%dT%H%M%S", "%Y%m%d"):
        try:
            d = datetime.strptime(s, fmt)
            if fmt.endswith("Z") or tzid is None:
                return d.replace(tzinfo=timezone.utc)
            if ZoneInfo:
                try:
                    return d.replace(tzinfo=ZoneInfo(tzid)).astimezone(timezone.utc)
                except Exception:
                    pass
            return d.replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    return None

def parse_rrule(s):
    """Parse RRULE:FREQ=...;INTERVAL=...;... into a dict."""
    out = {}
    for kv in s.split(";"):
        if "=" in kv:
            k, v = kv.split("=", 1)
            out[k.strip().upper()] = v.strip()
    return out

def expand_rrule(start, rrule, window_start, window_end, cap=200):
    """Stdlib RRULE expansion. Handles FREQ=DAILY/WEEKLY/MONTHLY/YEARLY +
    INTERVAL/COUNT/UNTIL/BYDAY. Yields naive UTC datetimes <= cap."""
    freq = rrule.get("FREQ", "").upper()
    if freq not in ("DAILY", "WEEKLY", "MONTHLY", "YEARLY"):
        # not supported — fall back to single occurrence
        yield start
        return
    interval = int(rrule.get("INTERVAL", "1"))
    count_left = int(rrule["COUNT"]) if "COUNT" in rrule else None
    until = parse_dt(rrule["UNTIL"]) if "UNTIL" in rrule else None
    byday = rrule.get("BYDAY", "")
    by_weekdays = [WEEKDAY[d[-2:]] for d in byday.split(",") if d and d[-2:] in WEEKDAY] if byday else []

    cur = start
    n = 0
    while n < cap:
        if until and cur > until: return
        if cur > window_end: return
        if count_left is not None and count_left <= 0: return
        if cur >= window_start:
            if freq == "WEEKLY" and by_weekdays:
                # only yield if the current weekday is in BYDAY
                if cur.weekday() in by_weekdays:
                    yield cur
                    if count_left is not None: count_left -= 1
            else:
                yield cur
                if count_left is not None: count_left -= 1
        # advance
        if freq == "DAILY":
            cur = cur + timedelta(days=interval)
        elif freq == "WEEKLY":
            cur = cur + timedelta(days=1 if by_weekdays else 7*interval)
            if by_weekdays and cur.weekday() == start.weekday() and interval > 1:
                # Skip interval-1 weeks at the cycle boundary
                cur = cur + timedelta(days=7*(interval-1))
        elif freq == "MONTHLY":
            month = cur.month + interval
            year = cur.year + (month - 1) // 12
            month = ((month - 1) % 12) + 1
            try:
                cur = cur.replace(year=year, month=month)
            except ValueError:
                # day out of range for month — skip to next valid month
                cur = cur.replace(year=year, month=month, day=28)
        elif freq == "YEARLY":
            try:
                cur = cur.replace(year=cur.year + interval)
            except ValueError:
                cur = cur.replace(year=cur.year + interval, day=28)
        n += 1

xml = sys.stdin.read()
hits = []

for cal_match in re.finditer(r"BEGIN:VCALENDAR(.*?)END:VCALENDAR", xml, re.DOTALL):
    cal_text = cal_match.group(1)
    # XML-escaped > / < / & inside <calendar-data> — undo
    cal_text = html.unescape(cal_text)
    for ev_match in re.finditer(r"BEGIN:VEVENT(.*?)END:VEVENT", cal_text, re.DOTALL):
        ev = ev_match.group(1)
        # unfold continuation lines (RFC 5545: a line starting with space is a
        # continuation of the previous line)
        ev = re.sub(r"\r?\n[ \t]", "", ev)
        sm = re.search(r"^SUMMARY:(.*)$", ev, re.MULTILINE)
        if not sm: continue
        summary = sm.group(1).strip().replace("\\n", " ").replace("\\,", ",")
        ds = re.search(r"^DTSTART(;[^:]*)?:(\S+)", ev, re.MULTILINE)
        if not ds: continue
        params = ds.group(1) or ""
        tzid_match = re.search(r"TZID=([^;:]+)", params)
        tzid = tzid_match.group(1) if tzid_match else None
        start = parse_dt(ds.group(2), tzid=tzid)
        if not start: continue
        rr = re.search(r"^RRULE:(.+)$", ev, re.MULTILINE)
        if rr:
            for occ in expand_rrule(start, parse_rrule(rr.group(1)), now, window_end):
                hits.append((occ, summary))
        else:
            if now <= start <= window_end:
                hits.append((start, summary))

# de-dup
seen = set(); uniq = []
for dt, s in sorted(hits, key=lambda x: x[0]):
    key = (dt.isoformat(timespec="minutes"), s)
    if key in seen: continue
    seen.add(key)
    uniq.append((dt, s))

for dt, summary in uniq[:50]:
    print(dt.astimezone().strftime("%Y-%m-%d %H:%M") + " | " + summary)
')"

if [[ -z "$ALL_OUT" ]]; then
  echo "(no events in the next ${DAYS} day(s))"
else
  printf '%s\n' "$ALL_OUT"
fi
