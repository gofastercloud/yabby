#!/usr/bin/env bash
# scripts/agent-exec.sh — Dispatch a task to the local OpenClaw agent.
#
# Usage:
#   agent-exec.sh [options] "Task description"
#   echo "prompt" | agent-exec.sh --stdin [options]
#
# Options:
#   --stdin          Read task body from stdin (useful for multi-line prompts).
#   --json           Print the full JSON payload from the agent turn.
#   --agent <id>     Agent id (default: assistant).
#   --channel <ch>   Delivery channel (default: telegram).
#   --deliver        Deliver the reply to the configured channel (default on).
#   --no-deliver     Suppress delivery; just print the reply locally.
#   --timeout <s>    Agent turn timeout (default: 300).
#
# Why this exists:
#   OpenClaw 2026.4.x removed the `/api/sessions` HTTP API that
#   `scripts/trigger-task.sh` and `scripts/news-digest.sh` historically
#   targeted. The current surface is the in-container `openclaw agent` CLI,
#   so we shell into the gateway container with `docker exec`. This wrapper
#   centralises that dispatch for scheduled jobs (news-digest, rss-summarize,
#   email-prioritize, …) so a future API revision only needs one edit.
#
# Output: on success, prints the concatenated text payloads from
#   result.payloads[*].text (or the full JSON with --json) and exits 0.
#   On any agent-level failure exits non-zero with a message on stderr.
set -euo pipefail

CONTAINER="${OPENCLAW_CONTAINER:-opendeclawed-openclaw-gateway-1}"
GATEWAY_URL="${OPENCLAW_GATEWAY_URL:-http://127.0.0.1:18789}"

READ_STDIN=false
JSON_OUT=false
AGENT_ID="assistant"
CHANNEL="telegram"
DELIVER=true
TIMEOUT=300
TASK=""
REUSE_SESSION=false   # default: fresh session per call, see note below

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stdin)         READ_STDIN=true; shift ;;
    --json)          JSON_OUT=true; shift ;;
    --agent)         AGENT_ID="$2"; shift 2 ;;
    --channel)       CHANNEL="$2"; shift 2 ;;
    --deliver)       DELIVER=true; shift ;;
    --no-deliver)    DELIVER=false; shift ;;
    --timeout)       TIMEOUT="$2"; shift 2 ;;
    --reuse-session) REUSE_SESSION=true; shift ;;
    --)              shift; TASK="$*"; break ;;
    -*)              echo "agent-exec: unknown option: $1" >&2; exit 1 ;;
    *)               TASK="$*"; break ;;
  esac
done

# Why fresh sessions by default:
# Every scripted call that inherits the default agent:assistant:main session
# appends to the same JSONL transcript, which cumulatively bloats the per-turn
# prompt. On our stack (Gemma 4 26B-A4B + TurboQuant 3-bit KV on 24 GB), the
# safe per-turn cold prompt ceiling is roughly 21k tokens; once the prompt
# crosses ~25k tokens, Metal OOMs intermittently during prefill and the
# gateway surfaces the failure as a terminated LLM stream that looks like
# a tool bug.
#
# The wizard's native openclaw cron jobs already pass --session isolated
# for this reason (see 807ebf5 H5). ad-hoc agent-exec callers historically
# did not. Defaulting to a fresh session here means news-digest.sh,
# rss-summarize.sh, email-prioritize.sh, blog-post, calendar-summary, and
# any manual bash scripts/agent-exec.sh "..." invocations all start with
# a clean transcript.
#
# Pass --reuse-session if you specifically want to continue the last
# conversation (rare — usually only useful for interactive debugging).
#
# We'd normally do this via `openclaw agent --session-id <uuid>`, but
# that flag is currently ignored for the embedded agent path in
# OpenClaw 2026.4.9 — the CLI accepts it, but the run still resolves
# to agent:assistant:main. Workaround: force uniqueness via the E.164
# `-t` flag, which the CLI's own help documents as "Start a new
# session" and which gets threaded into the session key. Use a fake
# +1-555-019-NNNN number per call for the isolated case.
if [[ "$REUSE_SESSION" != "true" ]]; then
  AGENT_EXEC_SESSION_TAG="$(printf '+1555019%04d' $((RANDOM % 10000)))"
fi

if [[ "$READ_STDIN" == "true" ]]; then
  TASK="$(cat)"
fi

if [[ -z "${TASK// /}" ]]; then
  echo "agent-exec: empty task (pass as argument or via --stdin)" >&2
  exit 1
fi

# Secrets are loaded so launchd callers get env like RESEND_API_KEY, etc.
SECRETS_FILE="${OPENDECLAWED_SECRETS_FILE:-${HOME}/.opendeclawed/secrets.env}"
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$SECRETS_FILE"; set +a
fi

# Preflight: gateway /healthz is reachable on the host.
GATEWAY_UP=false
for attempt in 1 2 3; do
  if curl -sf --max-time 5 "${GATEWAY_URL}/healthz" >/dev/null 2>&1; then
    GATEWAY_UP=true
    break
  fi
  if [[ $attempt -lt 3 ]]; then
    echo "agent-exec: gateway /healthz not responding (attempt ${attempt}/3) — retrying in 10s..." >&2
    sleep 10
  fi
done
if [[ "$GATEWAY_UP" != "true" ]]; then
  echo "agent-exec: OpenClaw gateway not responding at ${GATEWAY_URL}" >&2
  exit 1
fi

# Preflight: container is running.
if ! docker ps --format '{{.Names}}' | grep -qx "${CONTAINER}"; then
  echo "agent-exec: container ${CONTAINER} not running" >&2
  exit 1
fi

# Build CLI args.
CLI_ARGS=(agent --agent "${AGENT_ID}" -m "${TASK}" --timeout "${TIMEOUT}" --json)
if [[ "$DELIVER" == "true" ]] && [[ -n "$CHANNEL" ]]; then
  CLI_ARGS+=(--deliver --channel "${CHANNEL}")
fi
if [[ "$REUSE_SESSION" != "true" ]] && [[ -n "${AGENT_EXEC_SESSION_TAG:-}" ]]; then
  # See the session-isolation comment near the top of the script for why
  # we go through --to instead of the broken --session-id flag.
  CLI_ARGS+=(-t "${AGENT_EXEC_SESSION_TAG}")
fi

# Dispatch. We tolerate a non-zero exit from docker exec so we can surface
# the JSON body to the caller for diagnostics.
set +e
RESPONSE="$(docker exec "${CONTAINER}" node dist/index.js "${CLI_ARGS[@]}" 2>/dev/null)"
DOCKER_RC=$?
set -e

if [[ -z "$RESPONSE" ]]; then
  echo "agent-exec: agent CLI returned no output (docker rc=${DOCKER_RC})" >&2
  exit 1
fi

if [[ "$JSON_OUT" == "true" ]]; then
  printf '%s\n' "$RESPONSE"
  # Still surface a non-zero exit if the turn failed.
  RESPONSE_SCRATCH="$RESPONSE" python3 -c "
import json, os, sys
try:
    d = json.loads(os.environ['RESPONSE_SCRATCH'])
except Exception:
    sys.exit(2)
sys.exit(0 if d.get('status') == 'ok' else 2)
"
  exit $?
fi

# Extract text payloads. Stdlib only on purpose: launchd doesn't set a
# WorkingDirectory, so 'uv run' can't find the pyproject. Existing scripts
# in this repo already use bare python3 for the same reason.
RESPONSE_SCRATCH="$RESPONSE" python3 -c "
import json, os, sys
try:
    d = json.loads(os.environ['RESPONSE_SCRATCH'])
except Exception as exc:
    print(f'agent-exec: could not parse agent JSON: {exc}', file=sys.stderr)
    sys.exit(1)
status = d.get('status', 'unknown')
payloads = (d.get('result') or {}).get('payloads') or []
texts = [p.get('text', '') for p in payloads if isinstance(p, dict) and p.get('text')]
reply = '\n'.join(t for t in texts if t) or d.get('summary') or ''
print(reply)
sys.exit(0 if status == 'ok' else 2)
"
