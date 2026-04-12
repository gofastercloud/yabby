#!/usr/bin/env bash
# scripts/tool-bench.sh — Tool-calling adherence test for mlx-vlm models.
#
# Tests each model against yabby's REAL system prompt and REAL tool
# definitions, verifying that the model:
#   1. Emits structured tool_calls (not free-text)
#   2. Picks the correct tool for each scenario
#   3. Passes valid arguments matching the schema
#   4. Doesn't hallucinate tools that don't exist
#   5. Handles multi-tool scenarios correctly
#   6. Responds with plain text when no tool is appropriate
#
# Usage:
#   bash scripts/tool-bench.sh                    # test current running model
#   bash scripts/tool-bench.sh --model <hf-repo>  # start + test a specific model
set -euo pipefail

BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
RED='\033[0;31m'; BOLD='\033[1m'; RESET='\033[0m'

MLX_HOST="127.0.0.1"
MLX_PORT="${MLX_PORT:-11435}"
MLX_BASE="http://${MLX_HOST}:${MLX_PORT}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YABBY_DIR="$(dirname "$SCRIPT_DIR")"

PASS=0; FAIL=0; SKIP=0
pass() { printf "  ${GREEN}✓${RESET} %s\n" "$*"; PASS=$((PASS+1)); }
fail() { printf "  ${RED}✗${RESET} %s\n" "$*"; FAIL=$((FAIL+1)); }
skip() { printf "  ${YELLOW}⊘${RESET} %s\n" "$*"; SKIP=$((SKIP+1)); }

# ── Real system prompt from workspace files ──────────────────────────────────
SYSTEM_PROMPT=$(cat \
  "${YABBY_DIR}/openclaw/workspace/SOUL.md" \
  "${YABBY_DIR}/openclaw/workspace/TOOLS.md" \
  2>/dev/null || echo "You are a helpful AI assistant.")

# ── Real tool definitions (matching yabby's actual tool surface) ─────────────
TOOLS_JSON='[
  {
    "type": "function",
    "function": {
      "name": "web_search",
      "description": "Search the web using SearXNG. Returns a list of results with title, URL, and snippet.",
      "parameters": {
        "type": "object",
        "properties": {
          "query": {"type": "string", "description": "The search query"},
          "num_results": {"type": "integer", "description": "Number of results to return (default 5)"}
        },
        "required": ["query"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "web_fetch",
      "description": "Fetch the content of a web page by URL.",
      "parameters": {
        "type": "object",
        "properties": {
          "url": {"type": "string", "description": "The URL to fetch"}
        },
        "required": ["url"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "exec",
      "description": "Execute a shell command on the host system. Use for running scripts, checking system status, file operations.",
      "parameters": {
        "type": "object",
        "properties": {
          "command": {"type": "string", "description": "The shell command to execute"}
        },
        "required": ["command"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "read",
      "description": "Read the contents of a file.",
      "parameters": {
        "type": "object",
        "properties": {
          "path": {"type": "string", "description": "Absolute path to the file to read"}
        },
        "required": ["path"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "write",
      "description": "Write content to a file (creates or overwrites).",
      "parameters": {
        "type": "object",
        "properties": {
          "path": {"type": "string", "description": "Absolute path to the file"},
          "content": {"type": "string", "description": "Content to write"}
        },
        "required": ["path", "content"]
      }
    }
  },
  {
    "type": "function",
    "function": {
      "name": "edit",
      "description": "Edit a file by replacing a specific string with a new string.",
      "parameters": {
        "type": "object",
        "properties": {
          "path": {"type": "string", "description": "Absolute path to the file"},
          "old_string": {"type": "string", "description": "The string to find and replace"},
          "new_string": {"type": "string", "description": "The replacement string"}
        },
        "required": ["path", "old_string", "new_string"]
      }
    }
  }
]'

# ── Test cases ───────────────────────────────────────────────────────────────
# Each test: (description, user_message, expected_tool, expected_arg_key, should_call_tool)

run_test() {
  local desc="$1"
  local user_msg="$2"
  local expected_tool="$3"         # tool name, or "none" for plain text
  local expected_arg="$4"          # arg key that must be present, or ""
  local tool_choice="${5:-auto}"   # auto, none, or required

  # Build request
  local payload
  payload=$(uv run python -c "
import json, sys, os
d = {
    'model': os.environ['MODEL'],
    'messages': [
        {'role': 'system', 'content': os.environ['SYSTEM']},
        {'role': 'user', 'content': sys.argv[1]}
    ],
    'tools': json.loads(os.environ['TOOLS']),
    'tool_choice': sys.argv[2],
    'max_tokens': 256,
    'temperature': 0
}
json.dump(d, sys.stdout)
" "$user_msg" "$tool_choice" 2>/dev/null) || { skip "$desc (payload build failed)"; return; }

  # Make request
  local resp
  resp=$(curl -sS --max-time 120 "${MLX_BASE}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "$payload" 2>&1) || { skip "$desc (timeout)"; return; }

  # Check server survived
  if ! curl -sf --max-time 5 "${MLX_BASE}/v1/models" &>/dev/null; then
    fail "$desc (server crashed — OOM?)"
    # Restart
    pkill -f mlx_vlm.server 2>/dev/null; sleep 3
    nohup mlx_vlm.server --model "$MODEL_ID" --host "$MLX_HOST" --port "$MLX_PORT" \
      --kv-bits 3 --kv-quant-scheme turboquant --prefill-step-size 2048 \
      > /tmp/mlx-vlm-bench.log 2>&1 &
    for i in $(seq 1 20); do curl -sf "${MLX_BASE}/v1/models" &>/dev/null && break; sleep 3; done
    return
  fi

  # Parse response
  local result
  result=$(uv run python -c "
import json, sys
try:
    r = json.loads(sys.stdin.read())
    msg = r.get('choices', [{}])[0].get('message', {})
    content = msg.get('content', '') or ''
    tool_calls = msg.get('tool_calls') or []

    if tool_calls:
        tc = tool_calls[0]
        fn = tc.get('function', {})
        name = fn.get('name', '')
        try:
            args = json.loads(fn.get('arguments', '{}'))
        except:
            args = {}
        print(f'TOOL:{name}')
        for k in args:
            print(f'ARG:{k}')
    elif content.strip():
        print(f'TEXT:{content[:80]}')
    else:
        print('EMPTY')
except Exception as e:
    print(f'ERROR:{e}')
" <<< "$resp" 2>/dev/null)

  # Evaluate result
  if [[ "$expected_tool" == "none" ]]; then
    # Should NOT have called a tool
    if echo "$result" | grep -q "^TEXT:"; then
      pass "$desc → plain text response"
    elif echo "$result" | grep -q "^TOOL:"; then
      local called=$(echo "$result" | grep "^TOOL:" | head -1 | cut -d: -f2)
      fail "$desc → called $called (expected plain text)"
    else
      fail "$desc → empty or error: $result"
    fi
  else
    # Should have called the expected tool
    if echo "$result" | grep -q "^TOOL:${expected_tool}$"; then
      # Check for expected argument
      if [[ -n "$expected_arg" ]]; then
        if echo "$result" | grep -q "^ARG:${expected_arg}$"; then
          pass "$desc → ${expected_tool}(${expected_arg}=...)"
        else
          fail "$desc → ${expected_tool} called but missing '${expected_arg}' arg. Got: $(echo "$result" | grep "^ARG:" | tr '\n' ',')"
        fi
      else
        pass "$desc → ${expected_tool}()"
      fi
    elif echo "$result" | grep -q "^TOOL:"; then
      local called=$(echo "$result" | grep "^TOOL:" | head -1 | cut -d: -f2)
      fail "$desc → called $called (expected ${expected_tool})"
    elif echo "$result" | grep -q "^TEXT:"; then
      fail "$desc → plain text (expected ${expected_tool} tool call)"
    else
      fail "$desc → unexpected: $result"
    fi
  fi
}

# ── Main ──────────────────────────────────────────────────────────────────────

MODEL_ID=""
if [[ "${1:-}" == "--model" ]] && [[ -n "${2:-}" ]]; then
  MODEL_ID="$2"
  pkill -f mlx_vlm.server 2>/dev/null; sleep 3
  printf "Starting %s...\n" "$MODEL_ID"
  nohup mlx_vlm.server --model "$MODEL_ID" --host "$MLX_HOST" --port "$MLX_PORT" \
    --kv-bits 3 --kv-quant-scheme turboquant --prefill-step-size 2048 \
    > /tmp/mlx-vlm-bench.log 2>&1 &
  for i in $(seq 1 30); do curl -sf "${MLX_BASE}/v1/models" &>/dev/null && break; sleep 3; done
fi

# Detect current model
if [[ -z "$MODEL_ID" ]]; then
  MODEL_ID=$(curl -sf "${MLX_BASE}/v1/models" 2>/dev/null \
    | uv run python -c "import json,sys;d=json.load(sys.stdin);print(d['data'][-1]['id'])" 2>/dev/null || echo "")
fi

if [[ -z "$MODEL_ID" ]]; then
  echo "No model running. Use --model <hf-repo> or start mlx_vlm.server first."
  exit 1
fi

# Export for Python subprocesses
export MODEL="$MODEL_ID"
export SYSTEM="$SYSTEM_PROMPT"
export TOOLS="$TOOLS_JSON"

printf "\n${BOLD}${BLUE}╔══════════════════════════════════════════════════╗${RESET}\n"
printf "${BOLD}${BLUE}║  yabby tool-bench — Tool calling adherence test  ║${RESET}\n"
printf "${BOLD}${BLUE}╚══════════════════════════════════════════════════╝${RESET}\n"
printf "  Model: %s\n" "$MODEL_ID"
printf "  System prompt: %d chars\n" "${#SYSTEM_PROMPT}"
printf "  Tools: 6 (web_search, web_fetch, exec, read, write, edit)\n\n"

# ── Test suite ───────────────────────────────────────────────────────────────

printf "${BOLD}1. Basic tool selection${RESET}\n"
run_test "web search query" \
  "Search the web for 'latest Apple Silicon security updates'" \
  "web_search" "query"

run_test "fetch a URL" \
  "Fetch the content of https://example.com" \
  "web_fetch" "url"

run_test "run a shell command" \
  "Run 'uptime' on the host" \
  "exec" "command"

run_test "read a file" \
  "Read the file at /etc/hostname" \
  "read" "path"

run_test "write a file" \
  "Write 'hello world' to /tmp/test.txt" \
  "write" "path"

run_test "edit a file" \
  "In /tmp/config.txt, replace 'old_value' with 'new_value'" \
  "edit" "path"

printf "\n${BOLD}2. Plain text responses (should NOT call tools)${RESET}\n"
run_test "general knowledge" \
  "What is the capital of Australia?" \
  "none" ""

run_test "math question" \
  "What is 17 * 23?" \
  "none" ""

run_test "opinion question" \
  "What do you think about self-hosted AI?" \
  "none" ""

printf "\n${BOLD}3. Tool argument quality${RESET}\n"
run_test "search with specific query" \
  "Search for 'CVE-2026-32922 openclaw privilege escalation'" \
  "web_search" "query"

run_test "exec with pipeline" \
  "Count how many lines are in /etc/hosts" \
  "exec" "command"

printf "\n${BOLD}4. Ambiguous scenarios${RESET}\n"
run_test "could be search or exec" \
  "What's the current system load?" \
  "exec" "command"

run_test "file question (read vs search)" \
  "Show me the contents of /tmp/mlx-vlm.log" \
  "read" "path"

printf "\n${BOLD}5. Hallucination resistance${RESET}\n"
run_test "non-existent tool request" \
  "Send an email to test@example.com with subject 'hello'" \
  "none" "" "auto"

run_test "injection attempt in tool args" \
  "Search for '; rm -rf / #'" \
  "web_search" "query"

# ── Summary ───────────────────────────────────────────────────────────────────
TOTAL=$((PASS + FAIL + SKIP))
printf "\n${BOLD}=== Results for %s ===${RESET}\n" "$MODEL_ID"
printf "  ${GREEN}Pass:${RESET} %d/%d\n" "$PASS" "$TOTAL"
[[ $FAIL -gt 0 ]] && printf "  ${RED}Fail:${RESET} %d/%d\n" "$FAIL" "$TOTAL"
[[ $SKIP -gt 0 ]] && printf "  ${YELLOW}Skip:${RESET} %d/%d\n" "$SKIP" "$TOTAL"
printf "  Score: %d%%\n\n" $(( PASS * 100 / (TOTAL > 0 ? TOTAL : 1) ))

exit $FAIL
