---
name: research
description: "Multi-step research workflow: search the web for a topic, read the most promising results, synthesise a written summary, and (optionally) deliver it via email or post it as a blog draft. Use when: the user asks 'research X for me', 'find out about Y and email me', 'write a blog draft about Z'."
metadata:
  {
    "openclaw":
      {
        "emoji": "🔎",
        "requires": { "bins": ["bash", "curl"] },
      },
  }
---

# Research Skill

A workflow that chains the `web_search` MCP tool with `send-email` and/or
`post-blog` to deliver a researched answer. Most of this is conversation
discipline rather than a single command.

## When to Use

✅ **USE this skill when:**

- "Research X and email me a summary" → search + summarise + send-email
- "Write a blog draft about Y" → search + synthesise + post-blog (draft)
- "What's the latest on Z?" → search + summarise (Telegram reply, no email)
- "Help me prepare for [meeting/topic]" → search, summarise, ask if they want email or blog

## When NOT to Use

❌ **DON'T use this skill when:**

- The user just wants a one-line factual answer — call `web_search` directly
- The user asked for personal/private opinion — that's not research
- The topic is in your training data and is unambiguous — say so and skip the search

## Workflow

1. **Clarify intent** — confirm whether the user wants email, blog draft, or just a chat reply. Default to chat reply unless they're explicit. If you're going to email or blog, also confirm whether they want a short summary (~200 words) or a long form (~600+).

2. **Search** — use the `web_search` MCP tool. Issue 1-3 distinct queries that cover different angles. Don't fire 10 queries at once — that's wasteful and overloads the SearXNG instance.

3. **Skim and rank** — pick the 3-5 most relevant results. Prefer primary sources (official docs, original blog posts) over aggregators when both are available.

4. **Synthesise** — write a coherent summary in your own words. Cite sources inline as `[Source Name](url)`. Lead with the answer, then the supporting details, then caveats.

5. **Deliver** — based on step 1:
   - **chat**: just reply in the active channel
   - **email**: pipe the summary into `{baseDir}/../send-email/scripts/send-email.sh "Research: <topic>"`
   - **blog draft**: pipe the summary into `{baseDir}/../post-blog/scripts/post-blog.sh "<draft title>"` (no `--publish` unless explicitly approved)

6. **Confirm delivery** — tell the user what you did and where to find it ("emailed to you" / "saved as a Ghost draft at <url>").

## Chaining Examples

**"Research the new ECMAScript records proposal and email me a 300-word summary"**

```text
1. web_search("ECMAScript records and tuples proposal status 2026")
2. web_search("ES records proposal stage tc39")
3. Read top 3 results, write a 300-word synthesis with inline citations
4. echo "<synthesis>" | {baseDir}/../send-email/scripts/send-email.sh "Research: ECMAScript records proposal"
5. Reply: "Sent. Summary cites tc39.es, v8.dev, and 2ality.com."
```

**"Write a blog draft about the most interesting AI announcements this week"**

```text
1. web_search("AI announcements week of 2026-04-07")
2. web_search("major AI model releases April 2026")
3. Pick 4-6 stories worth covering, draft 600-800 words with section headings
4. echo "<post>" | {baseDir}/../post-blog/scripts/post-blog.sh "This Week in AI: <date range>"
5. Reply: "Saved as a Ghost draft. Review at <url> before publishing."
```

## Caveats

- The local LLM (Gemma 4 26B) is good but not infallible — flag uncertainty in
  the output ("according to one source", "as of April 2026") rather than
  asserting things you only saw once.
- If `web_search` returns thin results (< 3 hits), say so and ask the user
  whether to proceed with what's available or refine the query.
- Don't paste raw HTML or huge result blobs into email/blog bodies — that's
  what summarisation is for.
