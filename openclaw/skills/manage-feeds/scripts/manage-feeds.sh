#!/usr/bin/env bash
# openclaw/skills/manage-feeds/scripts/manage-feeds.sh
# Manage the centralised feed config at ~/.yabby/feeds.json.
#
# Usage:
#   manage-feeds.sh list [--category X] [--tier X]
#   manage-feeds.sh add <url> <name> <category> <tier> [poll_interval]
#   manage-feeds.sh remove <name>
#   manage-feeds.sh enable <name>
#   manage-feeds.sh disable <name>
set -euo pipefail

FEEDS_FILE="${HOME}/.yabby/feeds.json"

die() { printf "ERROR: %s\n" "$*" >&2; exit 1; }

[[ -f "$FEEDS_FILE" ]] || die "feeds.json not found at ${FEEDS_FILE}"

cmd="${1:-}"
shift || true

case "$cmd" in
  list)
    python3 - "$FEEDS_FILE" "$@" <<'PYEOF'
import json, sys

feeds_file = sys.argv[1]
args = sys.argv[2:]

# Parse optional --category and --tier filters
category = None
tier = None
i = 0
while i < len(args):
    if args[i] == "--category" and i + 1 < len(args):
        category = args[i + 1]
        i += 2
    elif args[i] == "--tier" and i + 1 < len(args):
        tier = args[i + 1]
        i += 2
    else:
        i += 1

with open(feeds_file, "r", encoding="utf-8") as fh:
    data = json.load(fh)

feeds = data.get("feeds", [])
if category:
    feeds = [f for f in feeds if f.get("category") == category]
if tier:
    feeds = [f for f in feeds if f.get("tier") == tier]

if not feeds:
    print("No feeds match the given filters.")
    sys.exit(0)

# Print table
print(f"{'Name':<35} {'Category':<12} {'Tier':<12} {'Poll':<8} {'Enabled'}")
print("-" * 80)
for f in feeds:
    status = "yes" if f.get("enabled", True) else "NO"
    print(f"{f['name']:<35} {f.get('category',''):<12} {f.get('tier',''):<12} {f.get('poll_interval',''):<8} {status}")
print(f"\n{len(feeds)} feed(s) shown.")
PYEOF
    ;;

  add)
    [[ $# -ge 4 ]] || die "Usage: manage-feeds.sh add <url> <name> <category> <tier> [poll_interval]"
    url="$1"; name="$2"; category="$3"; tier="$4"; poll="${5:-4h}"
    python3 - "$FEEDS_FILE" "$url" "$name" "$category" "$tier" "$poll" <<'PYEOF'
import json, sys, os, tempfile

feeds_file = sys.argv[1]
url        = sys.argv[2]
name       = sys.argv[3]
category   = sys.argv[4]
tier       = sys.argv[5]
poll       = sys.argv[6]

valid_categories = {"advisory", "security", "tech", "world"}
valid_tiers = {"immediate", "digest", "enrichment"}
valid_polls = {"30m", "4h", "12h", "daily"}

if category not in valid_categories:
    print(f"ERROR: category must be one of {valid_categories}", file=sys.stderr)
    sys.exit(1)
if tier not in valid_tiers:
    print(f"ERROR: tier must be one of {valid_tiers}", file=sys.stderr)
    sys.exit(1)
if poll not in valid_polls:
    print(f"ERROR: poll_interval must be one of {valid_polls}", file=sys.stderr)
    sys.exit(1)

with open(feeds_file, "r", encoding="utf-8") as fh:
    data = json.load(fh)

# Check for duplicate URL
for f in data.get("feeds", []):
    if f["url"] == url:
        print(f"ERROR: feed with URL {url} already exists ('{f['name']}')", file=sys.stderr)
        sys.exit(1)

new_feed = {
    "name": name,
    "url": url,
    "category": category,
    "tier": tier,
    "poll_interval": poll,
    "enabled": True,
}
data.setdefault("feeds", []).append(new_feed)

# Atomic write
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(feeds_file), suffix=".tmp")
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
os.replace(tmp, feeds_file)

print(f"Added: {name} ({category}/{tier}, poll {poll})")
print(f"URL: {url}")
print(f"Feed will auto-flow into the wiki knowledge base on the next cache cycle.")
PYEOF
    ;;

  remove)
    [[ $# -ge 1 ]] || die "Usage: manage-feeds.sh remove <name>"
    name="$1"
    python3 - "$FEEDS_FILE" "$name" <<'PYEOF'
import json, sys, os, tempfile

feeds_file = sys.argv[1]
name       = sys.argv[2]

with open(feeds_file, "r", encoding="utf-8") as fh:
    data = json.load(fh)

feeds = data.get("feeds", [])
name_lower = name.lower()
before = len(feeds)
data["feeds"] = [f for f in feeds if f["name"].lower() != name_lower]

if len(data["feeds"]) == before:
    print(f"ERROR: no feed named '{name}' found", file=sys.stderr)
    sys.exit(1)

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(feeds_file), suffix=".tmp")
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
os.replace(tmp, feeds_file)

print(f"Removed: {name}")
PYEOF
    ;;

  enable|disable)
    [[ $# -ge 1 ]] || die "Usage: manage-feeds.sh ${cmd} <name>"
    name="$1"
    target_state="true"
    [[ "$cmd" == "disable" ]] && target_state="false"
    python3 - "$FEEDS_FILE" "$name" "$target_state" <<'PYEOF'
import json, sys, os, tempfile

feeds_file   = sys.argv[1]
name         = sys.argv[2]
target_state = sys.argv[3] == "true"

with open(feeds_file, "r", encoding="utf-8") as fh:
    data = json.load(fh)

found = False
name_lower = name.lower()
for f in data.get("feeds", []):
    if f["name"].lower() == name_lower:
        f["enabled"] = target_state
        found = True
        break

if not found:
    print(f"ERROR: no feed named '{name}' found", file=sys.stderr)
    sys.exit(1)

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(feeds_file), suffix=".tmp")
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
os.replace(tmp, feeds_file)

action = "Enabled" if target_state else "Disabled"
print(f"{action}: {name}")
PYEOF
    ;;

  *)
    die "Unknown command: ${cmd}. Usage: manage-feeds.sh {list|add|remove|enable|disable}"
    ;;
esac
