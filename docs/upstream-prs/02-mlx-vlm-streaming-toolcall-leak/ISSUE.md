# Streaming `/v1/chat/completions` leaks raw `<|tool_call>…<tool_call|>` markup as content deltas

## Summary

`mlx_vlm/server.py`'s streaming chat-completions handler forwards **every**
generated text chunk to the client as a `delta.content` SSE event, including
the raw tool-call framing markup (`<|tool_call>call:name{...}<tool_call|>`)
that the tool parser is expected to consume. Once the stream finishes, the
server *also* calls `process_tool_calls(...)` on the accumulated output and
emits parsed `tool_calls` in the final SSE chunk. OpenAI-compatible clients
that accumulate `delta.content` into `message.content` then see both the raw
markup in `content` *and* the parsed calls in `tool_calls`, which is an
impossible state under the OpenAI schema and which most clients resolve by
trusting the `content`. The non-streaming path handles this correctly via
`process_tool_calls(..., remaining_text=...)`, so the bug is specific to the
streaming branch.

## Environment

- `mlx-vlm` **0.4.4** (installed via `uv tool install mlx-vlm==0.4.4`).
- `mlx-lm` bundled dependency providing `mlx_lm.tool_parsers.gemma4`.
- Python 3.13.
- Hardware: Apple M4 Pro Mac Mini, 24 GB unified memory.
- macOS 14.7.
- Model: `mlx-community/gemma-4-26b-a4b-it-4bit`.
- Server flags: `--host 127.0.0.1 --port 11435 --kv-bits 3 --kv-quant-scheme turboquant`.

## Steps to reproduce

```sh
uv tool install mlx-vlm==0.4.4
mlx_vlm.server \
  --model mlx-community/gemma-4-26b-a4b-it-4bit \
  --host 127.0.0.1 --port 11435 \
  --kv-bits 3 --kv-quant-scheme turboquant &

curl -sS -N http://127.0.0.1:11435/v1/chat/completions \
  -H 'content-type: application/json' \
  -d '{
    "model": "mlx-community/gemma-4-26b-a4b-it-4bit",
    "messages": [
      {"role": "system", "content": "You are a helpful assistant with access to a shell."},
      {"role": "user", "content": "Run `echo hello` via exec."}
    ],
    "tools": [{
      "type": "function",
      "function": {
        "name": "exec",
        "description": "run a shell command",
        "parameters": {
          "type": "object",
          "properties": {"command": {"type": "string"}},
          "required": ["command"]
        }
      }
    }],
    "stream": true
  }'
```

## Expected behaviour

The stream should deliver any pre-tool-call natural-language content as
`delta.content`, suppress content deltas from the tool-call marker onwards,
and emit the parsed tool call in the final SSE chunk's `delta.tool_calls`.
The accumulated `content` a naive client would build by concatenating
deltas should be either empty or a clean natural-language preamble — **no
raw `<|tool_call>…` markup should ever appear in `content`**.

This matches the non-streaming path of the same endpoint, which correctly
splits `output_text` into `remaining_text` (pre-marker) and a parsed
`tool_calls` list via `process_tool_calls(..., remaining_text=...)`.

Equivalent clean output from the same server against the same prompt,
`stream: false`:

```json
{
  "finish_reason": "stop",
  "message": {
    "content": "",
    "tool_calls": [{
      "function": {
        "name": "exec",
        "arguments": "{\"command\": \"echo hello\"}"
      }
    }]
  }
}
```

## Actual behaviour

The stream emits the raw tool-call framing as content deltas. Accumulated
`content` ends up looking like (verbatim, reconstructed from our gateway
debug logs on 2026-04-10):

```
<|tool_call>call:exec{command: <|"|>echo hello<|"|>}<tool_call|>
```

*and* the final SSE chunk also contains the parsed tool call:

```json
{
  "choices": [{
    "finish_reason": "stop",
    "delta": {
      "role": "assistant",
      "content": "",
      "tool_calls": [{
        "function": {
          "name": "exec",
          "arguments": "{\"command\": \"echo hello\"}"
        }
      }]
    }
  }]
}
```

OpenAI-compatible clients see both, trust the raw `content` because it
arrived first as a series of deltas, and either (a) display the raw
`<|tool_call>...` markup to the user, or (b) fail to dispatch the tool call
because their state machine concludes the model produced a "text" response.

In our case — the OpenClaw agent gateway routing to `mlx_vlm.server` —
the gateway's OpenAI-compatible client treated the accumulated content as
the assistant's final message, ignored the `tool_calls` field on the
terminal chunk, and logged the turn as "no tool call produced". The agent
then looped trying to re-issue the request until its global turn timeout
tripped.

## Workaround

We carry a local patch in OpenDeclawed that adds a `suppress_content` flag
to the streaming loop. When the accumulated `output_text` contains
`tool_module.tool_call_start` (for Gemma 4 that's `<|tool_call>`), we stop
yielding `delta.content` events for the rest of the stream. The terminal
chunk with parsed `tool_calls` is unchanged. Patch is applied in-place by
[`scripts/apply-mlx-patches.sh`](https://github.com/openclaw/opendeclawed/blob/main/scripts/apply-mlx-patches.sh);
the diff is attached to this issue's accompanying PR.

## Proposed fix

Detect the tool-call start marker mid-stream and suppress further content
deltas. Specifically, in the `stream_generator` coroutine in
`mlx_vlm/server.py` (around L1134–L1195 in 0.4.4):

1. Before the main `for chunk in token_iterator` loop, resolve the
   tool-call start marker from the active tool parser module:
   ```python
   tc_start = (
       tool_module.tool_call_start
       if tool_parser_type is not None and hasattr(tool_module, "tool_call_start")
       else None
   )
   suppress_content = False
   ```
2. Inside the loop, after accumulating `output_text`, flip the flag when
   the marker first appears:
   ```python
   if tc_start and tc_start in output_text:
       suppress_content = True
   if suppress_content:
       continue  # still updated usage_stats before this point
   ```
3. The terminal chunk that emits parsed `tool_calls` is already correct —
   no changes there.

Alternative approaches and their trade-offs are discussed in the
accompanying PR description. Short version: buffering the rest and
emitting a trimmed `delta.content` that contains only the pre-marker text
is cleaner, but requires more surgery and a design decision from the
maintainer about whether streaming should ever emit partial pre-marker
content.
