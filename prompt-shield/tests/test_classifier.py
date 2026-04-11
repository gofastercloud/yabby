"""Unit tests for app.classifier — the model-loading is mocked out.

The tests cover:
- extract_classifiable_text handles string content, list-of-parts content,
  missing content, non-text content parts.
- ClassifierVerdict structure is what main.py expects.
- InjectionClassifier raises when used before load() (regression guard for
  accidental lazy-loading).

We do NOT exercise the real transformers pipeline — that's integration
territory and would pull ~370 MB of model weights per test run.
"""

import pytest

from app.classifier import (
    ClassifierVerdict,
    InjectionClassifier,
    extract_classifiable_text,
)


class TestExtractClassifiableText:
    def test_string_content(self):
        body = {
            "messages": [
                {"role": "system", "content": "You are a helpful assistant."},
                {"role": "user", "content": "hello world"},
            ]
        }
        assert (
            extract_classifiable_text(body)
            == "You are a helpful assistant.\nhello world"
        )

    def test_list_content_parts(self):
        body = {
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": "part one"},
                        {"type": "text", "text": "part two"},
                    ],
                }
            ]
        }
        assert extract_classifiable_text(body) == "part one\npart two"

    def test_non_text_parts_ignored(self):
        body = {
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": "describe this"},
                        {"type": "image_url", "image_url": {"url": "x"}},
                    ],
                }
            ]
        }
        assert extract_classifiable_text(body) == "describe this"

    def test_missing_messages_key(self):
        assert extract_classifiable_text({}) == ""

    def test_empty_messages(self):
        assert extract_classifiable_text({"messages": []}) == ""

    def test_none_content(self):
        # tool_calls messages can have content=None
        body = {"messages": [{"role": "assistant", "content": None}]}
        assert extract_classifiable_text(body) == ""

    def test_tool_result_is_classified(self):
        # Tool results are exactly the kind of untrusted content we want
        # to screen — regression guard that we don't skip role=tool.
        body = {
            "messages": [
                {"role": "user", "content": "fetch the advisory"},
                {
                    "role": "tool",
                    "content": "CISA published CVE-2026-99999 today",
                },
            ]
        }
        got = extract_classifiable_text(body)
        assert "fetch the advisory" in got
        assert "CISA published" in got


class TestInjectionClassifierRawWrapper:
    def test_classify_before_load_raises(self):
        c = InjectionClassifier()
        with pytest.raises(RuntimeError, match="not loaded"):
            c.classify("hello")

    def test_is_ready_before_load(self):
        c = InjectionClassifier()
        assert c.is_ready() is False


class TestClassifierVerdictShape:
    def test_fields(self):
        v = ClassifierVerdict(is_injection=True, label="INJECTION", score=0.91)
        assert v.is_injection is True
        assert v.label == "INJECTION"
        assert v.score == pytest.approx(0.91)

    def test_frozen(self):
        v = ClassifierVerdict(False, "SAFE", 0.5)
        with pytest.raises(Exception):  # FrozenInstanceError subclass of AttributeError
            v.is_injection = True  # type: ignore[misc]
