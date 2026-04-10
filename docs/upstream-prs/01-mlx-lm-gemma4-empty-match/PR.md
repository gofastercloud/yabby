# fix(gemma4): return `[]` instead of raising on empty tool-call match

## Summary

`mlx_lm/tool_parsers/gemma4.py::parse_tool_call` currently raises
`ValueError("No function provided.")` whenever the `call:name{...}` regex
finds zero matches. In practice this fires on every plain-text reply when
the request had `tools=[…]` attached, because the server's framing
heuristics still route the output through `parse_tool_call`. The exception
propagates out of the `mlx_vlm.server` / `mlx_lm.server` streaming handler,
drops the client connection, and manifests as an opaque timeout in
downstream OpenAI-compatible clients.

This PR makes `parse_tool_call` return `[]` on no-match, wraps per-match
parsing in a narrow `try`/`except` so one malformed `call:` snippet can't
kill the whole response, and drops the asymmetric "return a dict if there's
exactly one match, a list otherwise" branch.

## Motivation

Every other parser in `mlx_lm/tool_parsers/` (`glm47`, `mistral`,
`qwen3_coder`, `kimi_k2`, `longcat`, `minimax_m2`, `pythonic`) returns a
list and handles no-match as "no tool calls, here's an empty list". The
`gemma4` parser is the outlier, and its outlier behaviour is a real bug:

1. **The HTTP server path doesn't catch it.** `mlx_vlm/server.py` calls
   `process_tool_calls(...)` after the stream finishes, which calls
   `parse_tool_call(...)`; if the parser raises, the stream_generator
   coroutine exits via `except Exception`, logs the error, and writes an
   `{"error": "No function provided."}` SSE frame. Most OpenAI-compatible
   clients don't have a code path for a trailing `error` frame and treat
   the stream as a dropped connection, eventually hitting their idle
   timeout.
2. **It fires on the common case.** Any request with `tools=[…]` where the
   model decides to answer in plain text triggers it — this is the
   *expected* behaviour for a tool-using agent, not an edge case.
3. **The asymmetric return type is footgun-shaped.** Callers have to
   check `isinstance(result, list)` to handle "one call" vs "many calls"
   vs "error", which is why `process_tool_calls` in `mlx_vlm/utils.py`
   already wraps the return value into `{"calls": ...}` and assumes a
   list. Returning a list unconditionally lets the call-site drop a layer
   of defensive code.

## Changes

- `mlx_lm/tool_parsers/gemma4.py`:
  - `parse_tool_call` now returns `[]` when no `call:name{...}` matches are
    found, instead of raising `ValueError`.
  - Individual match parsing is wrapped in `try`/`except (ValueError,
    json.JSONDecodeError)` so a single malformed match is skipped rather
    than aborting the whole list. This matches the defensive pattern in
    `mlx_lm/tool_parsers/mistral.py`.
  - Removed the `len(matches) == 1` special case — `parse_tool_call` now
    always returns a list.

No other files touched. No new dependencies. ~8 lines added, ~5 removed.

## Test plan

- [ ] Unit: `parse_tool_call("Sure, I'll do that for you.")` returns `[]`.
- [ ] Unit: `parse_tool_call("<|tool_call>call:exec{command: <|\"|>ls<|\"|>}<tool_call|>")`
      returns `[{"name": "exec", "arguments": {"command": "ls"}}]`.
- [ ] Unit: `parse_tool_call("<|tool_call>call:exec{<garbage>}<tool_call|> and also call:echo{text: <|\"|>hi<|\"|>}")`
      returns `[{"name": "echo", "arguments": {"text": "hi"}}]` (malformed
      match is skipped, valid one is kept).
- [ ] Integration: `curl` the running `mlx_vlm.server` with a
      plain-text-eliciting prompt + `tools=[exec]` and confirm the response
      is a normal chat-completion with `finish_reason: "stop"` and
      `content != ""`, not a dropped stream.
- [ ] Regression: re-run the upstream test suite (`uv run pytest`) — no
      existing tests cover this path, so nothing should break.

## Backwards compatibility

- **Return type changes from `dict | list[dict]` to `list[dict]` in the
  single-match case.** Any caller that was relying on "if exactly one call,
  I get a dict; otherwise I get a list" will need to unwrap. The only
  in-tree caller is `mlx_vlm/utils.py::process_tool_calls`, which already
  handles both shapes by wrapping in `{"calls": ...}`, so this is a no-op
  for the server path. External callers using the parser directly will
  need a one-line update.
- **`ValueError("No function provided.")` no longer raised.** Any caller
  explicitly catching that exception will need to check for an empty list
  instead. No in-tree callers do this.

If strict backwards compatibility is preferred, the list-normalisation
change can be dropped from this PR and applied separately — the `raise` →
`return []` fix alone is enough to stop the HTTP handler from dying.

## Related issues

- Filed as issue #(TBD) — "`gemma4` tool parser raises
  `ValueError('No function provided.')` on empty match, killing the HTTP
  connection".
- Introduced by #1105 ("gemma4 tool parser", merged 2026-04-05).
- Discovered downstream during the OpenDeclawed migration from Ollama to
  `mlx_vlm.server` on 2026-04-10, see
  https://github.com/openclaw/opendeclawed/blob/main/tests/skill-bench/RECOMMENDATION-2026-04-10.md
  for the full debugging story.
