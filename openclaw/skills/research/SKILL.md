---
name: research
description: "Research a topic by chaining the web_search tool, synthesise a summary yourself, and deliver it via direct reply, send-email, or post-blog. Use when the user says 'research X', 'find out about Y and email me', or 'write a blog draft about Z'. This is a WORKFLOW, not a script — there is no research.sh to run."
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

## ⚠️ This skill is a WORKFLOW, not a script.

**There is no `research.sh`. Do not try to run one.** You perform the
research yourself by chaining tools you already have:

1. `searxng__searxng_web_search` — your web search MCP tool
2. `searxng__web_url_read` — fetch the full text of a URL
3. `send-email` — deliver the summary by email (use the send-email skill)
4. `post-blog` — deliver the summary as a Ghost draft (use the post-blog skill)

If you ever catch yourself looking for `research.sh`, stop and re-read
this section.

## When to Use

- "Research X and email me a summary" → search + summarise + send-email
- "Write a blog draft about Y" → search + synthesise + post-blog (as draft)
- "What's the latest on Z?" → search + summarise + reply in chat (no email)
- "Help me prep for [meeting/topic]" → search + summarise + ask the user
  whether they want it emailed or just posted in chat

## When NOT to Use

- One-line factual question → just call `searxng_web_search` directly
- Personal opinion → that's not research
- Information already in your training data AND unambiguous → say so and skip

## Workflow

1. **Clarify delivery**: chat reply, email, or blog draft? Default to
   chat reply unless the user was explicit. If email or blog, confirm
   length: short summary (~200 words) or long form (~600+).

2. **Search**: call `searxng__searxng_web_search` with 1-3 distinct queries
   covering different angles. Don't fire 10 queries — wasteful and slow.

3. **Skim and rank**: pick the 3-5 most relevant hits. Prefer primary
   sources (official docs, original blog posts) over aggregators when
   both are available. If you need the full text of a specific page, call
   `searxng__web_url_read` on its URL.

4. **Synthesise**: write a coherent summary in your own voice. Cite
   sources inline as `[Source Name](url)`. Lead with the answer, then
   supporting details, then caveats.

5. **Deliver**:
   - **chat** → just reply in the active channel (Telegram / control UI)
   - **email** → pipe the summary into the send-email script:
     ```bash
     echo "<your summary>" | bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh "Research: <topic>"
     ```
   - **blog draft** → pipe into the post-blog script (stays a draft
     unless user explicitly approved publishing):
     ```bash
     echo "<your summary>" | bash /home/node/.openclaw/workspace/skills/post-blog/scripts/post-blog.sh "<draft title>"
     ```

6. **Confirm**: tell the user what you did and where it landed
   ("sent to your inbox" / "saved as a Ghost draft at <url>").

## Chaining Examples

**"Research the ECMAScript records proposal and email me a 300-word summary"**

```text
1. searxng_web_search("ECMAScript records and tuples proposal status 2026")
2. searxng_web_search("ES records proposal stage tc39")
3. Pick top 3, draft 300-word synthesis with inline citations
4. echo "<synthesis>" | bash /home/node/.openclaw/workspace/skills/send-email/scripts/send-email.sh "Research: ECMAScript records proposal"
5. Reply: "Sent. Cites tc39.es, v8.dev, 2ality.com."
```

**"Write a blog draft about this week's AI announcements"**

```text
1. searxng_web_search("AI announcements week of 2026-04-07")
2. searxng_web_search("major AI model releases April 2026")
3. Pick 4-6 stories, draft 600-800 words with section headings
4. echo "<post>" | bash /home/node/.openclaw/workspace/skills/post-blog/scripts/post-blog.sh "This Week in AI: <date range>"
5. Reply: "Saved as a Ghost draft. Review at <url> before publishing."
```

## Caveats

- Gemma 4 26B is good but not infallible — flag uncertainty in the output
  ("according to one source", "as of April 2026") instead of asserting
  things you only saw once.
- If `web_search` returns <3 hits, say so and ask the user whether to
  proceed or refine the query.
- Don't paste raw HTML or huge result blobs into email/blog bodies —
  that's what summarisation is for.
- If the user asks about something genuinely sensitive (security
  advisories, private company info), prefer primary sources and cite
  dates explicitly.
