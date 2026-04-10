#!/usr/bin/env bash
# scripts/mlx-bench.sh — Benchmark a model running under mlx-lm.server,
# bypassing the OpenClaw gateway. This is the empirical evaluation harness
# for the ollama -> mlx-lm migration: it answers "for a given (model,
# context) pair, does tool calling work, what's the latency, and what's
# the memory footprint?"
#
# Why bypass the gateway?
#   The gateway's auth-profiles store enforces an api-key per provider for
#   any provider name except 'ollama' (which has a hardcoded bypass). Wiring
#   up an auth profile for a new provider is a Phase 3 cutover task; for
#   model selection we just need to talk to mlx-lm.server directly.
#
# Usage:
#   scripts/mlx-bench.sh --model <repo> [--port 11435] [--label NAME]
#                        [--tasks FILE] [--out FILE] [--start-server]
#                        [--stop-server]
#
# Flags:
#   --model REPO     HuggingFace repo for the MLX checkpoint, e.g.
#                    mlx-community/gemma-4-26b-a4b-it-4bit. Required.
#   --port N         Port mlx-lm.server is listening on (default 11435).
#                    If --start-server is also passed, this is the port
#                    we'll start it on.
#   --label NAME     Short label for the results filename. Defaults to
#                    the repo basename with slashes/colons replaced.
#   --tasks FILE     Task definition JSON. Defaults to
#                    tests/skill-bench-tasks.json.
#   --out FILE       Output JSON. Defaults to
#                    tests/skill-bench/mlx-results-<label>-<timestamp>.json.
#   --start-server   Start mlx-lm.server with --model first, wait for
#                    /v1/models, then run the bench. Useful for
#                    one-shot model evaluation.
#   --stop-server    After the bench, kill the mlx-lm.server process we
#                    started. Only valid with --start-server.
#
# Exit 0 if every task passed; non-zero with summary on any failure.
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[PASS]${RESET}  %s\n" "$*"; }
fail() { printf "${RED}[FAIL]${RESET}  %s\n" "$*" >&2; }
die()  { printf "${RED}[ABORT]${RESET} %s\n" "$*" >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENDECLAWED_DIR="$(dirname "$SCRIPT_DIR")"

MODEL=""
PORT="11435"
LABEL=""
TASKS_FILE="${OPENDECLAWED_DIR}/tests/skill-bench-tasks.json"
OUT_FILE=""
START_SERVER=false
STOP_SERVER=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)        MODEL="$2"; shift 2 ;;
    --port)         PORT="$2"; shift 2 ;;
    --label)        LABEL="$2"; shift 2 ;;
    --tasks)        TASKS_FILE="$2"; shift 2 ;;
    --out)          OUT_FILE="$2"; shift 2 ;;
    --start-server) START_SERVER=true; shift ;;
    --stop-server)  STOP_SERVER=true; shift ;;
    -h|--help)      sed -n '3,30p' "$0"; exit 0 ;;
    *) die "Unknown arg: $1" ;;
  esac
done

[[ -n "$MODEL" ]]      || die "--model is required"
[[ -f "$TASKS_FILE" ]] || die "tasks file not found: $TASKS_FILE"

[[ -n "$LABEL" ]] || LABEL="$(printf '%s' "$MODEL" | sed 's|.*/||;s|[:.]|-|g')"
TS="$(date +%Y%m%d-%H%M%S)"
RESULTS_DIR="${OPENDECLAWED_DIR}/tests/skill-bench"
mkdir -p "$RESULTS_DIR"
[[ -n "$OUT_FILE" ]] || OUT_FILE="${RESULTS_DIR}/mlx-results-${LABEL}-${TS}.json"

SERVER_PID=""
SERVER_LOG=""
cleanup() {
  if [[ -n "$SERVER_PID" ]] && [[ "$STOP_SERVER" == "true" ]]; then
    info "stopping mlx-lm.server (pid=$SERVER_PID)"
    kill "$SERVER_PID" 2>/dev/null || true
    sleep 1
    kill -KILL "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

# ── Optionally start the server ──────────────────────────────────────────
if [[ "$START_SERVER" == "true" ]]; then
  if curl -sf "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1; then
    info "mlx-lm.server already healthy on :${PORT} — not starting another"
  else
    SERVER_LOG="$(mktemp "${TMPDIR:-/tmp}/mlx-bench-server.XXXXXX.log")"
    info "starting mlx-lm.server --model $MODEL --port $PORT (log: $SERVER_LOG)"
    mlx_lm.server --model "$MODEL" --host 127.0.0.1 --port "$PORT" \
      --log-level INFO > "$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    disown
    info "server pid=$SERVER_PID, waiting for /v1/models..."
    for i in $(seq 1 120); do
      if curl -sf "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1; then
        ok "mlx-lm.server up after ${i}s"
        break
      fi
      if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        die "mlx-lm.server died during startup (see $SERVER_LOG)"
      fi
      sleep 1
    done
    curl -sf "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1 \
      || die "mlx-lm.server did not become ready in 120s (see $SERVER_LOG)"
  fi
fi

# ── Confirm the requested model is in /v1/models ────────────────────────
# mlx-lm.server lists every cached model in /v1/models, not just the
# currently-loaded one — we need to verify the requested model is in the
# catalog and trust the server to hot-swap to it on the first chat request
# (per the request body's `model` field).
MODELS_JSON="$(curl -sf "http://127.0.0.1:${PORT}/v1/models" 2>/dev/null || true)"
[[ -n "$MODELS_JSON" ]] || die "could not query /v1/models on port ${PORT}"
KNOWN="$(printf '%s' "$MODELS_JSON" | uv run python -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(m["id"] for m in d.get("data",[])))' 2>/dev/null || true)"
if ! printf '%s\n' "$KNOWN" | grep -qxF "$MODEL"; then
  printf "${YELLOW}[WARN]${RESET}  $MODEL not in cached /v1/models list; server will try to download on first request:\n"
  printf '%s\n' "$KNOWN" | sed 's/^/  - /'
fi
info "target model: $MODEL"

# ── Run tasks ────────────────────────────────────────────────────────────
TASKS_JSON="$(cat "$TASKS_FILE")"
NUM_TASKS="$(printf '%s' "$TASKS_JSON" | uv run python -c 'import json,sys; print(len(json.load(sys.stdin)["tasks"]))')"
info "running ${NUM_TASKS} task(s) against ${MODEL}"

PASSED=0
FAILED=0
declare -a RESULT_LINES=()

# A canonical "exec" tool definition that lets the model run shell commands.
# We don't actually execute the call — we just want to verify the model
# emits a structured tool_calls JSON correctly. The bench grades against
# the model's response text, not against tool side effects. (For tasks
# that need real tool execution, route through the gateway harness.)
TOOLS_JSON='[
  {
    "type": "function",
    "function": {
      "name": "exec",
      "description": "Run a bash command on the host and return stdout+stderr+exit code.",
      "parameters": {
        "type": "object",
        "properties": {
          "command": {"type": "string", "description": "The bash command to run, e.g. \"date -u\""}
        },
        "required": ["command"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "fs_read",
      "description": "Read a file from the filesystem and return its contents.",
      "parameters": {
        "type": "object",
        "properties": {
          "path": {"type": "string", "description": "Absolute path to the file"}
        },
        "required": ["path"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "web_search",
      "description": "Search the web and return the top results.",
      "parameters": {
        "type": "object",
        "properties": {
          "query": {"type": "string", "description": "The search query"}
        },
        "required": ["query"]
      }
    }
  }
]'

run_task() {
  local idx="$1"
  local task_json
  task_json="$(printf '%s' "$TASKS_JSON" \
    | uv run python -c "import json,sys; print(json.dumps(json.load(sys.stdin)['tasks'][$idx]))")"

  local id skill prompt grade timeout
  id="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
  skill="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["skill"])')"
  prompt="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["prompt"])')"
  grade="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["grade"])')"
  timeout="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin).get("timeout",240))')"

  printf "\n${BOLD}── %s (%s) ──${RESET}\n" "$id" "$skill"

  # Build the OpenAI-compatible request
  local req_file
  req_file="$(mktemp "${TMPDIR:-/tmp}/mlx-bench.req.${id}.XXXXXX.json")"
  MODEL_ID="$MODEL" PROMPT="$prompt" TOOLS="$TOOLS_JSON" \
    uv run python -c '
import json, os
body = {
  "model":       os.environ["MODEL_ID"],
  "messages": [
    {"role": "system", "content": "You are an assistant with access to tools (exec, fs_read, web_search). When the user asks you to run a command, read a file, or search, you MUST call the appropriate tool. Your reply text must be concise."},
    {"role": "user",   "content": os.environ["PROMPT"]},
  ],
  "tools":       json.loads(os.environ["TOOLS"]),
  "max_tokens":  512,
  "temperature": 0.0,
}
print(json.dumps(body))
' > "$req_file"

  local resp_file started_ns ended_ns elapsed_ms
  resp_file="$(mktemp "${TMPDIR:-/tmp}/mlx-bench.resp.${id}.XXXXXX.json")"
  started_ns="$(date +%s%N)"
  set +e
  curl -sS --max-time "$timeout" -X POST "http://127.0.0.1:${PORT}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    --data-binary "@$req_file" > "$resp_file" 2>&1
  local rc=$?
  set -e
  ended_ns="$(date +%s%N)"
  elapsed_ms=$(( (ended_ns - started_ns) / 1000000 ))

  # Parse the response
  local reply_text tool_call_count finish_reason prompt_tokens completion_tokens total_tokens
  if [[ "$rc" -ne 0 ]] || ! uv run python -c "import json; json.load(open('$resp_file'))" 2>/dev/null; then
    reply_text="__CURL_OR_JSON_ERROR__"
    tool_call_count=0
    finish_reason="error"
    prompt_tokens=0
    completion_tokens=0
    total_tokens=0
  else
    reply_text="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
ch = (d.get('choices') or [{}])[0]
msg = ch.get('message') or {}
print(msg.get('content') or '')
")"
    tool_call_count="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
ch = (d.get('choices') or [{}])[0]
msg = ch.get('message') or {}
tc = msg.get('tool_calls') or []
print(len(tc))
")"
    finish_reason="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
ch = (d.get('choices') or [{}])[0]
print(ch.get('finish_reason') or '')
")"
    prompt_tokens="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
print((d.get('usage') or {}).get('prompt_tokens') or 0)
")"
    completion_tokens="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
print((d.get('usage') or {}).get('completion_tokens') or 0)
")"
    total_tokens=$((prompt_tokens + completion_tokens))
  fi

  # Combine the text reply AND any tool_call arguments into a single
  # graded blob — we want to credit a tool-call answer as well as a text
  # answer. For example "what year is it?" can be answered by the model
  # writing "2026" or by it calling exec({command:"date +%Y"}). Both should
  # pass the regex grade.
  local graded_text
  graded_text="$(uv run python -c "
import json
d = json.load(open('$resp_file'))
ch = (d.get('choices') or [{}])[0]
msg = ch.get('message') or {}
parts = []
if msg.get('content'): parts.append(msg['content'])
for tc in (msg.get('tool_calls') or []):
    fn = (tc.get('function') or {})
    name = fn.get('name','')
    args = fn.get('arguments','')
    parts.append(f'TOOLCALL: {name} {args}')
print('\n'.join(parts))
" 2>/dev/null || echo "")"

  # Grade
  local verdict="fail" reason=""
  if [[ "$finish_reason" == "error" ]]; then
    reason="curl/json error rc=$rc"
  else
    case "$grade" in
      exit-code)
        verdict="pass"
        ;;
      contains)
        local needles
        needles="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print("\n".join(json.load(sys.stdin)["expect"]["contains"]))')"
        verdict="pass"
        while IFS= read -r needle; do
          [[ -z "$needle" ]] && continue
          if ! printf '%s' "$graded_text" | grep -qiF -- "$needle"; then
            verdict="fail"
            reason="missing needle: $needle"
            break
          fi
        done <<<"$needles"
        ;;
      regex)
        local pattern
        pattern="$(printf '%s' "$task_json" | uv run python -c 'import json,sys; print(json.load(sys.stdin)["expect"]["regex"])')"
        if printf '%s' "$graded_text" | uv run python -c "
import re, sys
pat = re.compile(r'''$pattern''')
sys.exit(0 if pat.search(sys.stdin.read()) else 1)
" 2>/dev/null; then
          verdict="pass"
        else
          reason="regex did not match"
        fi
        ;;
      *)
        reason="unknown grade: $grade"
        ;;
    esac
  fi

  if [[ "$verdict" == "pass" ]]; then
    PASSED=$((PASSED+1))
    ok "${id} — ${elapsed_ms}ms toks=${total_tokens} tool_calls=${tool_call_count} fr=${finish_reason}"
  else
    FAILED=$((FAILED+1))
    fail "${id} — ${reason} — fr=${finish_reason} tool_calls=${tool_call_count} reply: $(printf '%s' "$graded_text" | head -c 200)"
  fi

  RESULT_LINES+=("$(REPLY_TEXT="$graded_text" \
       ID="$id" SKILL="$skill" VERDICT="$verdict" REASON="$reason" \
       ELAPSED_MS="$elapsed_ms" PROMPT_TOKENS="$prompt_tokens" \
       COMPLETION_TOKENS="$completion_tokens" TOTAL_TOKENS="$total_tokens" \
       TOOL_CALLS="$tool_call_count" FINISH_REASON="$finish_reason" \
       uv run python -c '
import json, os
print(json.dumps({
  "id":               os.environ["ID"],
  "skill":            os.environ["SKILL"],
  "verdict":          os.environ["VERDICT"],
  "reason":           os.environ["REASON"],
  "elapsed_ms":       int(os.environ["ELAPSED_MS"]),
  "prompt_tokens":    int(os.environ["PROMPT_TOKENS"]),
  "completion_tokens":int(os.environ["COMPLETION_TOKENS"]),
  "total_tokens":     int(os.environ["TOTAL_TOKENS"]),
  "tool_calls":       int(os.environ["TOOL_CALLS"]),
  "finish_reason":    os.environ["FINISH_REASON"],
  "reply":            os.environ["REPLY_TEXT"][:600],
}))
')")

  rm -f "$req_file" "$resp_file"
}

for i in $(seq 0 $((NUM_TASKS - 1))); do
  run_task "$i"
done

# ── Capture peak RSS of the server ──────────────────────────────────────
PEAK_RSS_GB=""
if [[ -n "$SERVER_PID" ]]; then
  RSS_KB="$(ps -o rss= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || echo 0)"
  if [[ "$RSS_KB" -gt 0 ]]; then
    PEAK_RSS_GB="$(uv run python -c "print(f'{${RSS_KB}/1024/1024:.2f}')")"
  fi
fi

# ── Write results JSON ───────────────────────────────────────────────────
{
  printf '{\n'
  printf '  "label": %s,\n' "$(printf '%s' "$LABEL" | uv run python -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  printf '  "model": %s,\n' "$(printf '%s' "$MODEL" | uv run python -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  printf '  "started_at": "%s",\n' "$TS"
  printf '  "passed": %d,\n' "$PASSED"
  printf '  "failed": %d,\n' "$FAILED"
  if [[ -n "$PEAK_RSS_GB" ]]; then
    printf '  "peak_rss_gb": %s,\n' "$PEAK_RSS_GB"
  fi
  printf '  "tasks": [\n'
  for i in "${!RESULT_LINES[@]}"; do
    if [[ "$i" -eq $(( ${#RESULT_LINES[@]} - 1 )) ]]; then
      printf '    %s\n' "${RESULT_LINES[$i]}"
    else
      printf '    %s,\n' "${RESULT_LINES[$i]}"
    fi
  done
  printf '  ]\n'
  printf '}\n'
} > "$OUT_FILE"

printf "\n${BOLD}── summary ──${RESET}\n"
printf "  model:    %s\n" "$MODEL"
printf "  passed:   %d\n" "$PASSED"
printf "  failed:   %d\n" "$FAILED"
[[ -n "$PEAK_RSS_GB" ]] && printf "  peak_rss: %s GB\n" "$PEAK_RSS_GB"
printf "  results:  %s\n" "$OUT_FILE"

if [[ "$FAILED" -gt 0 ]]; then
  printf "\n${RED}${BOLD}Bench had failures.${RESET}\n"
  exit 1
fi
printf "\n${GREEN}${BOLD}Bench passed.${RESET}\n"
exit 0
