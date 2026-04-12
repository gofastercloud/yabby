---
name: manage-feeds
description: "Add, remove, list, enable, or disable RSS feeds that power the daily blog, news digest, security wiki, and advisory alerts. All feeds auto-flow into the wiki knowledge base via the feed cache."
metadata:
  {
    "openclaw":
      {
        "emoji": "📡",
        "requires": { "bins": ["bash", "python3"] },
      },
  }
---

# Manage Feeds Skill

Add, remove, list, or toggle RSS feeds that power the daily blog,
news digest, security wiki, and advisory alerts.

All enabled feeds are periodically fetched and cached to
`~/.yabby/feed-cache/YYYY-MM-DD.json`. The wiki compiler, news
digest, and daily blog all read from this cache or directly from
the feed config. Changes take effect on the next poll cycle.

## When to Use

- "List my feeds" -- shows all feeds with their category, tier, and status
- "Add feed https://example.com/feed.xml as tech digest" -- adds a new feed
- "Remove the Economist feed" -- disables (doesn't delete) a feed
- "Enable the Economist feed" -- re-enables it
- "What security feeds do I have?" -- list filtered by category

## How

The wrapper script is at `{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh`.

```bash
# List all feeds
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh list

# List filtered by category or tier
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh list --category security
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh list --tier immediate

# Add a new feed
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh add "https://example.com/feed.xml" "Example Feed" security digest 4h

# Disable a feed (keeps it in config, sets enabled=false)
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh disable "The Economist"

# Re-enable a feed
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh enable "The Economist"

# Remove a feed entirely from the config
{baseDir}/openclaw/skills/manage-feeds/scripts/manage-feeds.sh remove "Example Feed"
```

## Security Notes

- The config file is at `~/.yabby/feeds.json` (mode 0644, not secrets).
- Feed URLs are fetched by scheduled jobs, not by this skill directly.
- This skill only modifies the JSON config file; it does not fetch any URLs.
