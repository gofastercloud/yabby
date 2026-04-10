---
name: calendar
description: "List the owner's upcoming calendar events from the local Radicale CalDAV server (which mirrors iCloud + Google + work calendars). Use when: the user asks 'what's on my calendar', 'do I have anything tomorrow', 'when's my next meeting', or when assembling a daily/weekly digest."
metadata:
  {
    "openclaw":
      {
        "emoji": "📅",
        "requires": { "bins": ["bash", "curl", "uv"] },
      },
  }
---

# Calendar Skill

Read upcoming events from Radicale (the local CalDAV server). Read-only.

## When to Use

✅ **USE this skill when:**

- "What's on my calendar today/tomorrow/this week?"
- "Am I free at 3pm?"
- "When's my next meeting?"
- Assembling a morning digest
- Cross-referencing a request against existing commitments

## When NOT to Use

❌ **DON'T use this skill when:**

- The user wants to *create* an event — there's no write tool yet, tell them
- The user wants events from a specific calendar provider (iCloud-only, work-only) — Radicale aggregates them and the script doesn't filter by source

## How

Wrapper script: `/home/node/.openclaw/agent-tools/bin/list-calendar.sh`

```bash
# Default: next 7 days
/home/node/.openclaw/agent-tools/bin/list-calendar.sh

# Custom window (next 1 day, 14 days, 30 days)
/home/node/.openclaw/agent-tools/bin/list-calendar.sh 1
/home/node/.openclaw/agent-tools/bin/list-calendar.sh 30
```

Output is one line per event:
```
2026-04-12 08:30 | Swimming - kids
2026-04-12 19:00 | Dinner with friends
```

Times are in the host's local timezone. Recurring events are expanded — the times you see are the *next* occurrences within the window, not the original DTSTART.

## Notes

- Up to 50 events are shown per query. If the user asks about a long window, mention that the list may be truncated.
- Source calendars (iCloud, Google, work) get pulled into Radicale by `vdirsyncer` on a schedule. If new events don't show up, the next sync hasn't run yet — tell the user it may take up to 15 minutes.
