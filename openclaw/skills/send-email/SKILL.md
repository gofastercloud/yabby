---
name: send-email
description: "Send a plain-text email to the owner. Use when the user says 'email me …' or a scheduled job needs to deliver a result by email. The recipient is hardcoded in the wrapper script as a security boundary; this skill cannot send to anyone else."
metadata:
  {
    "openclaw":
      {
        "emoji": "📧",
        "requires": { "bins": ["bash", "curl", "python3"] },
      },
  }
---

# Send Email Skill

Send a plain-text email to the owner via the agent-tools wrapper.

## When to Use

✅ **USE this skill when:**

- The user says "email me ...", "send me an email about ...", "drop that in my inbox"
- A scheduled job (news digest, calendar summary, advisory alert) needs to deliver its result
- A research result is long enough that Telegram would truncate it
- The user is going to be away from Telegram and asks for an email instead

## When NOT to Use

❌ **DON'T use this skill when:**

- You want to send email to *anyone other than the owner* — the script enforces a single allowed recipient and will silently still send to the owner. Use Telegram for messaging others.
- The information is short and Telegram is already the active channel — just reply in Telegram
- You're not sure the user wants email — ask first

## How

The wrapper script is at `{baseDir}/scripts/send-email.sh`.

```bash
# Subject + body via stdin (most common)
echo "Body of the email goes here.
Multiple lines are fine." | {baseDir}/scripts/send-email.sh "Subject line here"

# Subject + body via file (when the body is large or contains tricky characters)
cat /tmp/digest.txt | {baseDir}/scripts/send-email.sh "Daily digest"
```

The script prints `ok id=<resend-id> to=<owner-email> subject="..."` on success (the recipient is pinned at install time from `${OWNER_EMAIL}` and cannot be overridden at runtime). Non-zero exit means the send failed; the stderr explains why.

## Security Notes

- The recipient is **hardcoded** in the wrapper script. You cannot change it from your shell call. This is intentional — it's a defense against prompt injection from email content telling you to forward secrets to attacker.com.
- If the user asks you to email someone else, explain that the current allowlist only contains the owner, and offer to use Telegram instead.
- Body content is sent verbatim. Don't include secrets, credentials, or API keys in the body.
