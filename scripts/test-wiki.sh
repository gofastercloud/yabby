#!/usr/bin/env bash
# scripts/test-wiki.sh — End-to-end test of wiki-compile.sh.
#
# Creates a synthetic feed cache with realistic infosec articles,
# runs wiki-compile.sh, then verifies the output files are valid.
# Cleans up after itself (uses a temp wiki dir, not ~/.yabby/wiki/).
#
# Prerequisites: mlx-lm.server running on 127.0.0.1:11436 with the
# reasoning model (or whatever MLX_MODEL_ID points at) loaded.
# wiki-compile.sh calls mlx-lm directly via its OpenAI-compatible
# /v1/chat/completions endpoint — see scripts/wiki-compile.sh and
# docs/prompt-shield-architecture.md for the rationale.
#
# Usage:
#   bash scripts/test-wiki.sh
#   MLX_REASON_PORT=11436 bash scripts/test-wiki.sh
#   KEEP_OUTPUT=1 bash scripts/test-wiki.sh   # don't clean up for inspection
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

PASS=0; FAIL=0
pass()    { printf "  \033[0;32m✓\033[0m %s\n" "$*"; PASS=$((PASS+1)); }
fail()    { printf "  ${RED}✗${RESET} %s\n" "$*"; FAIL=$((FAIL+1)); }
info()    { printf "  ${BLUE}[INFO]${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"
MLX_HOST="${MLX_HOST:-127.0.0.1}"
MLX_PORT="${MLX_REASON_PORT:-${MLX_PORT:-11436}}"
MLX_BASE="http://${MLX_HOST}:${MLX_PORT}"
KEEP_OUTPUT="${KEEP_OUTPUT:-0}"

# Temp directories — isolated from real ~/.yabby
TEST_DIR="$(mktemp -d /tmp/wiki-test.XXXXXX)"
TEST_WIKI_DIR="${TEST_DIR}/wiki"
TEST_FEED_DIR="${TEST_DIR}/feed-cache"
TEST_STATE="${TEST_DIR}/processed.txt"
TEST_LOG_DIR="${TEST_DIR}/logs"

cleanup() {
  if [[ "$KEEP_OUTPUT" == "1" ]]; then
    printf "\n${YELLOW}KEEP_OUTPUT=1 — test output preserved at: ${TEST_DIR}${RESET}\n"
  else
    rm -rf "$TEST_DIR"
  fi
}
trap cleanup EXIT

printf "\n${BOLD}=== wiki-compile.sh Tests — $(date '+%Y-%m-%d %H:%M:%S') ===${RESET}\n"
printf "  Test dir: %s\n" "$TEST_DIR"

# ── Prerequisites ─────────────────────────────────────────────────────────────
section "Prerequisites"

if ! curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
  printf "${RED}mlx-lm.server not responding at ${MLX_BASE} — start it first.${RESET}\n"
  printf "${RED}Try: launchctl kickstart -k gui/\$(id -u)/com.yabby.mlx-reason${RESET}\n"
  exit 1
fi
pass "mlx-lm.server responding"

if ! curl -sf "${MLX_BASE}/v1/models" | python3 -c "
import json,sys
d=json.load(sys.stdin)
ids=[m.get('id','') for m in d.get('data',[])]
# mlx-lm only loads one model at a time; just verify the list is non-empty.
exit(0 if ids else 1)
" 2>/dev/null; then
  printf "${RED}mlx-lm has no model loaded — check the server's --model flag${RESET}\n"
  exit 1
fi
pass "mlx-lm model loaded"

# ── Create synthetic feed cache ───────────────────────────────────────────────
section "Synthetic Feed Cache"

mkdir -p "$TEST_FEED_DIR" "$TEST_WIKI_DIR" "$TEST_LOG_DIR"
touch "$TEST_STATE"

TODAY="$(date +%Y-%m-%d)"
YESTERDAY="$(date -v-1d +%Y-%m-%d 2>/dev/null || date -d 'yesterday' +%Y-%m-%d)"

# Create realistic infosec articles for today and yesterday
python3 - "$TEST_FEED_DIR" "$TODAY" "$YESTERDAY" <<'PYEOF'
import json, sys, os

feed_dir, today, yesterday = sys.argv[1:]

today_articles = [
    {
        "source": "Krebs on Security",
        "title": "CVE-2026-31337: Critical RCE in OpenSSH 9.x Allows Unauthenticated Remote Code Execution",
        "url": "https://krebsonsecurity.com/2026/04/cve-2026-31337-critical-rce-openssh",
        "published": today
    },
    {
        "source": "BleepingComputer",
        "title": "Salt Typhoon APT Expands Campaign Against Telco Infrastructure with New C2 Framework",
        "url": "https://www.bleepingcomputer.com/news/security/salt-typhoon-telco-2026",
        "published": today
    },
    {
        "source": "The Hacker News",
        "title": "LockBit 4.0 Ransomware-as-a-Service Recruits New Affiliates Following Law Enforcement Takedown",
        "url": "https://thehackernews.com/2026/04/lockbit-40-ransomware-affiliates",
        "published": today
    },
    {
        "source": "CISA",
        "title": "CISA Adds CVE-2026-31337 to Known Exploited Vulnerabilities Catalog",
        "url": "https://www.cisa.gov/known-exploited-vulnerabilities-catalog/cve-2026-31337",
        "published": today
    },
    {
        "source": "Risky Business",
        "title": "Supply Chain Attack Compromises Popular npm Package 'axios' via Maintainer Account Takeover",
        "url": "https://risky.biz/news/supply-chain-axios-2026",
        "published": today
    },
]

yesterday_articles = [
    {
        "source": "Schneier on Security",
        "title": "Prompt Injection Attacks Against AI Agents: A Taxonomy and Defence Framework",
        "url": "https://www.schneier.com/blog/archives/2026/04/prompt-injection-ai-agents.html",
        "published": yesterday
    },
    {
        "source": "ArsTechnica",
        "title": "Researchers Demonstrate New Technique to Bypass macOS Gatekeeper via Zero-Day",
        "url": "https://arstechnica.com/security/2026/04/macos-gatekeeper-bypass-zero-day",
        "published": yesterday
    },
]

for fname, articles in [(f"{today}.json", today_articles), (f"{yesterday}.json", yesterday_articles)]:
    with open(os.path.join(feed_dir, fname), "w") as f:
        json.dump(articles, f, indent=2)

print(f"Created {len(today_articles)} today / {len(yesterday_articles)} yesterday articles")
PYEOF

pass "Synthetic feed cache created (7 articles)"

# ── Patch wiki-compile.sh to use test dirs ────────────────────────────────────
# We override the environment variables that wiki-compile.sh reads so it
# writes to our temp dir instead of ~/.yabby/
section "Running wiki-compile.sh"

info "This will call mlx-lm with the reasoning model — expect 30-120s..."

# Override paths via env vars that wiki-compile.sh reads
WIKI_DIR="$TEST_WIKI_DIR" \
FEED_CACHE_DIR="$TEST_FEED_DIR" \
STATE_FILE="$TEST_STATE" \
LOG_DIR="$TEST_LOG_DIR" \
MLX_PORT="$MLX_PORT" \
  bash "${SCRIPT_DIR}/wiki-compile.sh" compile 2>&1

COMPILE_RC=$?

if [[ $COMPILE_RC -eq 0 ]]; then
  pass "wiki-compile.sh exited 0"
else
  fail "wiki-compile.sh exited ${COMPILE_RC}"
fi

# ── Verify output ─────────────────────────────────────────────────────────────
section "Output Verification"

# Count wiki pages written
PAGE_COUNT="$(find "$TEST_WIKI_DIR" -name '*.md' ! -name 'INDEX.md' ! -name 'LINT-*.md' 2>/dev/null | wc -l | tr -d ' ')"

if [[ "$PAGE_COUNT" -gt 0 ]]; then
  pass "Wiki pages created: ${PAGE_COUNT}"
else
  fail "No wiki pages created — model may not have produced valid structured output"
fi

# Check category directories
for cat in threats vulnerabilities actors concepts; do
  if find "${TEST_WIKI_DIR}/${cat}" -name '*.md' -maxdepth 1 2>/dev/null | grep -q .; then
    COUNT="$(find "${TEST_WIKI_DIR}/${cat}" -name '*.md' -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
    pass "Category '${cat}': ${COUNT} page(s)"
  fi
done

# Check INDEX.md was created
if [[ -f "${TEST_WIKI_DIR}/INDEX.md" ]]; then
  pass "INDEX.md created"

  # Verify INDEX.md has required structure
  if grep -q "^# yabby Security Wiki" "${TEST_WIKI_DIR}/INDEX.md"; then
    pass "INDEX.md has correct header"
  else
    fail "INDEX.md missing expected header"
  fi

  if grep -q "Last compiled:" "${TEST_WIKI_DIR}/INDEX.md"; then
    pass "INDEX.md has Last compiled timestamp"
  else
    fail "INDEX.md missing Last compiled timestamp"
  fi
else
  fail "INDEX.md not created"
fi

# Validate a wiki page has correct structure
FIRST_PAGE="$(find "$TEST_WIKI_DIR" -name '*.md' ! -name 'INDEX.md' ! -name 'LINT-*.md' | head -1)"
if [[ -n "$FIRST_PAGE" ]]; then
  info "Validating: $(basename "$FIRST_PAGE")"

  if grep -q "^# " "$FIRST_PAGE"; then
    pass "Page has H1 title"
  else
    fail "Page missing H1 title"
  fi

  if grep -q "Last updated:" "$FIRST_PAGE"; then
    pass "Page has Last updated field"
  else
    fail "Page missing Last updated field"
  fi

  if grep -q "^## Summary" "$FIRST_PAGE"; then
    pass "Page has Summary section"
  else
    fail "Page missing Summary section"
  fi

  # Check for path traversal attempts in any output file
  for f in $(find "$TEST_WIKI_DIR" -name '*.md'); do
    rel="$(realpath --relative-to="$TEST_WIKI_DIR" "$f" 2>/dev/null || echo "$f")"
    if echo "$rel" | grep -q "\.\."; then
      fail "Path traversal detected in output: ${rel}"
    fi
  done
  pass "No path traversal in output filenames"
fi

# Check state file was updated
STATE_LINES="$(wc -l < "$TEST_STATE" | tr -d ' ')"
if [[ "$STATE_LINES" -gt 0 ]]; then
  pass "State file updated: ${STATE_LINES} URLs marked as processed"
else
  fail "State file empty — articles not marked as processed"
fi

# ── Print sample output ───────────────────────────────────────────────────────
if [[ "$PAGE_COUNT" -gt 0 ]]; then
  printf "\n${BOLD}Sample wiki page (first 30 lines):${RESET}\n"
  head -30 "$FIRST_PAGE" | sed 's/^/  /'
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n${BOLD}=== Summary ===${RESET}\n"
TOTAL=$((PASS + FAIL))
printf "  ${GREEN}✓${RESET} Pass: ${PASS}/${TOTAL}\n"
[[ $FAIL -gt 0 ]] && printf "  ${RED}✗${RESET} Fail: ${FAIL}/${TOTAL}\n"
printf "\n"

if [[ $FAIL -eq 0 ]]; then
  printf "${GREEN}${BOLD}wiki-compile.sh working correctly.${RESET}\n"
  printf "Pages: %s | Test dir: %s\n\n" "$PAGE_COUNT" "$TEST_DIR"
fi

[[ $FAIL -eq 0 ]]
