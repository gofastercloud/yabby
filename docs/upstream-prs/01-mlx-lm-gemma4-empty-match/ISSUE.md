# `gemma4` tool parser raises `ValueError("No function provided.")` on empty match, killing the HTTP connection

## Summary

`mlx_lm/tool_parsers/gemma4.py::parse_tool_call` raises
`ValueError("No function provided.")` whenever the regex for
`call:name{...}` finds zero matches in the model output. In the HTTP server
path this exception propagates out of the response handler and drops the
client connection mid-stream, which downstream OpenAI-compatible clients
observe as a request timeout rather than as a clean "no tool calls" result.
All the other tool parsers in `mlx_lm/tool_parsers/` (glm47, mistral,
qwen3_coder, kimi_k2, …) return `[]` on no-match rather than raising, so the
`gemma4` parser's behaviour is inconsistent with the rest of the codebase as
well as broken in practice.

## Environment

- `mlx-lm` **v0.31.2** (installed via `uv tool install mlx-vlm==0.9.0`,
  which bundles `mlx-lm` as a dependency; the parser is also present in a
  direct `uv tool install mlx-lm==0.31.2`).
- `mlx-vlm` 0.9.0 (for the server — same parser codepath via
  `mlx_lm.tool_parsers`).
- Python 3.13.
- Hardware: Apple M4 Pro Mac Mini, 24 GB unified memory.
- macOS 14.7.
- Model: `mlx-community/gemma-4-26b-a4b-it-4bit`.
- Server flags: `--host 127.0.0.1 --port 11435 --kv-bits 3 --kv-quant-scheme turboquant`.

## Steps to reproduce

The bug triggers any time Gemma 4 emits text that the server's tool-call
framing heuristics classify as "maybe a tool call" but that doesn't contain
a complete `call:name{...}` pattern — e.g. when the model answers with plain
text while the request has `tools=[…]` attached, or when generation is
truncated mid-call.

Minimal repro with a direct unit-test style call (no server needed):

```python
from mlx_lm.tool_parsers.gemma4 import parse_tool_call
parse_tool_call("Sure, I'll do that for you.")
```

Expected: returns `[]`.
Actual: raises `ValueError: No function provided.`

Server-level repro:

```sh
uv tool install mlx-vlm==0.9.0
mlx_vlm.server \
  --model mlx-community/gemma-4-26b-a4b-it-4bit \
  --host 127.0.0.1 --port 11435 \
  --kv-bits 3 --kv-quant-scheme turboquant &

# Send a chat request with tools attached but a prompt that is almost
# certain to elicit a plain-text response rather than a tool call:
curl -sS -N http://127.0.0.1:11435/v1/chat/completions \
  -H 'content-type: application/json' \
  -d '{
    "model": "mlx-community/gemma-4-26b-a4b-it-4bit",
    "messages": [{"role":"user","content":"Say hi in plain text."}],
    "tools": [{"type":"function","function":{
      "name":"exec","description":"run a shell command",
      "parameters":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}
    }}],
    "stream": false
  }'
```

## Expected behaviour

The server returns a normal chat-completion response with
`choices[0].message.content` set and `tool_calls` either absent or an empty
list. Downstream OpenAI-compatible clients treat the response as a plain
assistant message.

## Actual behaviour

The server's streaming path logs the exception and drops the connection.
From the `mlx_vlm.server` stderr (verbatim, captured on 2026-04-10 during
the OpenDeclawed migration):

```
Error during stream generation: No function provided.
Traceback (most recent call last):
  File ".../mlx_vlm/server.py", line 1197, in stream_generator
    tool_calls = process_tool_calls(
                 ^^^^^^^^^^^^^^^^^^^
  File ".../mlx_vlm/utils.py", line ..., in process_tool_calls
    return {"calls": tool_module.parse_tool_call(model_output, tools)}
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
  File ".../mlx_lm/tool_parsers/gemma4.py", line 50, in parse_tool_call
    raise ValueError("No function provided.")
ValueError: No function provided.
```

Downstream, OpenClaw's HTTP client sees the dropped stream as an idle
timeout (we were running `idleTimeoutSeconds: 300`) and reports
`context deadline exceeded` after 5 minutes instead of a clean "no tool
calls" result, which is how we initially noticed this bug — tool-less
replies hung the whole agent turn.

## Workaround

We carry a local patch in OpenDeclawed that rewrites `parse_tool_call` to
return `[]` on no-match, and to catch `ValueError`/`json.JSONDecodeError`
on individual matches so one bad match can't poison the whole list. The
patch is applied in-place against the `uv tool install`-ed package copy
via [`scripts/apply-mlx-patches.sh`](https://github.com/openclaw/opendeclawed/blob/main/scripts/apply-mlx-patches.sh).
The diff is in this PR (see below).

## Proposed fix

Two small changes to `mlx_lm/tool_parsers/gemma4.py`:

1. In `parse_tool_call`, replace
   ```python
   if not matches:
       raise ValueError("No function provided.")
   ```
   with
   ```python
   if not matches:
       return []
   ```
2. Wrap the per-match `_parse_single` call in a `try`/`except
   (ValueError, json.JSONDecodeError)` that skips malformed matches rather
   than failing the whole list. This mirrors the defensive style used in
   `mlx_lm/tool_parsers/mistral.py`.
3. Drop the "one match vs. many matches" branch and always return a list —
   the single-match special case adds no value and introduces an asymmetric
   return type (`dict | list[dict]`) which every caller has to handle.

The proposed fix brings `gemma4.py` into line with the other parsers in
the same directory — none of them raise on no-match, and all return a list.
