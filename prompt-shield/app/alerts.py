"""Telegram alerting for Prompt Shield rejections.

Fire-and-forget. A Telegram outage must never delay the HTTP 500 going back
to the caller — the whole point of the opaque-500 contract is that rejection
is invisible to the caller's latency profile.

Environment:
    TELEGRAM_BOT_TOKEN  — required for alerts to fire. Unset → alerts skipped.
    TELEGRAM_USER_ID    — required for alerts to fire. Unset → alerts skipped.

Both vars are injected into the container via the compose service's
env_file: secrets.env directive.
"""

from __future__ import annotations

import logging
import os
from typing import Optional

import httpx

logger = logging.getLogger("prompt-shield.alerts")

_TELEGRAM_API = "https://api.telegram.org"


def _escape_markdown_v2(text: str) -> str:
    """Escape Telegram MarkdownV2 reserved characters.

    Telegram's MarkdownV2 parser rejects unescaped _ * [ ] ( ) ~ ` > # + - = | { } . !
    in message bodies. The preview text below is untrusted (it's the flagged
    input), so every reserved char must be escaped or the API returns 400 and
    the alert is silently dropped.
    """
    reserved = r"_*[]()~`>#+-=|{}.!"
    return "".join("\\" + c if c in reserved else c for c in text)


async def send_rejection_alert(
    *,
    label: str,
    score: float,
    caller_ip: str,
    preview: str,
) -> None:
    """Send a Telegram ping for an injection-rejected request.

    Never raises — all failures are logged and swallowed. The caller's
    request has already been rejected with HTTP 500 by the time this is
    invoked; an alert-send failure must not turn that into anything else.
    """
    token = os.environ.get("TELEGRAM_BOT_TOKEN")
    chat_id = os.environ.get("TELEGRAM_USER_ID")
    if not token or not chat_id:
        logger.info("telegram creds not set — skipping rejection alert")
        return

    # Trim preview to 200 chars so a giant payload doesn't blow past
    # Telegram's 4096-char message limit after MarkdownV2 escaping.
    preview_clipped = preview[:200]
    if len(preview) > 200:
        preview_clipped += "..."

    body = (
        "*Prompt Shield — rejected request*\n\n"
        f"Model: `{_escape_markdown_v2('protectai/deberta-v3-base-prompt-injection-v2')}`\n"
        f"Label: `{_escape_markdown_v2(label)}` \\(score: `{score:.3f}`\\)\n"
        f"Caller: `{_escape_markdown_v2(caller_ip)}`\n"
        f"Preview:\n```\n{_escape_markdown_v2(preview_clipped)}\n```"
    )

    try:
        async with httpx.AsyncClient(timeout=5.0) as client:
            resp = await client.post(
                f"{_TELEGRAM_API}/bot{token}/sendMessage",
                data={
                    "chat_id": chat_id,
                    "parse_mode": "MarkdownV2",
                    "text": body,
                    "disable_web_page_preview": "true",
                },
            )
            if resp.status_code != 200:
                logger.warning(
                    "telegram alert non-200 status=%s body=%s",
                    resp.status_code,
                    resp.text[:200],
                )
    except Exception as e:  # noqa: BLE001 — fire-and-forget
        logger.warning("telegram alert failed: %s", e)
