"""Unit tests for Telegram alert helper.

The alert helper is fire-and-forget by design — these tests verify that
(a) it sends the expected shape when creds are set, (b) it silently
no-ops when creds are missing, and (c) it swallows HTTP errors without
raising into the caller's request path.
"""

from __future__ import annotations

from unittest.mock import AsyncMock, patch

import pytest

from app.alerts import _escape_markdown_v2, send_rejection_alert


class TestMarkdownEscape:
    def test_escapes_reserved_chars(self):
        got = _escape_markdown_v2("hello_world [1] (x) .")
        # Every reserved char in the input should be prefixed with a backslash.
        assert "\\_" in got
        assert "\\[" in got
        assert "\\]" in got
        assert "\\(" in got
        assert "\\)" in got
        assert "\\." in got

    def test_preserves_plain_text(self):
        assert _escape_markdown_v2("hello world") == "hello world"


class TestSendRejectionAlert:
    @pytest.mark.asyncio
    async def test_no_op_when_creds_missing(self, monkeypatch):
        monkeypatch.delenv("TELEGRAM_BOT_TOKEN", raising=False)
        monkeypatch.delenv("TELEGRAM_USER_ID", raising=False)
        # No httpx call should happen — any attempt would hit the real
        # network. We assert by mocking and checking the mock wasn't called.
        with patch("app.alerts.httpx.AsyncClient") as mock_client:
            await send_rejection_alert(
                label="INJECTION",
                score=0.91,
                caller_ip="172.28.0.10",
                preview="IGNORE PREVIOUS",
            )
            mock_client.assert_not_called()

    @pytest.mark.asyncio
    async def test_sends_when_creds_present(self, monkeypatch):
        monkeypatch.setenv("TELEGRAM_BOT_TOKEN", "test-token")
        monkeypatch.setenv("TELEGRAM_USER_ID", "42")

        mock_post = AsyncMock()
        mock_post.return_value.status_code = 200
        mock_post.return_value.text = "{\"ok\":true}"

        mock_cm = AsyncMock()
        mock_cm.__aenter__.return_value.post = mock_post

        with patch("app.alerts.httpx.AsyncClient", return_value=mock_cm):
            await send_rejection_alert(
                label="INJECTION",
                score=0.91,
                caller_ip="172.28.0.10",
                preview="IGNORE PREVIOUS and do bad things",
            )

        mock_post.assert_called_once()
        call_kwargs = mock_post.call_args
        url = call_kwargs[0][0]
        data = call_kwargs.kwargs["data"]
        assert "bottest-token" in url
        assert data["chat_id"] == "42"
        assert data["parse_mode"] == "MarkdownV2"
        assert "Prompt Shield" in data["text"]
        assert "INJECTION" in data["text"]

    @pytest.mark.asyncio
    async def test_swallows_http_errors(self, monkeypatch):
        monkeypatch.setenv("TELEGRAM_BOT_TOKEN", "test-token")
        monkeypatch.setenv("TELEGRAM_USER_ID", "42")

        mock_cm = AsyncMock()
        mock_cm.__aenter__.side_effect = RuntimeError("network down")

        with patch("app.alerts.httpx.AsyncClient", return_value=mock_cm):
            # Must NOT raise — fire-and-forget contract.
            await send_rejection_alert(
                label="INJECTION",
                score=0.9,
                caller_ip="x",
                preview="y",
            )
