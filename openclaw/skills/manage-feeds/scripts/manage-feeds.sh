#!/usr/bin/env bash
# openclaw/skills/manage-feeds/scripts/manage-feeds.sh
# Manage the centralised feed config at ~/.yabby/feeds.json.
# Uses Node.js for JSON ops (always available in the openclaw gateway container).
#
# Usage:
#   manage-feeds.sh list [--category X] [--tier X]
#   manage-feeds.sh add <url> <name> <category> <tier> [poll_interval]
#   manage-feeds.sh remove <name>
#   manage-feeds.sh enable <name>
#   manage-feeds.sh disable <name>
set -euo pipefail

# Inside the container, ~/.yabby is bind-mounted at ~/.openclaw.
# On the host, it's at ~/.yabby. Try both.
if [[ -f "${HOME}/.openclaw/feeds.json" ]]; then
  FEEDS_FILE="${HOME}/.openclaw/feeds.json"
elif [[ -f "${HOME}/.yabby/feeds.json" ]]; then
  FEEDS_FILE="${HOME}/.yabby/feeds.json"
else
  FEEDS_FILE="${HOME}/.yabby/feeds.json"
fi

die() { printf "ERROR: %s\n" "$*" >&2; exit 1; }

[[ -f "$FEEDS_FILE" ]] || die "feeds.json not found at ${FEEDS_FILE}"

cmd="${1:-}"
shift || true

case "$cmd" in
  list)
    FEEDS_FILE="$FEEDS_FILE" node -e '
const fs = require("fs");
const data = JSON.parse(fs.readFileSync(process.env.FEEDS_FILE, "utf8"));
let feeds = data.feeds || [];
const args = process.argv.slice(1);
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--category" && args[i+1]) { const c = args[++i]; feeds = feeds.filter(f => f.category === c); }
  if (args[i] === "--tier" && args[i+1]) { const t = args[++i]; feeds = feeds.filter(f => f.tier === t); }
}
if (!feeds.length) { console.log("No feeds match the given filters."); process.exit(0); }
console.log("Name".padEnd(35) + "Category".padEnd(12) + "Tier".padEnd(12) + "Poll".padEnd(8) + "Enabled");
console.log("-".repeat(80));
feeds.forEach(f => {
  const status = f.enabled !== false ? "yes" : "NO";
  console.log(f.name.padEnd(35) + (f.category||"").padEnd(12) + (f.tier||"").padEnd(12) + (f.poll_interval||"").padEnd(8) + status);
});
console.log("\n" + feeds.length + " feed(s) shown.");
' -- "$@"
    ;;

  add)
    [[ $# -ge 4 ]] || die "Usage: manage-feeds.sh add <url> <name> <category> <tier> [poll_interval]"
    url="$1"; name="$2"; category="$3"; tier="$4"; poll="${5:-4h}"
    FEEDS_FILE="$FEEDS_FILE" FEED_URL="$url" FEED_NAME="$name" FEED_CAT="$category" FEED_TIER="$tier" FEED_POLL="$poll" node -e '
const fs = require("fs"), os = require("os"), path = require("path");
const {FEEDS_FILE, FEED_URL, FEED_NAME, FEED_CAT, FEED_TIER, FEED_POLL} = process.env;
const validCats = new Set(["advisory","security","tech","world"]);
const validTiers = new Set(["immediate","digest","enrichment"]);
const validPolls = new Set(["30m","4h","12h","daily"]);
if (!validCats.has(FEED_CAT)) { console.error("ERROR: category must be one of: " + [...validCats].join(", ")); process.exit(1); }
if (!validTiers.has(FEED_TIER)) { console.error("ERROR: tier must be one of: " + [...validTiers].join(", ")); process.exit(1); }
if (!validPolls.has(FEED_POLL)) { console.error("ERROR: poll_interval must be one of: " + [...validPolls].join(", ")); process.exit(1); }
const data = JSON.parse(fs.readFileSync(FEEDS_FILE, "utf8"));
if ((data.feeds||[]).some(f => f.url === FEED_URL)) { console.error("ERROR: feed with that URL already exists"); process.exit(1); }
data.feeds = data.feeds || [];
data.feeds.push({name: FEED_NAME, url: FEED_URL, category: FEED_CAT, tier: FEED_TIER, poll_interval: FEED_POLL, enabled: true});
const tmp = FEEDS_FILE + ".tmp." + process.pid;
fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
fs.renameSync(tmp, FEEDS_FILE);
console.log("Added: " + FEED_NAME + " (" + FEED_CAT + "/" + FEED_TIER + ", poll " + FEED_POLL + ")");
console.log("URL: " + FEED_URL);
console.log("Feed will auto-flow into the wiki knowledge base on the next cache cycle.");
'
    ;;

  remove)
    [[ $# -ge 1 ]] || die "Usage: manage-feeds.sh remove <name>"
    FEEDS_FILE="$FEEDS_FILE" FEED_NAME="$1" node -e '
const fs = require("fs");
const {FEEDS_FILE, FEED_NAME} = process.env;
const data = JSON.parse(fs.readFileSync(FEEDS_FILE, "utf8"));
const before = (data.feeds||[]).length;
data.feeds = (data.feeds||[]).filter(f => f.name.toLowerCase() !== FEED_NAME.toLowerCase());
if (data.feeds.length === before) { console.error("ERROR: no feed named \"" + FEED_NAME + "\" found"); process.exit(1); }
const tmp = FEEDS_FILE + ".tmp." + process.pid;
fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
fs.renameSync(tmp, FEEDS_FILE);
console.log("Removed: " + FEED_NAME);
'
    ;;

  enable|disable)
    [[ $# -ge 1 ]] || die "Usage: manage-feeds.sh ${cmd} <name>"
    target="true"; [[ "$cmd" == "disable" ]] && target="false"
    FEEDS_FILE="$FEEDS_FILE" FEED_NAME="$1" TARGET="$target" node -e '
const fs = require("fs");
const {FEEDS_FILE, FEED_NAME, TARGET} = process.env;
const targetState = TARGET === "true";
const data = JSON.parse(fs.readFileSync(FEEDS_FILE, "utf8"));
let found = false;
for (const f of (data.feeds||[])) {
  if (f.name.toLowerCase() === FEED_NAME.toLowerCase()) { f.enabled = targetState; found = true; break; }
}
if (!found) { console.error("ERROR: no feed named \"" + FEED_NAME + "\" found"); process.exit(1); }
const tmp = FEEDS_FILE + ".tmp." + process.pid;
fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n");
fs.renameSync(tmp, FEEDS_FILE);
console.log((targetState ? "Enabled" : "Disabled") + ": " + FEED_NAME);
'
    ;;

  *)
    die "Unknown command: ${cmd}. Usage: manage-feeds.sh {list|add|remove|enable|disable}"
    ;;
esac
