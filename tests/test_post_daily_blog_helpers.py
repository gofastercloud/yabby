"""Unit tests for scripts/post_daily_blog_helpers.py.

Pure-function tests only — no network, no filesystem, no subprocess.
"""

from __future__ import annotations

import datetime as dt
import json

import pytest

import post_daily_blog_helpers as h  # noqa: E402  (sys.path shim in conftest)


# ---------------------------------------------------------------------------
# today_slug / today_human
# ---------------------------------------------------------------------------

class TestTodaySlug:
    def test_iso_date_format(self) -> None:
        fixed = dt.datetime(2026, 4, 11, 0, 0, 0, tzinfo=dt.timezone.utc)
        assert h.today_slug(fixed) == "daily-2026-04-11"

    def test_boundary_end_of_day(self) -> None:
        fixed = dt.datetime(2026, 12, 31, 23, 59, 59, tzinfo=dt.timezone.utc)
        assert h.today_slug(fixed) == "daily-2026-12-31"

    def test_pads_month_and_day(self) -> None:
        fixed = dt.datetime(2026, 1, 5, tzinfo=dt.timezone.utc)
        assert h.today_slug(fixed) == "daily-2026-01-05"

    def test_default_uses_now(self) -> None:
        # Format check, not value check.
        slug = h.today_slug()
        assert slug.startswith("daily-")
        assert len(slug) == len("daily-YYYY-MM-DD")


class TestTodayHuman:
    def test_format_no_leading_zero_on_day(self) -> None:
        fixed = dt.datetime(2026, 4, 5, tzinfo=dt.timezone.utc)
        assert h.today_human(fixed) == "Sunday 5 April 2026"

    def test_two_digit_day(self) -> None:
        fixed = dt.datetime(2026, 4, 11, tzinfo=dt.timezone.utc)
        assert h.today_human(fixed) == "Saturday 11 April 2026"


# ---------------------------------------------------------------------------
# extract_search_query
# ---------------------------------------------------------------------------

class TestExtractSearchQuery:
    def test_strips_stopwords(self) -> None:
        q = h.extract_search_query("A new critical RCE in the Apache HTTP Server")
        # "A", "new", "in", "the" are stopwords
        assert "critical" in q
        assert "RCE" in q
        assert "Apache" in q
        assert "the" not in q.split()

    def test_caps_at_max_words(self) -> None:
        title = "one two three four five six seven eight nine ten"
        q = h.extract_search_query(title, max_words=4)
        assert len(q.split()) == 4

    def test_strips_html_entities(self) -> None:
        q = h.extract_search_query("Foo&amp;Bar: quux")
        assert "amp" not in q
        assert "Foo" in q and "Bar" in q

    def test_empty_input(self) -> None:
        assert h.extract_search_query("") == ""
        assert h.extract_search_query(None) == ""  # type: ignore[arg-type]

    def test_strips_punctuation(self) -> None:
        q = h.extract_search_query("CVE-2026-12345: remote code execution!!!")
        assert "!" not in q
        assert ":" not in q


# ---------------------------------------------------------------------------
# build_telegram_message
# ---------------------------------------------------------------------------

class TestTelegramMessage:
    def test_has_title_url_snippet(self) -> None:
        msg = h.build_telegram_message(
            "Daily roundup",
            "https://blog.example.com/daily-2026-04-11/",
            "<p>Today we saw <strong>three</strong> things that matter.</p>",
        )
        lines = msg.splitlines()
        assert lines[0] == "📝 Daily roundup"
        assert lines[1] == "https://blog.example.com/daily-2026-04-11/"
        # Snippet is HTML-stripped
        assert "<strong>" not in msg
        assert "three things" in lines[2]

    def test_snippet_is_truncated(self) -> None:
        body = "<p>" + ("word " * 200) + "</p>"
        msg = h.build_telegram_message("T", "U", body, max_snippet=50)
        snippet = msg.splitlines()[2]
        assert len(snippet) <= 50

    def test_respects_total_cap(self) -> None:
        huge = "<p>" + ("x" * 10_000) + "</p>"
        msg = h.build_telegram_message("T", "U", huge, max_total=200)
        assert len(msg) <= 200

    def test_strips_all_tags(self) -> None:
        msg = h.build_telegram_message(
            "T",
            "U",
            "<p>Plain <a href='x'>link</a> text <em>here</em>.</p>",
        )
        assert "<" not in msg
        assert "link" in msg


# ---------------------------------------------------------------------------
# parse_llm_post
# ---------------------------------------------------------------------------

class TestParseLLMPost:
    def test_happy_path(self) -> None:
        raw = json.dumps({
            "title": "t", "tagline": "x", "body_html": "<p>b</p>"
        })
        out = h.parse_llm_post(raw)
        assert out["title"] == "t"
        assert out["body_html"] == "<p>b</p>"

    def test_strips_code_fences(self) -> None:
        raw = '```json\n{"title":"t","tagline":"x","body_html":"<p>b</p>"}\n```'
        out = h.parse_llm_post(raw)
        assert out["title"] == "t"

    def test_missing_key_raises(self) -> None:
        raw = '{"title": "t", "body_html": "<p>b</p>"}'
        with pytest.raises(ValueError, match="tagline"):
            h.parse_llm_post(raw)

    def test_empty_raises(self) -> None:
        with pytest.raises(ValueError, match="empty"):
            h.parse_llm_post("")
        with pytest.raises(ValueError, match="empty"):
            h.parse_llm_post("   \n\n  ")

    def test_non_json_raises(self) -> None:
        with pytest.raises(ValueError, match="not valid JSON"):
            h.parse_llm_post("this is not json at all")

    def test_rejects_array_root(self) -> None:
        with pytest.raises(ValueError, match="not a JSON object"):
            h.parse_llm_post('[{"title":"t"}]')

    def test_rejects_non_string_body(self) -> None:
        raw = json.dumps({
            "title": "t", "tagline": "x", "body_html": 123
        })
        with pytest.raises(ValueError, match="body_html"):
            h.parse_llm_post(raw)

    def test_rejects_empty_string_values(self) -> None:
        raw = json.dumps({"title": "", "tagline": "x", "body_html": "<p>b</p>"})
        with pytest.raises(ValueError, match="title"):
            h.parse_llm_post(raw)


# ---------------------------------------------------------------------------
# top_items_for_search
# ---------------------------------------------------------------------------

class TestTopItems:
    def test_caps_at_n(self) -> None:
        items = [{"title": f"t{i}"} for i in range(10)]
        assert len(h.top_items_for_search(items, n=3)) == 3

    def test_skips_empty(self) -> None:
        items = [None, {}, {"title": "t1"}, {"title": "t2"}]
        out = h.top_items_for_search(items, n=5)  # type: ignore[arg-type]
        # None is filtered, empty dict is truthy-false but we treat it as
        # valid since downstream code guards on .get('title'). Actually
        # the helper filters on `if not item` — empty dicts get dropped.
        assert all(item for item in out)
        assert len(out) == 2

    def test_preserves_order(self) -> None:
        items = [{"title": "a"}, {"title": "b"}, {"title": "c"}]
        assert h.top_items_for_search(items, n=2) == [{"title": "a"}, {"title": "b"}]
