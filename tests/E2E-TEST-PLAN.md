# OpenDeclawed end-to-end test plan

**Purpose:** a runbook that exercises every agent skill, every scheduled
launchd job, and every integration point (email in/out, RSS, blog, calendar,
search) from a cold state, with explicit pass criteria and cleanup steps.

**Intended reader:** a human at the Mac Mini console (or over Tailscale SSH),
or a future agent task driving a fresh-install verification.

**Prereqs:**
- Stack up (`scripts/start.sh` completed successfully, `docker compose ps`
  shows 9 healthy containers, `curl http://127.0.0.1:11435/v1/models` returns
  `mlx-community/gemma-4-26b-a4b-it-4bit`, `curl http://127.0.0.1:18789/healthz`
  returns 200)
- Secrets loaded: `set -a; source ~/.opendeclawed/secrets.env; source ~/.opendeclawed/.env; set +a`
- OWNER_EMAIL, TELEGRAM_BOT_TOKEN, TELEGRAM_USER_ID, RESEND_API_KEY,
  DOMAIN, ASSISTANT_EMAIL all set in secrets.env
- For blog tests: GHOST_URL, GHOST_ADMIN_API_KEY in secrets.env and the blog
  stack (`docker-compose.blog.yml`) running
- A scratch Telegram chat the owner can receive alerts on

**Out of scope:**
- Anything that requires a third party (Resend domain verification, Cloudflare
  tunnel setup, Tailscale admin changes) — those are one-shot wizard actions
- The specialist-nodes path (still on Ollama, out of scope for the v0.4.0 stack)
- Performance benchmarking (that's `scripts/skill-bench.sh` and
  `scripts/mlx-bench.sh`, tracked separately in `docs/performance.md`)

---

## Table of contents

1. [Infrastructure smoke tests](#1-infrastructure-smoke-tests)
2. [OpenClaw gateway smoke tests](#2-openclaw-gateway-smoke-tests)
3. [Skills — agent-invoked](#3-skills--agent-invoked)
4. [Email in (Resend inbound → maildir → prioritize)](#4-email-in-resend-inbound--maildir--prioritize)
5. [Email out (send-email skill via Resend API)](#5-email-out-send-email-skill-via-resend-api)
6. [RSS advisory pipeline](#6-rss-advisory-pipeline)
7. [News digest daily job](#7-news-digest-daily-job)
8. [Blog posting (Ghost + cloudflared)](#8-blog-posting-ghost--cloudflared)
9. [Calendar (vdirsyncer → Radicale → calendar skill)](#9-calendar-vdirsyncer--radicale--calendar-skill)
10. [Scheduled launchd jobs](#10-scheduled-launchd-jobs)
11. [Failure-mode tests (what happens when things break)](#11-failure-mode-tests)
12. [Teardown](#12-teardown)
13. [Integration into scripts/test-skills.sh](#13-integration-into-scriptstest-skillssh)

---

## 1. Infrastructure smoke tests

Fast, mechanical, no LLM calls. Run these first — if anything here fails,
nothing else will work.

### 1.1 mlx-vlm health

```bash
curl -sf http://127.0.0.1:11435/v1/models | uv run python -m json.tool
```

**Pass:** JSON with `data[0].id == "mlx-community/gemma-4-26b-a4b-it-4bit"`.
**Fail triage:** `ps aux | grep mlx_vlm`, `tail -50 ~/Library/Logs/opendeclawed/mlx-vlm.err.log`,
`launchctl list | grep mlx-vlm` (should show PID + exit code 0).

### 1.2 Gateway health

```bash
curl -sf http://127.0.0.1:18789/healthz
docker compose ps --format 'table {{.Name}}\t{{.Status}}' | head -12
```

**Pass:** `/healthz` returns 200; all 9 containers `running (healthy)`.
**Fail triage:** `docker logs opendeclawed-openclaw-gateway-1 --tail 50`.

### 1.3 Egress firewall rule for 11435

```bash
docker exec opendeclawed-egress-firewall-1 iptables -L DOCKER-USER -n \
  | grep -E '172\.28\.0\.10.*dpt:11435' | head -1
```

**Pass:** A line with `ACCEPT tcp -- 172.28.0.10 0.0.0.0/0 tcp dpt:11435`
is present.
**Fail triage:** `bash configs/egress-firewall.sh` (it should re-install the
rule idempotently), OR restart the firewall container.

### 1.4 Gateway → mlx-vlm reachability from inside the container

```bash
docker exec opendeclawed-openclaw-gateway-1 curl -sf -m 5 \
  http://host.docker.internal:11435/v1/models | head -c 200
```

**Pass:** JSON with the model id.
**Fail triage:** 1.3 above, then check `host.docker.internal` DNS resolution
inside the container (OrbStack-specific).

### 1.5 Auth profile present

```bash
ls -la ~/.opendeclawed/agents/assistant/agent/auth-profiles.json
uv run python -c "import json; d=json.load(open('$HOME/.opendeclawed/agents/assistant/agent/auth-profiles.json')); print(d['profiles']['mlx-lm:default']['provider'])"
```

**Pass:** File exists with `-rw-------`, `mlx-lm:default.provider == "mlx-lm"`.
**Known risk (H1 from 2026-04-10 audit):** wizard.py may have written the file
to a literal `~` subdirectory instead of `$HOME/...` — if the file above is
missing, look for `find ~ -name auth-profiles.json 2>/dev/null` as a sanity
check.

### 1.6 Session directory sanity (post-compaction)

```bash
du -sh ~/.opendeclawed/agents/assistant/sessions/
wc -l ~/.opendeclawed/agents/assistant/sessions/*.jsonl 2>/dev/null
```

**Pass:** Total under 5 MB; any individual JSONL under 200 lines.
**Fail triage:** the compaction config in `openclaw/openclaw.json` is not
doing its job, OR `session.maintenance` is not set (see OpenClaw best-practices
audit for the recommended fix).

---

## 2. OpenClaw gateway smoke tests

Exercises the gateway's CLI and the agent loop with no third-party integrations.

### 2.1 Agent ping (pure generation, no tool call)

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Reply with exactly the word pong, no punctuation." \
  --timeout 200 --json \
  | uv run python -c "import json,sys; d=json.load(sys.stdin); print(d['result']['payloads'][0]['text'])"
```

**Pass:** output contains `pong`. Expected duration: 30-90 s (full system
prompt prefill).
**Fail triage:** `docker logs opendeclawed-openclaw-gateway-1 --tail 100`;
look for `LLM request timed out`, `No API key found`, `ValueError`, or
`kIOGPUCommandBufferCallbackErrorOutOfMemory`.

### 2.2 Agent exec tool (single tool call round-trip)

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Run the bash command 'echo E2E_EXEC_OK' via your exec tool and reply with exactly the line you got back." \
  --timeout 300 --json \
  | uv run python -c "import json,sys; d=json.load(sys.stdin); print(d['result']['payloads'][0]['text'])"
```

**Pass:** output contains `E2E_EXEC_OK`. Expected duration: 60-150 s.
**Fail triage:** if the output is raw `<|tool_call>call:exec{…}<tool_call|>`
markup, the mlx-vlm streaming tool-call patch is not applied — run
`bash scripts/apply-mlx-patches.sh` and restart the mlx-vlm launchd service.

### 2.3 Agent fs_read tool

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Read the file /home/node/.openclaw/workspace/TOOLS.md and reply with the first heading you find." \
  --timeout 300 --json \
  | uv run python -c "import json,sys; d=json.load(sys.stdin); print(d['result']['payloads'][0]['text'][:300])"
```

**Pass:** output contains `TOOLS` or `Local Setup` or similar — whatever the
actual H1 of TOOLS.md is.
**Fail triage:** if the agent says "I don't have an fs_read tool", verify
`tools.allow` in `openclaw/openclaw.json` includes `group:fs`.

### 2.4 Agent web_search tool (via SearXNG)

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Use your web_search tool to find the Wikipedia article about the M4 Pro chip. Reply with exactly the title of the top result." \
  --timeout 300 --json \
  | uv run python -c "import json,sys; d=json.load(sys.stdin); print(d['result']['payloads'][0]['text'][:300])"
```

**Pass:** output mentions Apple M4 or Apple silicon. Expected duration: 90-180 s.
**Fail triage:** if the agent says "I can't search the web", check the
mcp-searxng container is healthy OR the native `plugins.entries.searxng`
config is wired up (if you migrated per the best-practices audit).

---

## 3. Skills — agent-invoked

These tests invoke each of the four OpenDeclawed custom skills through the
agent loop (not directly via shell). Pre-rendered skill files live under
`~/.opendeclawed/workspace/skills/<name>/scripts/<name>.sh` after start.sh has
envsubst'd them.

### 3.1 send-email skill

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Send me an email with subject '[E2E-TEST] $(date -u +%H%M%S) send-email' and body containing 'This is a test from the E2E test plan — please ignore.'" \
  --timeout 300 --json > /tmp/e2e-send-email.json
```

**Pass criteria:**
1. `uv run python -c "import json; d=json.load(open('/tmp/e2e-send-email.json')); print(d['status'])"` returns `ok`
2. A Resend API id appears in the response text, OR the agent's final reply
   says "sent" / "email delivered" / similar
3. Within 30 seconds, an email with the `[E2E-TEST]` subject lands in
   OWNER_EMAIL's inbox (external check — open Gmail / whatever)
4. The Resend dashboard at https://resend.com/emails shows a new entry with
   status `delivered` (if you have access)

**Cleanup:** delete the test email from the inbox.

**Failure modes to watch for:**
- Agent invokes exec and runs `send-email.sh "Subject" <<<"body"` but the
  body-on-stdin path is subtly wrong → empty body, HTTP 422 from Resend.
  **Fix:** audit `openclaw/skills/send-email/scripts/send-email.sh` stdin
  handling.
- `send-email: RESEND_API_KEY not set` in the output → secrets.env not
  sourced by agent-exec.sh. Verify with
  `docker exec opendeclawed-openclaw-gateway-1 env | grep RESEND_API_KEY`.
- `send-email: ALLOWED_RECIPIENT does not match` → the envsubst'd copy of
  send-email.sh has the wrong value. Verify with
  `grep ALLOWED_RECIPIENT ~/.opendeclawed/workspace/skills/send-email/scripts/send-email.sh`
  (should be the literal owner email, not `${OWNER_EMAIL}`).

### 3.2 post-blog skill (dry-run mode, NO publish)

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Using the post-blog skill, create a DRAFT blog post titled '[E2E-TEST] $(date -u +%Y%m%dT%H%M%S) post-blog test' with body 'This is a draft created by the E2E test plan. Please delete it manually.' Do NOT pass --publish." \
  --timeout 400 --json > /tmp/e2e-post-blog.json
```

**Pass criteria:**
1. Status `ok` in the JSON.
2. A new DRAFT post appears at `https://$GHOST_URL/ghost/#/posts` with
   the `[E2E-TEST]` subject (log in as the owner).
3. The draft's status is `draft`, NOT `published`. If it's published, that's
   a skill-level bug — the agent should not publish without explicit consent.

**Cleanup:** delete the draft from the Ghost admin UI.

**Failure modes:**
- `GHOST_ADMIN_API_KEY not set` — missing from secrets.env. Set it and re-run.
- `cloudflared tunnel not healthy` — check `docker logs opendeclawed-cloudflared-1`.
- Agent uses `--publish` anyway → skill-level prompt-injection risk. File a
  bug and tighten the SKILL.md wording.

### 3.3 calendar skill (list-calendar.sh via fs_read or exec)

Prereq: vdirsyncer has at least one calendar collection populated (from
`com.opendeclawed.vdirsyncer-sync` launchd job running at least once).

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "List my calendar events for the next 7 days using the calendar skill." \
  --timeout 300 --json > /tmp/e2e-calendar.json

uv run python -c "import json; d=json.load(open('/tmp/e2e-calendar.json')); print(d['result']['payloads'][0]['text'][:500])"
```

**Pass criteria:**
1. Status `ok`.
2. Output includes event titles / dates from the populated calendars (or
   "no events in the next 7 days" if the calendar is genuinely empty).
3. No `401 Unauthorized` or `Radicale connection refused` in the output.

**Failure modes:**
- Radicale htpasswd/bcrypt mismatch → 401. Regenerate with
  `bash scripts/gen-radicale-htpasswd.sh` if that script exists, or manually.
- Empty calendars → vdirsyncer hasn't synced. Run
  `bash scripts/run-vdirsyncer.sh` (or equivalent) and re-test.

### 3.4 research skill (multi-step web_search + synthesise)

```bash
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Use the research skill to find and summarise three recent (2026) news items about Apple's M-series chips. Reply with the summary directly — do NOT send email or post to blog." \
  --timeout 600 --json > /tmp/e2e-research.json
```

**Pass criteria:**
1. Status `ok`.
2. Output includes at least three distinct items, each with a brief summary
   and ideally a URL citation.
3. The agent invoked `web_search` at least once (verify via the DEBUG log
   of mlx-vlm if DEBUG logging is on, or via the gateway log).
4. Expected duration: 4-10 minutes. This is the longest test — research is
   multi-turn.

**Cleanup:** none.

**Failure modes:**
- Agent bails with "I don't have web_search" — tools.allow issue, see 2.4.
- Agent fabricates citations — LLM quality issue, not a stack bug, but worth
  noting if it happens repeatedly.

---

## 4. Email in (Resend inbound → maildir → prioritize)

Tests the inbound pipeline: Resend's receive API → `resend-inbound-poll.sh`
→ maildir `.eml` → `email-prioritize.sh` → agent triage → Telegram alert →
maildir move to `cur/`.

### 4.1 Synth a message directly into the maildir (bypasses Resend)

This avoids the Resend API quota hit and the 60 s polling window.

```bash
TS=$(date -u +%s)
FNAME="${TS}.$$-e2e.localhost,S=256:2,"
DEST="$HOME/.opendeclawed/inbox/new/$FNAME"
cat > "$DEST" <<EMLEOF
From: e2e-test@$DOMAIN
To: $ASSISTANT_EMAIL
Subject: [E2E-TEST] urgent — please reply ASAP about the Thursday meeting
Date: $(date -u '+%a, %d %b %Y %H:%M:%S +0000')
Message-ID: <e2e-$TS@$DOMAIN>
Content-Type: text/plain; charset=utf-8

This is a synthetic test email generated by the E2E test plan.
It should be classified as URGENT because it uses the words "urgent"
and "ASAP" in the subject, and it mentions a specific day.

Please do not actually reply — this is a test.
EMLEOF

ls -la "$DEST"
```

**Pass:** file exists with `-rw-------`.

### 4.2 Run email-prioritize.sh manually

```bash
bash scripts/email-prioritize.sh 2>&1 | tee /tmp/e2e-email-prioritize.log
```

**Pass criteria:**
1. Exit 0.
2. Log mentions the test message ID.
3. Agent classifies the message as urgent / high-priority (visible in the log).
4. Within 30 seconds, a Telegram message arrives on OWNER_EMAIL's Telegram
   chat summarising the test message.
5. The `.eml` file has been moved from `~/.opendeclawed/inbox/new/` to
   `~/.opendeclawed/inbox/cur/` with a `,S` Seen flag in the filename.

**Cleanup:**

```bash
rm -f ~/.opendeclawed/inbox/cur/*e2e*
```

**Known risks (from the 2026-04-10 forensic audit):**
- **H2:** `email-prioritize.sh` has no concurrency lock. If a launchd run
  happens mid-test, both instances may process the same message. Either add
  the lock OR pause the launchd agent during this test with
  `launchctl unload ~/Library/LaunchAgents/com.opendeclawed.email-prioritize.plist`
  and re-load after.

### 4.3 End-to-end Resend inbound (requires live API)

Only run if you want to exercise the actual Resend path and you have quota.

```bash
# From an external mailbox, send an email to $ASSISTANT_EMAIL with subject
# "[E2E-TEST] resend-inbound $(date)"
# Wait up to 2 minutes for the next resend-inbound-poll.sh invocation.
tail -f ~/Library/Logs/opendeclawed/resend-inbound-poll.log
```

**Pass:** the poller log shows the new message fetched, written to
`~/.opendeclawed/inbox/new/`. Then 4.2 runs automatically within 15 minutes.

---

## 5. Email out (send-email skill via Resend API)

Already covered in 3.1 (agent-invoked). This section is the direct-shell
fallback for debugging when the agent path is broken.

### 5.1 Direct shell invocation of the rendered skill

```bash
echo "Direct-invocation test body at $(date)" \
  | bash ~/.opendeclawed/workspace/skills/send-email/scripts/send-email.sh \
    "[E2E-TEST] direct-invocation send-email"
```

**Pass criteria:**
1. Exit 0.
2. stdout: `ok id=<resend-id> to=<owner-email> subject=...`
3. Email arrives in OWNER_EMAIL inbox within 30 s.

**Cleanup:** delete the test email.

**Failure modes:**
- `RESEND_API_KEY not set` — you forgot to `set -a; source secrets.env; set +a`.
- `ALLOWED_RECIPIENT does not match` — the rendered copy still has
  `${OWNER_EMAIL}` as a literal string (envsubst didn't run or didn't work).
  Re-run `scripts/start.sh` to re-render.
- Resend returns 422 `Invalid API key` — your key is wrong or revoked.
- Resend returns 429 `Too many requests` — you hit the free-tier 100/day.

---

## 6. RSS advisory pipeline

Tests `check-advisories.sh` (every 30 min cron) + `rss-summarize.sh` (daily
07:45 email).

### 6.1 check-advisories.sh smoke

```bash
bash scripts/check-advisories.sh 2>&1 | tee /tmp/e2e-check-advisories.log
```

**Pass criteria:**
1. Exit 0.
2. Log contains at least one `FEED [<name>]: <N> items` line for each
   configured feed (CISA KEV, MITRE, NVD, OpenSSL, etc.).
3. If any NEW advisory is present since the last run, a Telegram message
   arrives for each new item.
4. `~/.opendeclawed/advisory-seen.txt` is updated (mtime within the last
   few seconds).

**Known risks:**
- No concurrency lock (same issue as email-prioritize.sh per the audit).
- If a feed returns 403 or empty, the script should WARN, not fail. Verify
  by blocking one feed in DNS and re-running — the script should still
  exit 0.

### 6.2 rss-summarize.sh smoke

**Pre-condition:** at least one advisory must be present from 6.1.

```bash
bash scripts/rss-summarize.sh 2>&1 | tee /tmp/e2e-rss-summarize.log
```

**Pass criteria:**
1. Exit 0.
2. Log shows an LLM prompt being built from the last 24h of advisories.
3. Log shows the agent invocation via `agent-exec.sh`.
4. An email arrives at OWNER_EMAIL with subject like
   `[OpenDeclawed] Daily security advisory summary` and a coherent
   narrative summary of the advisories.
5. Expected duration: 3-8 minutes (dominated by the LLM turn).

**Cleanup:** delete the summary email.

**Known risks (per the 2026-04-10 audit):**
- **H4:** `rss-summarize.sh:210` references the unrendered REPO copy of
  `send-email.sh` instead of the rendered workspace copy. This works today
  because `secrets.env` is sourced, but it's a latent footgun. Verify with
  `grep SEND_EMAIL_SCRIPT scripts/rss-summarize.sh`.

---

## 7. News digest daily job

### 7.1 news-digest.sh smoke (destructive — delivers to Telegram)

```bash
bash scripts/news-digest.sh 2>&1 | tee /tmp/e2e-news-digest.log
```

**Pass criteria:**
1. Exit 0.
2. Log shows feed fetching, prompt building, LLM dispatch.
3. A Telegram message arrives with a curated news digest (typically
   500-1500 words, bulleted).
4. Expected duration: 3-8 minutes.

**Cleanup:** none — the Telegram message is expected.

---

## 8. Blog posting (Ghost + cloudflared)

Covered in 3.2 (agent-invoked). This section adds infrastructure-level checks.

### 8.1 Ghost admin API reachable

```bash
curl -sf "https://$GHOST_URL/ghost/api/admin/site/" \
  -H "Authorization: Ghost $GHOST_ADMIN_JWT" \
  | uv run python -m json.tool | head
```

(generate the JWT from GHOST_ADMIN_API_KEY as per `post-blog.sh`'s existing
logic, or reuse a small helper)

**Pass:** JSON with `site.title` set to your blog name.

### 8.2 cloudflared tunnel active

```bash
docker logs opendeclawed-cloudflared-1 --tail 20 | grep -E 'Registered tunnel|Connection [0-9]+ registered'
```

**Pass:** at least one `Connection N registered` line in the recent log.

### 8.3 Blog URL resolves publicly (from outside the tailnet)

From a machine NOT on your tailnet (e.g. a phone on cellular):

```
curl -sf https://$GHOST_URL/ | head
```

**Pass:** returns HTML with your blog's theme.

---

## 9. Calendar (vdirsyncer → Radicale → calendar skill)

Covered in 3.3 (agent-invoked). Infrastructure checks:

### 9.1 vdirsyncer last sync

```bash
ls -la ~/.opendeclawed/vdirsyncer/status/  # or wherever the status file is
tail -20 ~/Library/Logs/opendeclawed/vdirsyncer-sync.log
```

**Pass:** most recent log entry is within the last 15 minutes and reports
`Syncing`, `Done`, no `error`.

### 9.2 Radicale CalDAV direct query

```bash
curl -sf -u "$RADICALE_USER:$RADICALE_PASSWORD" \
  -X PROPFIND \
  -H 'Depth: 1' \
  "http://127.0.0.1:5232/$RADICALE_USER/" | head -20
```

**Pass:** XML with at least one `<calendar>` collection.

### 9.3 list-calendar.sh direct invocation

```bash
bash ~/.opendeclawed/workspace/skills/calendar/scripts/list-calendar.sh 7
```

**Pass:** prints upcoming events for the next 7 days, one per line.

---

## 10. Scheduled launchd jobs

Verify every scheduled plist is loaded and has run recently.

### 10.1 All agents loaded

```bash
launchctl list | grep opendeclawed | wc -l
```

**Pass:** count equals the number of plists installed by
`scripts/install-launchd.sh` (currently 16 including the new mlx-vlm
plists). If different, run `bash scripts/install-launchd.sh` again.

### 10.2 None in a failure loop

```bash
launchctl list | grep opendeclawed | awk '$2 != "0" && $2 != "-" {print}'
```

**Pass:** empty output. Any non-zero non-dash in the second column means
that job exited non-zero on its last run.
**Common culprits:**
- `com.opendeclawed.wiki-compile` — per the 2026-04-10 audit C2, this is
  still hitting Ollama at :11434 and will fail until ported to mlx-vlm.
- `com.opendeclawed.update` — per C1, sources the config file AND runs
  Ollama-era commands.

### 10.3 Log file freshness

```bash
for log in ~/Library/Logs/opendeclawed/*.log; do
  mtime=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$log")
  printf '%-40s  %s\n' "$(basename $log)" "$mtime"
done | sort
```

**Pass:** every log for a scheduled job has been written in the last 24-48
hours (depending on the job's interval).

---

## 11. Failure-mode tests

These tests deliberately break things and verify the stack notices.

### 11.1 Kill mlx-vlm mid-request

```bash
# In terminal A: start a slow agent turn
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Count slowly from 1 to 100, one number per line." \
  --timeout 600 --json > /tmp/e2e-kill-test.json &

# In terminal B: 10 seconds later, kill mlx-vlm
sleep 10
launchctl kickstart -k gui/$(id -u)/com.opendeclawed.mlx-vlm

# Wait for terminal A to finish
wait
cat /tmp/e2e-kill-test.json | uv run python -c "import json,sys; d=json.load(sys.stdin); print('status:', d['status']); print('isError:', d['result']['meta'].get('isError'))"
```

**Pass:** the agent run reports a failure (not a silent hang), mlx-vlm
recovers automatically via KeepAlive, and the next agent turn after the
restart succeeds.

### 11.2 Fill the session history

```bash
# Run 30 rapid agent turns in the same session.
for i in $(seq 1 30); do
  docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
    --agent assistant -m "Turn $i: reply with exactly the word ack." \
    --timeout 200 --json > /dev/null
done

# Check that compaction actually ran
du -sh ~/.opendeclawed/agents/assistant/sessions/
wc -l ~/.opendeclawed/agents/assistant/sessions/*.jsonl
```

**Pass:** the JSONL file is bounded by the compaction config
(`maxHistoryShare: 0.3`, `keepRecentTokens: 4000`), NOT linearly growing
with every turn. Expected size after 30 turns: <1 MB, <500 lines.

### 11.3 Stop one core container and verify health-check alerts

```bash
docker stop opendeclawed-blocky-1
sleep 5
bash scripts/health-check.sh 2>&1 | tee /tmp/e2e-health-fail.log
# Did a Telegram alert arrive?
```

**Pass criteria:**
1. health-check.sh exits non-zero.
2. A Telegram alert arrives with a summary of the failure.
3. **Known risk (C3 from the audit):** health-check.sh may crash on
   `SLACK_WEBHOOK: unbound variable` BEFORE reaching the Telegram
   fallback. If no Telegram arrives AND
   `/tmp/e2e-health-fail.log` contains `SLACK_WEBHOOK: unbound variable`,
   that's the bug — fix per C3 and re-test.

**Cleanup:**

```bash
docker start opendeclawed-blocky-1
```

### 11.4 Break the egress firewall rule and verify gateway notices

```bash
# Temporarily remove the 11435 allow rule
docker exec opendeclawed-egress-firewall-1 \
  iptables -D DOCKER-USER -s 172.28.0.10 -p tcp --dport 11435 -j ACCEPT

# Try an agent turn — should fail with a timeout
docker exec opendeclawed-openclaw-gateway-1 node dist/index.js agent \
  --agent assistant -m "Reply with ok." --timeout 120 --json \
  | uv run python -c "import json,sys; d=json.load(sys.stdin); print(d['result']['payloads'][0]['text'][:200])"
```

**Expected output:** `LLM request timed out.` or similar.

**Cleanup:**

```bash
docker exec opendeclawed-egress-firewall-1 \
  iptables -I DOCKER-USER 1 -s 172.28.0.10 -p tcp --dport 11435 -j ACCEPT
```

Verify you recovered with a new agent turn.

---

## 12. Teardown

After a full test run:

```bash
# Delete any test emails/drafts/telegram messages you sent to yourself
# (manual — no automated cleanup for external services)

# Clear the test maildir artefacts
rm -f ~/.opendeclawed/inbox/new/*e2e* ~/.opendeclawed/inbox/cur/*e2e*

# Clear local /tmp logs
rm -f /tmp/e2e-*.{json,log}

# Verify session hasn't bloated
du -sh ~/.opendeclawed/agents/assistant/sessions/

# Verify nothing leaked
grep -rE '[Ee][2][Ee]-?[Tt][Ee][Ss][Tt]' ~/.opendeclawed/ 2>/dev/null | head -5
# should be empty or very small
```

---

## 13. Integration into `scripts/test-skills.sh`

The existing `scripts/test-skills.sh` runs a subset of this plan (tests 2.1,
2.2, 6.1, 7.1 approximately). This plan extends it with the skill-specific
and failure-mode tests. Proposed integration:

### 13.1 New tests to add to test-skills.sh `TESTS` array

Add these to the `TESTS=(...)` array in order:

```bash
TESTS=(
  agent-ping              # exists (maps to 2.1)
  agent-exec              # NEW — maps to 2.2
  agent-fs-read           # NEW — maps to 2.3
  agent-web-search        # NEW — maps to 2.4
  send-email-direct       # NEW — maps to 5.1
  send-email-agent        # NEW — maps to 3.1 (requires --live-send)
  email-prioritize        # exists (maps to 4.2)
  advisory-poller         # exists (maps to 6.1)
  rss-summarize           # exists (maps to 6.2, requires --live-send)
  news-digest-dryrun      # exists (maps to 7.1 non-destructively)
  calendar-skill          # NEW — maps to 3.3
  launchd-agents-healthy  # NEW — maps to 10.1 + 10.2
  compaction-bounded      # NEW — maps to 11.2
  post-blog-draft         # NEW — maps to 3.2 (requires --live-send)
)
```

### 13.2 Per-test flags

| Test | `--live-send`? | destructive? | notes |
|---|---|---|---|
| agent-ping | no | no | uses --no-deliver |
| agent-exec | no | no | just verifies tool_calls extraction |
| agent-fs-read | no | no | reads a workspace file only |
| agent-web-search | no | soft (hits SearXNG) | |
| send-email-direct | yes | yes | emails OWNER |
| send-email-agent | yes | yes | emails OWNER |
| email-prioritize | yes | yes | Telegrams OWNER |
| advisory-poller | no | soft (hits feeds) | |
| rss-summarize | yes | yes | emails OWNER |
| news-digest-dryrun | no | no | syntax + feed-fetch only |
| calendar-skill | no | soft | reads from Radicale |
| post-blog-draft | yes | yes | leaves a draft in Ghost |
| launchd-agents-healthy | no | no | |
| compaction-bounded | yes | no | runs 30 ping turns |

### 13.3 Test runner flags

- `--live-send` — gates everything that hits a real service (Resend, Ghost,
  Telegram). Default off for CI; on for manual verification.
- `--destructive` — gates 11.3 and 11.4 (stopping containers, breaking
  firewall rules). Default off; on only when explicitly requested.
- `--skip-agent` — skips every test that invokes the LLM. Useful for a
  2-minute infrastructure sanity check.
- `--only <name>` — run a single named test, for iteration during debugging.

### 13.4 CI integration (future)

All tests with `--live-send: no` can run on a clean fresh Mini install via
GitHub Actions or a self-hosted runner. The live-send tests need a
designated test OWNER_EMAIL and should probably go into a nightly runbook
rather than CI on every PR.

---

## Pass/fail summary matrix

A complete test run produces this summary:

| Category | Tests | Duration |
|---|---|---|
| Infrastructure smoke | 1.1-1.6 | 1-2 min |
| Gateway smoke | 2.1-2.4 | 5-10 min |
| Skills (agent-invoked) | 3.1-3.4 | 10-20 min |
| Email in | 4.1-4.3 | 5-10 min |
| Email out | 5.1 | 1 min |
| RSS | 6.1-6.2 | 5-10 min |
| News digest | 7.1 | 5-10 min |
| Blog | 8.1-8.3 | 2-5 min |
| Calendar | 9.1-9.3 | 2-3 min |
| Launchd jobs | 10.1-10.3 | <1 min |
| Failure modes | 11.1-11.4 | 10-15 min |
| **Total (full run)** | **30 tests** | **45-90 min** |

## Known issues to fix before this plan is fully green

These are the 4 CRITICAL and 4 HIGH findings from the 2026-04-10 forensic
audit that WILL cause test failures if not addressed:

1. **C1:** `scripts/update.sh` sources config file (T2 regression) + runs
   dead Ollama code paths. **Will fail test 10.2.**
2. **C2:** `scripts/wiki-compile.sh` still calls Ollama. **Will fail test
   10.2 for `com.opendeclawed.wiki-compile`.**
3. **C3:** `scripts/health-check.sh` alert path dies on unset
   `SLACK_WEBHOOK`. **Will fail test 11.3** — the Telegram fallback never
   runs.
4. **C4:** Pre-commit secret scanner excludes `docs/`. Not directly
   test-visible but a real gap.
5. **H1:** `scripts/wizard.py` auth-profile write may be going to the
   wrong path on fresh installs. **Would fail test 1.5 on a clean install.**
6. **H2:** `email-prioritize.sh` has no concurrency guard. **Would cause
   flaky results in test 4.2** if a launchd run races the manual run.
7. **H3:** Scheduled LLM jobs fail silently. **Not directly test-visible
   but weakens the whole monitoring story.**
8. **H4:** `rss-summarize.sh` calls unrendered repo copy of `send-email.sh`.
   **Currently passes** but would fail test 6.2 under certain env
   strippings.

Address those first, THEN run this plan end-to-end.
