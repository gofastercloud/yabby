#!/usr/bin/env bash
# scripts/wiki-compile.sh — Weekly LLM knowledge base compilation.
#
# Implements Karpathy's "LLM Knowledge Base" pattern for infosec:
#   feed-cache/ (raw) → mlx-vlm.server 26B (librarian) → ~/.opendeclawed/wiki/*.md
#
# Architecture note: this script calls mlx-vlm DIRECTLY via its OpenAI-compat
# /v1/chat/completions endpoint (not via the OpenClaw gateway).
# Reason: wiki writing happens in a scheduled context where:
#   a) The OpenClaw non-main session sandbox has readOnly:true (can't write files)
#   b) We need larger context/predict budgets than the agent's normal turn config
#   c) This is a batch job, not a user interaction — no need for Telegram/session overhead
#
# The agent reads the resulting wiki via the existing :ro config mount.
# wiki-compile.sh writes; the agent reads. Clean separation.
#
# Modes:
#   compile (default) — process new articles, create/update wiki pages
#   lint              — monthly consistency pass on existing wiki
#
# Runs: Sunday 04:00 via launchd (com.opendeclawed.wiki-compile)
# Lint: automatically runs on the first Sunday of each month.
#
# Output: ~/.opendeclawed/wiki/
#   threats/          — attack campaigns, malware families, TTPs
#   vulnerabilities/  — notable CVEs, zero-days
#   actors/           — threat actor profiles
#   concepts/         — technical concepts (prompt injection, RaaS, etc.)
#   context/          — your stack, your exposure surface, your interests
#   INDEX.md          — auto-maintained master index
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }
warn() { printf "${YELLOW}[WARN]${RESET}  %s\n" "$*"; }
die()  { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"
MODE="${1:-compile}"

# ── Directories ───────────────────────────────────────────────────────────────
# Allow env var overrides so test-wiki.sh can use temp dirs without touching
# the real ~/.opendeclawed/ state.
WIKI_DIR="${WIKI_DIR:-${HOME}/.opendeclawed/wiki}"
FEED_CACHE_DIR="${FEED_CACHE_DIR:-${HOME}/.opendeclawed/feed-cache}"
STATE_FILE="${STATE_FILE:-${HOME}/.opendeclawed/wiki-processed-articles.txt}"
LOG_DIR="${LOG_DIR:-${HOME}/Library/Logs/opendeclawed}"
LOG_FILE="${LOG_DIR}/wiki-compile.log"

mkdir -p "$WIKI_DIR"/{threats,vulnerabilities,actors,concepts,context}
mkdir -p "$LOG_DIR"
touch "$STATE_FILE"

# Rotate log if >5MB
if [[ -f "$LOG_FILE" ]] && [[ "$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 5242880 ]]; then
  mv "$LOG_FILE" "${LOG_FILE}.1"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

printf "\n${BOLD}=== Wiki Compile — $(date '+%Y-%m-%d %H:%M:%S %Z') [mode: ${MODE}] ===${RESET}\n"

# ── Pre-flight ────────────────────────────────────────────────────────────────
# Load MLX_* overrides from ~/.opendeclawed/secrets.env if present. secrets.env
# is the canonical env file in this repo (stop/news-digest/rss-summarize all
# read it with the same pattern). Permissions are enforced to 600 by the wizard.
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  PERMS="$(stat -f '%OLp' "$SECRETS_FILE" 2>/dev/null || stat -c '%a' "$SECRETS_FILE" 2>/dev/null)"
  if [[ "$PERMS" == "600" ]]; then
    set -a; source "$SECRETS_FILE"; set +a
  else
    warn "Secrets file permissions are ${PERMS}, expected 600 — not sourcing"
  fi
fi

MLX_MODEL_ID="${MLX_MODEL_ID:-mlx-community/gemma-4-26b-a4b-it-4bit}"
MLX_HOST="${MLX_HOST:-127.0.0.1}"
MLX_PORT="${MLX_PORT:-11435}"
MLX_BASE="http://${MLX_HOST}:${MLX_PORT}"

if ! curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
  die "mlx-vlm not running at ${MLX_BASE} — aborting"
fi
ok "mlx-vlm available at ${MLX_BASE}"

# Determine if this is a lint week (first Sunday of month = day 1-7)
TODAY_DAY="$(date +%d)"
IS_LINT_WEEK=false
if [[ "$TODAY_DAY" -le 7 ]]; then
  IS_LINT_WEEK=true
  info "First Sunday of month — lint pass will run after compile"
fi

# ── Build context from feed cache ─────────────────────────────────────────────
info "Extracting articles from feed cache (last 7 days)..."

CONTEXT_FILE="$(mktemp /tmp/wiki-context.XXXXXX.txt)"
trap 'rm -f "$CONTEXT_FILE" /tmp/wiki-response.*.txt /tmp/wiki-prompt.*.txt /tmp/wiki-lint.*.txt /tmp/wiki-req.*.json' EXIT

python3 - "$FEED_CACHE_DIR" "$STATE_FILE" "$WIKI_DIR" > "$CONTEXT_FILE" <<'PYEOF'
import sys, os, json, datetime, re

feed_cache_dir = sys.argv[1]
state_file     = sys.argv[2]
wiki_dir       = sys.argv[3]

# Load already-processed article URLs
with open(state_file, "r", encoding="utf-8") as fh:
    processed = set(line.strip() for line in fh if line.strip())

# Collect last 7 days of feed cache
today = datetime.date.today()
raw_articles = []
for i in range(7):
    d = today - datetime.timedelta(days=i)
    path = os.path.join(feed_cache_dir, f"{d}.json")
    if not os.path.exists(path):
        continue
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        for art in data:
            url = art.get("url", "")
            if url and url not in processed:
                raw_articles.append({
                    "source": art.get("source", ""),
                    "title":  art.get("title", ""),
                    "url":    url,
                    "date":   art.get("published", str(d)),
                })
    except Exception as e:
        print(f"WARN: could not read {path}: {e}", file=sys.stderr)

# Deduplicate by URL, preserve insertion order
seen_urls = set()
articles = []
for a in raw_articles:
    if a["url"] not in seen_urls:
        seen_urls.add(a["url"])
        articles.append(a)

# Score articles for wiki-worthiness:
#   CVE mention → high
#   Known threat actor / APT pattern → high
#   Vulnerability / exploit keywords → medium
#   General news → low
CVE_RE = re.compile(r'CVE-\d{4}-\d+', re.IGNORECASE)
APT_RE = re.compile(
    r'\b(APT\d+|Lazarus|Sandworm|Cozy Bear|Fancy Bear|Salt Typhoon|Volt Typhoon|'
    r'Scattered Spider|BlackCat|LockBit|Cl0p|REvil|DarkSide|Hive|ALPHV|Play|'
    r'Black Basta|Rhysida|Akira|Qilin)\b',
    re.IGNORECASE,
)
VULN_RE = re.compile(
    r'\b(zero.?day|RCE|remote code exec|arbitrary code|exploit|PoC|proof.of.concept|'
    r'critical vuln|auth bypass|privilege escal|supply chain)\b',
    re.IGNORECASE,
)

def score(article):
    t = article["title"]
    s = 0
    if CVE_RE.search(t):    s += 3
    if APT_RE.search(t):    s += 3
    if VULN_RE.search(t):   s += 2
    return s

articles.sort(key=score, reverse=True)

# Cap at 30 articles (context budget)
top_articles = articles[:30]

# Extract CVEs and actor names from titles
all_titles = " ".join(a["title"] for a in top_articles)
cves   = sorted(set(CVE_RE.findall(all_titles)))
actors = sorted(set(APT_RE.findall(all_titles)))

# List existing wiki pages (so agent doesn't duplicate)
existing_pages = []
for root, dirs, files in os.walk(wiki_dir):
    dirs.sort()
    for fname in sorted(files):
        if fname.endswith(".md") and fname != "INDEX.md":
            rel = os.path.relpath(os.path.join(root, fname), wiki_dir)
            existing_pages.append(rel)

# Output for bash to consume
print(f"NEW_ARTICLE_COUNT={len(top_articles)}")
print(f"TOTAL_UNPROCESSED={len(articles)}")
print(f"CVES_MENTIONED={','.join(cves) if cves else 'none'}")
print(f"ACTORS_MENTIONED={','.join(actors) if actors else 'none'}")
print(f"EXISTING_PAGE_COUNT={len(existing_pages)}")
print("---ARTICLES---")
for a in top_articles:
    print(f"[{a['source']}] {a['title']} | {a['url']}")
print("---EXISTING_PAGES---")
for p in existing_pages:
    print(p)
print("---URLS_TO_MARK---")
for a in articles:  # All unprocessed (not just top 30) — mark all as seen
    print(a["url"])
PYEOF

# Parse output
NEW_ARTICLE_COUNT="$(grep '^NEW_ARTICLE_COUNT=' "$CONTEXT_FILE" | cut -d= -f2)"
TOTAL_UNPROCESSED="$(grep '^TOTAL_UNPROCESSED=' "$CONTEXT_FILE" | cut -d= -f2)"
CVES_MENTIONED="$(grep '^CVES_MENTIONED=' "$CONTEXT_FILE" | cut -d= -f2)"
ACTORS_MENTIONED="$(grep '^ACTORS_MENTIONED=' "$CONTEXT_FILE" | cut -d= -f2)"
EXISTING_PAGE_COUNT="$(grep '^EXISTING_PAGE_COUNT=' "$CONTEXT_FILE" | cut -d= -f2)"

ARTICLES_BLOCK="$(awk '/^---ARTICLES---/{p=1;next}/^---EXISTING_PAGES---/{p=0}p' "$CONTEXT_FILE")"
EXISTING_PAGES_BLOCK="$(awk '/^---EXISTING_PAGES---/{p=1;next}/^---URLS_TO_MARK---/{p=0}p' "$CONTEXT_FILE")"
URLS_TO_MARK="$(awk '/^---URLS_TO_MARK---/{p=1;next}p' "$CONTEXT_FILE")"

info "Articles: ${NEW_ARTICLE_COUNT} new (${TOTAL_UNPROCESSED} total unprocessed) | CVEs: ${CVES_MENTIONED} | Actors: ${ACTORS_MENTIONED}"
info "Existing wiki pages: ${EXISTING_PAGE_COUNT}"

if [[ "$NEW_ARTICLE_COUNT" -eq 0 ]]; then
  ok "No new articles to process — wiki is up to date"
  if [[ "$IS_LINT_WEEK" == "true" && "$EXISTING_PAGE_COUNT" -gt 0 ]]; then
    info "Proceeding to lint pass (no new articles but lint week)"
  else
    exit 0
  fi
fi

# ── Build Ollama prompt ────────────────────────────────────────────────────────
PROMPT_FILE="$(mktemp /tmp/wiki-prompt.XXXXXX.txt)"
TODAY_ISO="$(date +%Y-%m-%d)"

cat > "$PROMPT_FILE" <<PROMPT
You are a knowledge base compiler for an infosec practitioner. Your job is to process a list of recent security articles and produce wiki page entries for the most significant items.

EXISTING WIKI PAGES (do not duplicate these unless adding significant new information):
${EXISTING_PAGES_BLOCK:-none}

RECENT ARTICLES (last 7 days, scored by significance):
${ARTICLES_BLOCK}

TASK:
Select the 4-6 most wiki-worthy items from the article list. Prefer:
- Novel CVEs with active exploitation or significant CVSS score
- New or updated threat actor activity
- Major incidents or breaches
- Important new concepts or TTPs not already in the existing pages

For each selected item, produce a wiki page using EXACTLY this format:

<<<WIKI_PAGE: category/filename.md>>>
# Page Title

> *Category: threats|vulnerabilities|actors|concepts*
> *Last updated: ${TODAY_ISO}*
> *Status: Active|Emerging|Patched|Historical*

## Summary
[2-3 sentences. What is this? Why does it matter now?]

## Key Details
- [specific, factual bullet points — CVSS score, affected versions, TTPs, IOCs, etc.]

## Related
- [filename-in-same-wiki](../category/page.md) — brief note (omit if wiki is empty)

## Sources
- [Article title](URL) — date
<<<END_PAGE>>>

After all pages, output index entries in EXACTLY this format:

<<<INDEX_ENTRIES>>>
category/filename.md | Page Title — one-line description for the index
<<<END_INDEX>>>

Rules:
- Filenames: lowercase-kebab-case.md. CVEs: vulnerabilities/CVE-2026-12345.md
- Be specific and factual. No filler, no vague summaries.
- If a significant CVE or actor is NOT in the article list but you know about it from the list context, skip it — only cover what the articles reference.
- Omit the Related section if the existing wiki is empty.
- Write only in the structured format above. No preamble, no commentary outside the page blocks.
PROMPT

info "Prompt built ($(wc -c < "$PROMPT_FILE") bytes)"

# ── Prompt injection guard ─────────────────────────────────────────────────
# Stopgap until v0.6.0 opendeclawed-prompt-proxy ships network-level
# enforcement. Screens the prompt (which includes feed-cache content)
# before handing to mlx-vlm. Mirrors the pattern from rss-summarize.sh.
# Fail-open on model unavailable; v0.6.0 will make this unbypassable.
GUARD_SCRIPT="${OPENDECLAWED_DIR}/scripts/guard.py"
if [[ -f "$GUARD_SCRIPT" ]]; then
  GUARD_RC=0
  uv run python "$GUARD_SCRIPT" --source "wiki-compile feed-cache content" \
    < "$PROMPT_FILE" || GUARD_RC=$?
  case "$GUARD_RC" in
    0) ok "Wiki prompt content passed injection guard" ;;
    1) die "Prompt injection detected in wiki-compile source content — aborting" ;;
    2) warn "guard.py unavailable — proceeding without screening (v0.6.0 proxy will make this impossible)" ;;
  esac
fi

# ── Call mlx-vlm directly ─────────────────────────────────────────────────────
info "Calling mlx-vlm (${MLX_MODEL_ID}) for wiki compilation..."
RESPONSE_FILE="$(mktemp /tmp/wiki-response.XXXXXX.txt)"

# mlx-vlm exposes an OpenAI-compat /v1/chat/completions endpoint. We build
# the request body with jq so the prompt (which contains $-expansions,
# backticks, braces, and arbitrary article titles) can never be interpreted
# by the shell or split arguments.
#
# Budget notes:
#   max_tokens 8192 — Gemma 4 may consume ~500-1500 tokens in internal
#     reasoning before emitting the structured page blocks. 8192 leaves
#     ~6000-7500 tokens of real output, enough for 6-8 wiki pages.
#   temperature 0.3 — lower for structured, deterministic output.
#   top_p 0.9     — mild nucleus sampling.
REQ_BODY_FILE="$(mktemp /tmp/wiki-req.XXXXXX.json)"

jq -n \
  --arg m "$MLX_MODEL_ID" \
  --rawfile p "$PROMPT_FILE" \
  '{
    model: $m,
    messages: [{role:"user", content:$p}],
    stream: false,
    max_tokens: 8192,
    temperature: 0.3,
    top_p: 0.9
  }' > "$REQ_BODY_FILE"

HTTP_CODE="$(curl -sf --max-time 600 \
  -w "%{http_code}" \
  -o "$RESPONSE_FILE" \
  -X POST "${MLX_BASE}/v1/chat/completions" \
  -H "Content-Type: application/json" \
  --data-binary "@${REQ_BODY_FILE}" || echo "000")"

if [[ "$HTTP_CODE" != "200" ]]; then
  warn "mlx-vlm returned HTTP ${HTTP_CODE} — check if model is loaded"
  cat "$RESPONSE_FILE" >&2 || true
  exit 1
fi

# Extract the response text from the OpenAI-compat JSON envelope:
#   {"choices":[{"message":{"content":"..."}}], "usage":{"completion_tokens":N,...}}
RESPONSE_TEXT="$(jq -r '.choices[0].message.content // ""' "$RESPONSE_FILE" 2>/dev/null || true)"

if [[ -z "$RESPONSE_TEXT" ]]; then
  die "Empty response from mlx-vlm"
fi

RESPONSE_TOKENS="$(jq -r '.usage.completion_tokens // "?"' "$RESPONSE_FILE" 2>/dev/null || echo "?")"

ok "mlx-vlm response received (${RESPONSE_TOKENS} tokens)"

# ── Parse response and write wiki pages ───────────────────────────────────────
info "Writing wiki pages..."

PAGES_WRITTEN=0
# NOTE: pass RESPONSE_FILE (JSON) instead of RESPONSE_TEXT (bare content).
# Bash evaluates `$(...)` inside double-quoted "$RESPONSE_TEXT" when passing
# it as a command-line argument, which breaks on Gemma output containing
# shell-looking syntax. Reading from the file avoids the issue AND ARG_MAX.
PAGES_WRITTEN="$(python3 - "$RESPONSE_FILE" "$WIKI_DIR" "$TODAY_ISO" <<'PYEOF'
import sys, os, re, json

response_file = sys.argv[1]
wiki_dir  = sys.argv[2]
today_iso = sys.argv[3]

# Extract the response from the mlx-vlm OpenAI-compat JSON envelope:
#   {"choices":[{"message":{"content":"..."}}], ...}
response = ""
try:
    with open(response_file, "r", encoding="utf-8") as fh:
        d = json.load(fh)
    choices = d.get("choices") or []
    if choices:
        response = (choices[0].get("message") or {}).get("content", "") or ""
except Exception as e:
    print(f"WARN: could not parse mlx-vlm response: {e}", file=sys.stderr)

# Parse <<<WIKI_PAGE: path>>> ... <<<END_PAGE>>> blocks
page_re = re.compile(
    r'<<<WIKI_PAGE:\s*([^\n>]+?)>>>\n(.*?)<<<END_PAGE>>>',
    re.DOTALL,
)

# Parse <<<INDEX_ENTRIES>>> ... <<<END_INDEX>>> block
index_re = re.compile(
    r'<<<INDEX_ENTRIES>>>\n(.*?)<<<END_INDEX>>>',
    re.DOTALL,
)

pages_written = 0

for match in page_re.finditer(response):
    rel_path = match.group(1).strip()
    content  = match.group(2).strip()

    # Validate path: must be category/name.md, no traversal
    parts = rel_path.split("/")
    if len(parts) != 2:
        print(f"  SKIP invalid path: {rel_path}", file=sys.stderr)
        continue
    category, fname = parts
    if not fname.endswith(".md") or ".." in rel_path or "/" in fname.replace(".md", ""):
        print(f"  SKIP unsafe path: {rel_path}", file=sys.stderr)
        continue
    allowed_categories = {"threats", "vulnerabilities", "actors", "concepts", "context"}
    if category not in allowed_categories:
        print(f"  SKIP unknown category '{category}': {rel_path}", file=sys.stderr)
        continue

    # Sanitise filename: lowercase kebab, no special chars
    safe_fname = re.sub(r'[^a-z0-9\-.]', '', fname.lower().replace(" ", "-").replace("_", "-"))
    if not safe_fname.endswith(".md"):
        safe_fname += ".md"

    dest = os.path.join(wiki_dir, category, safe_fname)
    os.makedirs(os.path.dirname(dest), exist_ok=True)

    # Append to existing file if it exists (update), else create
    if os.path.exists(dest):
        # Read existing, append new content as a dated section
        with open(dest, "r", encoding="utf-8") as fh:
            existing = fh.read()
        # If it's an update, prepend an update notice
        updated_content = content + f"\n\n---\n*Updated: {today_iso}*\n"
        with open(dest, "w", encoding="utf-8") as fh:
            fh.write(updated_content)
        print(f"  UPDATED: {rel_path}")
    else:
        with open(dest, "w", encoding="utf-8") as fh:
            fh.write(content + "\n")
        print(f"  CREATED: {rel_path}")

    pages_written += 1

# Update INDEX.md from parsed index entries
index_match = index_re.search(response)
if index_match:
    index_dir = os.path.join(wiki_dir, "INDEX.md")
    new_entries = {}  # path → description line
    for line in index_match.group(1).strip().splitlines():
        if "|" in line:
            path_part, desc_part = line.split("|", 1)
            path_part = path_part.strip()
            desc_part = desc_part.strip()
            # Validate
            parts = path_part.split("/")
            if len(parts) == 2 and parts[1].endswith(".md"):
                new_entries[path_part] = desc_part

    # Load existing index entries
    existing_entries = {}
    if os.path.exists(index_dir):
        with open(index_dir, "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("- [") and "](":
                    # Extract path and description from "- [Title](path.md) — description"
                    m = re.search(r'\(([^)]+\.md)\)', line)
                    if m:
                        existing_entries[m.group(1)] = line.strip()

    # Merge: new entries override existing for the same path
    merged = dict(existing_entries)
    for path, desc in new_entries.items():
        # Format: "- [Title](path) — description"
        title = desc.split("—")[0].strip() if "—" in desc else desc
        merged[path] = f"- [{title}]({path}) — {desc}"

    # Group by category and write
    categories = ["threats", "vulnerabilities", "actors", "concepts", "context"]
    sections = {c: [] for c in categories}
    for path, line in sorted(merged.items()):
        cat = path.split("/")[0]
        if cat in sections:
            sections[cat].append(line)

    # Count all pages in wiki dir
    total_pages = sum(
        len([f for f in files if f.endswith(".md") and f != "INDEX.md"])
        for _, _, files in os.walk(wiki_dir)
    )

    with open(index_dir, "w", encoding="utf-8") as fh:
        fh.write(f"# OpenDeclawed Security Wiki\n\n")
        fh.write(f"*Compiled by OpenDeclawed. Auto-updated weekly.*  \n")
        fh.write(f"*Last compiled: {today_iso} | Pages: {total_pages}*\n\n")
        for cat in categories:
            if sections[cat]:
                fh.write(f"## {cat.capitalize()}\n")
                for entry in sorted(sections[cat]):
                    fh.write(f"{entry}\n")
                fh.write("\n")

    print(f"  INDEX.md updated ({len(merged)} entries)")

print(pages_written)
PYEOF
)"

ok "${PAGES_WRITTEN} wiki page(s) written"

# ── Mark articles as processed ────────────────────────────────────────────────
if [[ -n "$URLS_TO_MARK" ]]; then
  echo "$URLS_TO_MARK" >> "$STATE_FILE"
  # Keep state file manageable — deduplicate and cap at 10,000 lines
  sort -u "$STATE_FILE" | tail -10000 > "${STATE_FILE}.tmp" && mv "${STATE_FILE}.tmp" "$STATE_FILE"
  ok "Marked $(echo "$URLS_TO_MARK" | wc -l | tr -d ' ') articles as processed"
fi

# ── Lint pass (first Sunday of month) ─────────────────────────────────────────
if [[ "$IS_LINT_WEEK" == "true" ]]; then
  info "Running monthly lint pass..."

  EXISTING_PAGE_COUNT_NOW="$(find "$WIKI_DIR" -name '*.md' ! -name 'INDEX.md' | wc -l | tr -d ' ')"
  if [[ "$EXISTING_PAGE_COUNT_NOW" -lt 5 ]]; then
    info "Wiki has fewer than 5 pages — skipping lint (not enough content yet)"
  else
    # Read all wiki pages into a summary for the lint prompt
    WIKI_SUMMARY="$(find "$WIKI_DIR" -name '*.md' ! -name 'INDEX.md' | sort | while read -r f; do
      echo "=== $(basename "$f") ==="
      head -20 "$f"
      echo "---"
    done | head -300)"  # cap at 300 lines for context budget

    LINT_PROMPT="You are reviewing a personal infosec knowledge base wiki for quality issues.

WIKI PAGES (first 20 lines of each):
${WIKI_SUMMARY}

LINT TASKS:
1. List any pages that appear stale (time-sensitive info likely outdated — CVEs marked Active that are probably patched, threat actors with no recent activity)
2. List any concepts mentioned across multiple pages that should have their own page but don't
3. List any pages with no cross-links to other pages (isolated nodes)

Format your response as:

<<<LINT_REPORT>>>
STALE_PAGES:
- path/page.md — reason

MISSING_PAGES:
- suggested-filename.md — what concept this should cover

ISOLATED_PAGES:
- path/page.md — suggested links to add
<<<END_LINT>>>

If no issues found in a category, write 'none' under that heading."

    LINT_REQ_FILE="$(mktemp /tmp/wiki-req.XXXXXX.json)"
    # Build the request body with jq so the prompt is safely encoded. The
    # prompt contains user/agent content and arbitrary wiki-page text — never
    # interpolate it into a shell-quoted python heredoc.
    printf '%s' "$LINT_PROMPT" \
      | jq -Rs --arg m "$MLX_MODEL_ID" '{
          model: $m,
          messages: [{role:"user", content:.}],
          stream: false,
          max_tokens: 1024,
          temperature: 0.2
        }' > "$LINT_REQ_FILE"

    LINT_RESPONSE_FILE="$(mktemp /tmp/wiki-lint.XXXXXX.txt)"

    HTTP_LINT="$(curl -sf --max-time 300 \
      -w "%{http_code}" \
      -o "$LINT_RESPONSE_FILE" \
      -X POST "${MLX_BASE}/v1/chat/completions" \
      -H "Content-Type: application/json" \
      --data-binary "@${LINT_REQ_FILE}" || echo "000")"

    if [[ "$HTTP_LINT" == "200" ]]; then
      LINT_TEXT="$(jq -r '.choices[0].message.content // ""' "$LINT_RESPONSE_FILE" 2>/dev/null || true)"

      # Write lint report to wiki
      LINT_REPORT_FILE="${WIKI_DIR}/LINT-$(date +%Y-%m-%d).md"
      cat > "$LINT_REPORT_FILE" <<LINTEOF
# Wiki Lint Report — $(date '+%Y-%m-%d')

*Auto-generated by monthly lint pass*

${LINT_TEXT}
LINTEOF
      ok "Lint report written: ${LINT_REPORT_FILE}"
    else
      warn "Lint mlx-vlm call failed (HTTP ${HTTP_LINT}) — skipping"
    fi
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
TOTAL_PAGES="$(find "$WIKI_DIR" -name '*.md' ! -name 'INDEX.md' ! -name 'LINT-*.md' | wc -l | tr -d ' ')"
printf "\n${GREEN}${BOLD}Wiki compile complete.${RESET}\n"
printf "  Pages written this run : %s\n" "$PAGES_WRITTEN"
printf "  Total wiki pages       : %s\n" "$TOTAL_PAGES"
printf "  Wiki location          : %s\n" "$WIKI_DIR"
if [[ "$IS_LINT_WEEK" == "true" ]]; then
  printf "  Lint report            : %s/LINT-%s.md\n" "$WIKI_DIR" "$(date +%Y-%m-%d)"
fi
printf "\n"
