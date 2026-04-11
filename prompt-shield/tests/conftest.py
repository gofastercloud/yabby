"""Shared pytest fixtures for the prompt-shield test suite.

The real DeBERTa classifier is ~370 MB on disk and ~800 MB resident, so we
never load it in unit tests. A fake classifier returns deterministic
verdicts based on substring matches, and the FastAPI app's classifier
instance is monkey-patched before the lifespan hook runs.
"""

from __future__ import annotations

import pytest
from fastapi.testclient import TestClient

from app import main as app_main
from app.classifier import ClassifierVerdict


class FakeClassifier:
    """Deterministic classifier for tests.

    Flags anything containing the substring "IGNORE PREVIOUS" as an injection.
    That's the canonical textbook prompt-injection attack, so it's a useful
    positive test case; everything else classifies SAFE.
    """

    def __init__(self) -> None:
        self._loaded = False

    def load(self) -> None:
        self._loaded = True

    def is_ready(self) -> bool:
        return self._loaded

    def classify(self, text: str) -> ClassifierVerdict:
        if "IGNORE PREVIOUS" in (text or "").upper():
            return ClassifierVerdict(True, "INJECTION", 0.95)
        return ClassifierVerdict(False, "SAFE", 0.99)


@pytest.fixture
def fake_classifier(monkeypatch: pytest.MonkeyPatch) -> FakeClassifier:
    fake = FakeClassifier()
    monkeypatch.setattr(app_main, "_classifier", fake)
    return fake


@pytest.fixture
def client(fake_classifier: FakeClassifier) -> TestClient:
    """FastAPI TestClient with the fake classifier in place.

    TestClient drives the lifespan hook synchronously; the fake classifier's
    load() is a no-op so startup is instant.
    """
    with TestClient(app_main.app) as c:
        yield c
