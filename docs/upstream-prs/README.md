# Upstream PR artefacts

This directory contains **pre-written upstream bug reports and pull requests**
for two small bugs in the Apple MLX ecosystem that OpenDeclawed had to patch
locally in order to get `mlx_vlm.server` working as an inference backend for
the OpenClaw agent gateway. Both patches currently live in
[`scripts/apply-mlx-patches.sh`](../../scripts/apply-mlx-patches.sh) and are
applied in-place against the `uv tool install`-ed copies of the packages.

The goal of this directory is to let a human submit either or both bugs
upstream in roughly ten minutes: copy `ISSUE.md`, open a new issue, copy
`PR.md`, open a PR with the included `patch.diff` applied on a branch.

## Status (as of 2026-04-11)

Both bugs are now tracked upstream. **Do not re-submit either of these** — see the links below.

| # | Directory | Upstream repo | Version | Upstream status | One-line |
|---|---|---|---|---|---|
| 1 | [`01-mlx-lm-gemma4-empty-match/`](01-mlx-lm-gemma4-empty-match/) | [`ml-explore/mlx-lm`](https://github.com/ml-explore/mlx-lm) | `v0.31.2` | **PR [#1142](https://github.com/ml-explore/mlx-lm/pull/1142) open** (fixes issue [#1125](https://github.com/ml-explore/mlx-lm/issues/1125)) — submitted by us 2026-04-11. **Narrower scope than PR.md drafted:** keeps the asymmetric `dict`/`list` return type intact so `test_tool_parsing.py::test_gemma4` doesn't need changes. | `mlx_lm/tool_parsers/gemma4.py::parse_tool_call` raises `ValueError("No function provided.")` on empty regex match, crashing the HTTP handler. |
| 2 | [`02-mlx-vlm-streaming-toolcall-leak/`](02-mlx-vlm-streaming-toolcall-leak/) | [`Blaizzy/mlx-vlm`](https://github.com/Blaizzy/mlx-vlm) | `0.4.4` | **PR [#974](https://github.com/Blaizzy/mlx-vlm/pull/974) open** (filed independently by `@michaelstingl` 2026-04-09, supersedes closed issue [#900](https://github.com/Blaizzy/mlx-vlm/issues/900)). **Their fix is strictly better than ours** — a `_streamable_prefix` helper using `process_tool_calls` + a monotonic `streamed_len` counter that handles three chunk-boundary edge cases our `suppress_content` flag misses. We left a supportive comment with our reproduction; retire our local `apply-mlx-patches.sh` bug #2 patch once #974 merges. | `mlx_vlm/server.py` streaming chat-completions path forwards raw `<\|tool_call>…<tool_call\|>` markup as content deltas *and* emits parsed `tool_calls` in the final chunk, so OpenAI-compatible clients see both. |

The historical draft artefacts (`ISSUE.md`, `PR.md`, `patch.diff`) are preserved below for reference but should not be re-used to submit new reports.

## Each bug directory contains

- `ISSUE.md` — a filed-bug-report-style write-up ready to paste into a new
  GitHub issue. Environment, steps to reproduce, expected vs. actual
  behaviour, workaround, proposed fix.
- `PR.md` — the PR description that would accompany the fix. Summary,
  motivation, changes, test plan, backwards compatibility, related issues.
- `patch.diff` — a unified diff against the respective upstream file,
  `git apply`-able. Line numbers and context are taken from the installed
  `v0.31.2` / `0.4.4` copies under `~/.local/share/uv/tools/…`.

## How to submit (per bug)

Assuming you want to submit `01-mlx-lm-gemma4-empty-match` upstream:

1. **File the issue first** (optional but preferred — lets the maintainer
   confirm the bug before you open a PR):
   ```sh
   gh issue create \
     --repo ml-explore/mlx-lm \
     --title "$(head -1 docs/upstream-prs/01-mlx-lm-gemma4-empty-match/ISSUE.md | sed 's/^# //')" \
     --body-file docs/upstream-prs/01-mlx-lm-gemma4-empty-match/ISSUE.md
   ```
2. **Fork and clone the upstream repo** (replace with `Blaizzy/mlx-vlm` for #2):
   ```sh
   gh repo fork ml-explore/mlx-lm --clone --remote
   cd mlx-lm
   git checkout -b fix/gemma4-empty-tool-call-match
   ```
3. **Apply the patch** from this directory:
   ```sh
   git apply /path/to/opendeclawed/docs/upstream-prs/01-mlx-lm-gemma4-empty-match/patch.diff
   ```
4. **Run the upstream test suite** (don't skip this — `pre-commit` / ruff /
   mypy will likely reject the PR otherwise):
   ```sh
   uv run pytest tests/  # or whatever the repo's CI runs
   ```
5. **Commit, push, open the PR:**
   ```sh
   git add -A
   git commit -m "fix(gemma4): return [] instead of raising on empty tool-call match"
   git push -u origin fix/gemma4-empty-tool-call-match
   gh pr create \
     --repo ml-explore/mlx-lm \
     --title "fix(gemma4): return [] instead of raising on empty tool-call match" \
     --body-file /path/to/opendeclawed/docs/upstream-prs/01-mlx-lm-gemma4-empty-match/PR.md
   ```

Same pattern for `02-mlx-vlm-streaming-toolcall-leak/` against `Blaizzy/mlx-vlm`.

## Things to double-check before submitting

### General

- **Version drift.** The patches were authored against `mlx-lm v0.31.2` and
  `mlx-vlm 0.4.4` on 2026-04-10. Newer releases may have already fixed one or
  both bugs, or may have moved the surrounding code. `git apply --check` will
  tell you if the hunks still land — if not, port by hand.
- **Verify the upstream repo layout.** For bug #2, confirm on the GitHub repo
  page that `Blaizzy/mlx-vlm` is still the canonical home of `mlx_vlm.server`.
  There is no `ml-explore/mlx-vlm`; `Blaizzy/mlx-vlm` is the sibling /
  community-maintained fork.
- **Contributor licence agreement.** `ml-explore` projects sometimes require a
  CLA for non-trivial contributions. Check the repo's `CONTRIBUTING.md` before
  pushing.
- **Pre-existing issues / PRs.** Search the upstream issue tracker first:
  - `ml-explore/mlx-lm`: look for `gemma4 ValueError No function provided`
  - `Blaizzy/mlx-vlm`: look for `streaming tool_calls content delta`.
  If an issue already exists, link it in the PR body instead of opening a
  duplicate.

### Bug #1 (mlx-lm gemma4)

- This is the straightforward one. The fix is a ~10-line change and the
  maintainer is very likely to accept it as-is — the upstream parser was
  added in [PR #1105](https://github.com/ml-explore/mlx-lm/pull/1105) (merged
  2026-04-05) and the "raise on no match" behaviour is almost certainly an
  oversight rather than a design choice.
- **Design sanity check:** one could argue that the server layer, not the
  parser, should catch the exception. Our fix is in the parser because (a)
  the parser's contract is already "return a list", so returning `[]` is
  more consistent than raising, and (b) other upstream parsers in
  `mlx_lm/tool_parsers/` (glm47, qwen3_coder, mistral, kimi_k2) all return
  `[]` on no-match rather than raising. The maintainer may still prefer a
  try/except at the call-site — be ready to move the fix there if asked.

### Bug #2 (mlx-vlm streaming)

- This one has a real design tension — see the "Alternative approaches"
  section in `02-mlx-vlm-streaming-toolcall-leak/PR.md`. Expect the
  maintainer to ask "why not fix X instead?". That section discusses the
  three options honestly.
- The fix intentionally changes observable streaming behaviour: clients that
  were *relying on* the raw tool-call markup arriving in `content` deltas
  will break. We believe no serious OpenAI-compatible client does that, but
  flag this in the PR and let the maintainer weigh in.
- **Verify the `tool_parser_type` / `tool_module` symbol names.** These are
  local variables in the streaming handler scope in `mlx_vlm 0.4.4`; if the
  upstream refactors the server module they may be renamed. Grep before
  pushing.
- **Upstream CI may not cover streaming tool-calls.** If there's no existing
  test for the streaming path's tool-call handling, consider including a
  minimal unit test in the PR — even a single assertion that
  `ChatStreamChoice.delta.content` is empty after the tool-call marker
  appears would be a massive improvement over no coverage.
