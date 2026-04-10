# fix(server): suppress streaming content deltas after tool-call start marker

## Summary

In the streaming `/v1/chat/completions` handler, stop forwarding raw
`delta.content` chunks once the active tool parser's `tool_call_start`
marker appears in the accumulated output. The terminal SSE chunk continues
to emit parsed `tool_calls`, matching the behaviour of the non-streaming
path.

Without this change, clients that accumulate `delta.content` into
`message.content` see both the raw `<|tool_call>call:…<tool_call|>` framing
markup *and* a parsed `tool_calls` field in the final chunk — an impossible
state under the OpenAI schema, which most clients resolve incorrectly by
trusting `content` and dropping `tool_calls`.

## Motivation

`mlx_vlm.server`'s non-streaming path already handles this correctly: it
runs the full generation, splits `output_text` via
`process_tool_calls(..., remaining_text=...)`, and returns
`message.content = remaining_text` (the pre-marker prose) plus
`message.tool_calls = parsed_calls`. The streaming path in 0.9.0 instead
forwards **every** chunk of `output_text` to the client as `delta.content`
and then tacks on parsed `tool_calls` in the terminal chunk. The two paths
disagree on the wire format for the same inputs.

Concretely, downstream OpenAI-compatible clients (we hit this with the
OpenClaw agent gateway, but the same issue affects any client that follows
the OpenAI SDK's default behaviour of concatenating `delta.content` into
`message.content`) see a `content` field containing raw framing markup and
a `tool_calls` field containing the parsed calls. Because the content
arrives *first* as a stream of deltas and the `tool_calls` field arrives
*after* in the terminal chunk, the client's accumulator has already
committed to "this is a text response" by the time the parsed calls show
up. The result on our stack was agents looping on "the model didn't call a
tool" even though the model had, in fact, called a tool.

## Changes

- `mlx_vlm/server.py`, `stream_generator` coroutine (~L1134–L1195 in 0.9.0):
  - Before the main `for chunk in token_iterator:` loop, resolve
    `tc_start = tool_module.tool_call_start` (or `None` when no tool
    parser is active) and initialise `suppress_content = False`.
  - Inside the loop, after accumulating `output_text += chunk.text`, flip
    `suppress_content = True` once `tc_start in output_text`. When the
    flag is set, update `usage_stats` as usual but skip the SSE
    `delta.content` emission.
  - Left the terminal chunk emission unchanged — it was already correct.

~15 lines added. No new dependencies. No changes to the non-streaming
path, to the tool parser modules, or to the OpenAI schema models.

## Test plan

- [ ] Unit/integration: hit the streaming endpoint with a tool-using
      prompt (`tools=[…]`, `stream: true`). Accumulate `delta.content`
      across events. Assert the accumulated string is either empty or
      contains only natural-language text — **no `<|tool_call>` substring**.
- [ ] Unit/integration: same request, assert the terminal SSE chunk
      contains `delta.tool_calls` with at least one entry that matches
      what the non-streaming path returns for the same prompt.
- [ ] Regression: hit the streaming endpoint with a tool-less prompt
      (`tools` omitted). Accumulated `content` should be unchanged from
      current behaviour — no suppression, no truncation.
- [ ] Regression: hit the streaming endpoint with `tools=[…]` but a prompt
      that elicits a pure text reply. Accumulated `content` should be the
      full text reply, no suppression (because `tc_start` never appears in
      `output_text`).
- [ ] Manual: run `mlx_vlm.server --model mlx-community/gemma-4-26b-a4b-it-4bit --kv-bits 3 --kv-quant-scheme turboquant` and repro the curl in the linked issue. Before patch: raw markup in `content`. After patch: clean.

## Backwards compatibility

- **Observable streaming behaviour changes.** Clients that were relying on
  the raw `<|tool_call>…<tool_call|>` markup arriving in `delta.content`
  deltas — parsing tool calls out of the content field themselves rather
  than using the `tool_calls` field — will stop seeing that markup. We
  believe no serious OpenAI-compatible client does this (parsing the
  proprietary framing would be fragile and model-specific), and the
  non-streaming path never exposed the markup in `content` either, so
  there was no consistent contract to break.
- **Prose preceding a tool call is still emitted.** If the model says
  "Sure, I'll run that now." before emitting `<|tool_call>…`, the preamble
  is still streamed as `delta.content` — only the tail from the marker
  onwards is suppressed.
- **No behaviour change for tool-less requests** (no tool parser
  registered, or `tools` omitted). `tc_start` is `None` in that branch,
  and the `if tc_start and …:` guard short-circuits.

## Alternative approaches

This fix is the minimal, surgical one. Three alternatives were considered:

### (a) Suppress content after the marker — this PR

Pros: smallest diff, no new state machines, no behavioural change for the
common case of tool-less requests, no dependency on the specific tool
parser's inner grammar. Easy to review and reason about.

Cons: any prose the model emits *after* a tool-call marker (e.g. Gemma 4
occasionally emits a second `call:` or a trailing comment) is silently
dropped from the stream. The terminal chunk's `tool_calls` is still
correct because `process_tool_calls(...)` runs on the full `output_text`,
but the client never sees post-marker natural language. In practice this
is fine because the model is expected to emit the end-of-turn token right
after `<tool_call|>` and any post-marker text is an artefact, but it's a
real behavioural change worth naming.

### (b) Call `process_tool_calls` incrementally during streaming

On every chunk, re-run `process_tool_calls(model_output=output_text, ...)`
and emit a `delta.tool_calls` SSE event when a newly-completed call is
detected, plus a `delta.content` with only the post-last-call `remaining_text`.

Pros: fully matches the non-streaming semantics, including post-call text.
Gives clients the "OpenAI real streaming tool_calls" experience where
`tool_calls[i].function.arguments` is streamed as partial JSON — which is
the canonical OpenAI streaming format for tool calls.

Cons: significant surgery. The current parser returns fully-parsed calls,
not partial-argument streams, so this would require either (i) a new
incremental parser API, or (ii) re-parsing the full `output_text` on every
chunk and diffing the result against the previous chunk's parse to figure
out what's new — which is quadratic in output length and fragile. The
existing parsers in `mlx_lm/tool_parsers/` aren't set up for incremental
parsing, so this would need upstream changes to `mlx_lm` as well as
`mlx_vlm`. We don't think this is the right first step.

### (c) Buffer the whole stream, emit nothing until the model finishes

Drop streaming entirely for tool-using requests and degrade gracefully to
non-streaming semantics: accumulate `output_text` internally, send nothing
to the client until the iterator is exhausted, then emit one content chunk
+ one tool_calls chunk.

Pros: trivially correct, no state machine, no partial-content decisions.

Cons: defeats the entire point of streaming for long tool-using turns.
The user-visible latency goes from "first token at T+2s" to "full response
at T+20s" when Gemma 4 writes 500 tokens of preamble before emitting a
tool call. Users of tool-using agents are the most latency-sensitive
audience on the server, and this would punish them. **We think this is
wrong.**

### Why (a) is the right first step

Option (a) is a bugfix. It changes the streaming path from "definitely
broken" to "correct for every case we've seen in the wild", with one
documented caveat (post-marker prose is dropped) that we don't believe
matters in practice. Option (b) is the eventual correct endgame —
streaming OpenAI-format `tool_calls` with incremental-JSON arguments — but
it's a multi-PR refactor that we think should land separately on top of a
working baseline. Option (c) is a non-starter because it throws away the
ability to stream long responses.

If the maintainer has a strong preference for (b), we're happy to close
this and open a tracking issue for the larger refactor instead. But our
downstream users need *some* fix shipped, so we wanted to put the smallest
correct one on the table.

## Related issues

- Filed as issue #(TBD) — "Streaming `/v1/chat/completions` leaks raw
  `<|tool_call>…<tool_call|>` markup as content deltas".
- Discovered downstream during the OpenDeclawed migration from Ollama to
  `mlx_vlm.server` on 2026-04-10, see
  https://github.com/openclaw/opendeclawed/blob/main/tests/skill-bench/RECOMMENDATION-2026-04-10.md
  for the full debugging story.
- Related upstream: `ml-explore/mlx-lm` #1105 (`gemma4` tool parser, merged
  2026-04-05) introduced the tool-call framing this fix references.
