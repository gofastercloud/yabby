---
name: post-blog
description: "Publish a post to the owner's Ghost blog at blog.bordersquirrel.io. Use when: the user explicitly asks for a blog post, or a scheduled job is producing a long-form public-facing piece. Posts are created as DRAFTS by default — pass --publish only when the user has explicitly approved publishing."
metadata:
  {
    "openclaw":
      {
        "emoji": "📝",
        "requires": { "bins": ["bash", "curl", "python3"] },
      },
  }
---

# Post Blog Skill

Create a new post on the Ghost CMS at the configured GHOST_URL.

## When to Use

✅ **USE this skill when:**

- The user explicitly says "blog this", "post this to the blog", "publish a draft about ..."
- A scheduled blog-post job is running its planned content
- The user asked for a long-form research summary they want to share publicly

## When NOT to Use

❌ **DON'T use this skill when:**

- The user just wants to read or save something privately — use a workspace file instead
- The content is unfinished or speculative — drafts are fine, but only when the user actually wants a draft
- You haven't been told to publish — **default to draft, never auto-publish**

## How

The wrapper script is at `/home/node/.openclaw/agent-tools/bin/post-blog.sh`. Body is markdown-ish (paragraph breaks become `<p>`, single newlines become `<br>`).

```bash
# Save as DRAFT (the safe default — user reviews before publishing)
echo "First paragraph.

Second paragraph." | /home/node/.openclaw/agent-tools/bin/post-blog.sh "My draft title"

# Publish IMMEDIATELY (only when the user explicitly approved)
echo "..." | /home/node/.openclaw/agent-tools/bin/post-blog.sh "Title" --publish
```

The script prints `ok status=draft url=<ghost-url>` on success.

## Default to Drafts

The `--publish` flag turns the post live. **Never pass it unless the user has explicitly said "publish" or "post it live"** — drafts give the user a review opportunity before content is public, and reversing a published post leaves an unsightly URL gap. If you're not sure, ask.

## Setup Requirement

`GHOST_ADMIN_API_KEY` must be set in `~/.opendeclawed/secrets.env`. The owner generates this once via the Ghost UI:
1. Visit `${GHOST_URL}/ghost`
2. Settings → Integrations → Add custom integration
3. Copy the Admin API key
4. Append `GHOST_ADMIN_API_KEY='<id>:<secret>'` to `~/.opendeclawed/secrets.env`

If the wrapper exits 3 with "GHOST_ADMIN_API_KEY not set", politely tell the user this setup step is needed.
