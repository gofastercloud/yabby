"""Pure helpers for scripts/post-daily-blog.sh.

These functions are intentionally small, dependency-free, and safe to
unit-test from pytest. The shell wrapper imports them via
`python3 -c "from post_daily_blog_helpers import ..."` — `conftest.py`
adds `scripts/` to `sys.path` so tests can `import` them directly.

Everything here is a pure function: no filesystem, no network, no
subprocess. That's the whole point.
"""

from __future__ import annotations

import datetime as _dt
import json
import re
from typing import Iterable


# ---------------------------------------------------------------------------
# Slug / date helpers
# ---------------------------------------------------------------------------

def today_slug(now: _dt.datetime | None = None) -> str:
    """Return the canonical daily-post slug for today, UTC.

    Examples:
        >>> today_slug(_dt.datetime(2026, 4, 11, tzinfo=_dt.timezone.utc))
        'daily-2026-04-11'
        >>> today_slug(_dt.datetime(2026, 12, 1, 23, 59, 59, tzinfo=_dt.timezone.utc))
        'daily-2026-12-01'
    """
    if now is None:
        now = _dt.datetime.now(_dt.timezone.utc)
    return "daily-" + now.strftime("%Y-%m-%d")


def today_human(now: _dt.datetime | None = None) -> str:
    """Return today's date as e.g. 'Saturday 11 April 2026'."""
    if now is None:
        now = _dt.datetime.now(_dt.timezone.utc)
    # Cross-platform: %-d only works on glibc/BSD. Strip zero manually.
    day = str(now.day)
    return now.strftime(f"%A {day} %B %Y")


# ---------------------------------------------------------------------------
# Search query extraction
# ---------------------------------------------------------------------------

_STOPWORDS = {
    "a", "an", "the", "is", "are", "was", "were", "be", "been", "being",
    "to", "of", "in", "on", "for", "with", "and", "or", "but", "if",
    "as", "at", "by", "from", "how", "why", "what", "when", "who",
    "new", "update", "updates", "news", "this", "that", "these", "those",
}


def extract_search_query(title: str, max_words: int = 6) -> str:
    """Reduce an RSS item title to a short SearXNG query string.

    Strips HTML entities, punctuation, stopwords, and caps at max_words.
    Empty input → empty string.

    Examples:
        >>> extract_search_query("New critical RCE in the Apache HTTP Server")
        'critical RCE Apache HTTP Server'
        >>> extract_search_query("")
        ''
    """
    if not title:
        return ""
    # Drop HTML entities and non-word runs.
    cleaned = re.sub(r"&[a-z#0-9]+;", " ", title)
    cleaned = re.sub(r"[^\w\s-]", " ", cleaned)
    words = [w for w in cleaned.split() if w and w.lower() not in _STOPWORDS]
    return " ".join(words[:max_words])


# ---------------------------------------------------------------------------
# Telegram message shaping
# ---------------------------------------------------------------------------

def build_telegram_message(
    title: str,
    url: str,
    body_html: str,
    *,
    max_snippet: int = 140,
    max_total: int = 3800,
) -> str:
    """Build the "new blog post" Telegram notification text.

    Keeps the message well under Telegram's 4096-char ceiling and strips
    HTML tags from the snippet. No markdown/HTML formatting in the
    output — the caller uses the Telegram sendMessage plain-text path
    to avoid parse-mode escaping footguns.

    Examples:
        >>> msg = build_telegram_message(
        ...     "Daily roundup",
        ...     "https://blog.example.com/daily-2026-04-11/",
        ...     "<p>Today we saw <strong>three</strong> things.</p>",
        ... )
        >>> msg.splitlines()[0]
        '📝 Daily roundup'
    """
    snippet = _strip_html(body_html).strip()
    if len(snippet) > max_snippet:
        snippet = snippet[: max_snippet - 1].rstrip() + "…"
    msg = f"📝 {title}\n{url}\n{snippet}"
    if len(msg) > max_total:
        msg = msg[: max_total - 1] + "…"
    return msg


def _strip_html(text: str) -> str:
    if not text:
        return ""
    # Drop tags
    cleaned = re.sub(r"<[^>]+>", " ", text)
    # Collapse whitespace
    cleaned = re.sub(r"\s+", " ", cleaned)
    return cleaned.strip()


# ---------------------------------------------------------------------------
# LLM output validation
# ---------------------------------------------------------------------------

REQUIRED_LLM_KEYS = ("title", "tagline", "body_html")


def parse_llm_post(raw: str) -> dict:
    """Parse the JSON object returned by the LLM for a daily blog post.

    Accepts either a clean JSON object or a JSON object wrapped in
    ```json ... ``` code fences (the model sometimes ignores
    instructions). Strips the fences, parses, validates required keys,
    and returns a plain dict.

    Raises ValueError with a descriptive message on any failure — the
    shell caller treats this as a fatal skip.

    Examples:
        >>> parse_llm_post('{"title":"t","tagline":"x","body_html":"<p>b</p>"}')
        {'title': 't', 'tagline': 'x', 'body_html': '<p>b</p>'}
    """
    if not raw or not raw.strip():
        raise ValueError("empty LLM response")
    text = raw.strip()
    if text.startswith("```"):
        # Drop first fence line
        text = text.split("\n", 1)[1] if "\n" in text else ""
        if text.endswith("```"):
            text = text.rsplit("```", 1)[0]
        text = text.strip()
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ValueError(f"LLM output is not valid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError("LLM output is not a JSON object")
    missing = [k for k in REQUIRED_LLM_KEYS if k not in data or not data[k]]
    if missing:
        raise ValueError(f"LLM output missing required keys: {', '.join(missing)}")
    for k in REQUIRED_LLM_KEYS:
        if not isinstance(data[k], str):
            raise ValueError(f"LLM output key '{k}' is not a string")
    return data


# ---------------------------------------------------------------------------
# RSS item ranking (for which items get SearXNG enrichment)
# ---------------------------------------------------------------------------

def top_items_for_search(items: Iterable[dict], n: int = 4) -> list[dict]:
    """Pick the top N RSS items for SearXNG enrichment.

    Current heuristic: just take the first N items in the input order
    (callers pass items sorted newest-first). Kept as a separate function
    so the ranking can evolve without touching the shell script.
    """
    out: list[dict] = []
    for item in items:
        if not item:
            continue
        out.append(item)
        if len(out) >= n:
            break
    return out
