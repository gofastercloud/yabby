"""Prompt-injection classifier — ProtectAI DeBERTa-v3 via transformers.

Lifted straight out of the pre-v0.6.0 scripts/guard.py with the same
MODEL_ID, THRESHOLD, MAX_TOKENS, and INJECTION_LABELS. The upgrade path
is identical for both guard.py callers and Shield callers: if you change
the model, change it in exactly one place — here.

CPU-only deliberately. The classifier is ~30-50 ms per request on
M4 Pro CPU, which is negligible compared to the 500-3000 ms mlx-vlm
prefill+decode that follows. Metal/MPS loading would add non-trivial
startup overhead and balloon the image (pytorch-metal wheels are not
small).
"""

from __future__ import annotations

import logging
import os
from dataclasses import dataclass
from typing import Optional

logger = logging.getLogger("prompt-shield.classifier")

MODEL_ID = "protectai/deberta-v3-base-prompt-injection-v2"
THRESHOLD = 0.85
MAX_TOKENS = 512
MAX_CHARS = 4000
INJECTION_LABELS = ("INJECTION", "JAILBREAK")


@dataclass(frozen=True)
class ClassifierVerdict:
    is_injection: bool
    label: str
    score: float


class InjectionClassifier:
    """Synchronous wrapper around a transformers text-classification pipeline.

    Instantiate once at app startup (in the FastAPI lifespan hook). The
    pipeline itself is not async-safe — run calls via asyncio.to_thread()
    in the request path to avoid blocking the event loop during the ~30 ms
    inference.
    """

    def __init__(self) -> None:
        self._pipeline = None

    def load(self) -> None:
        """Load the model. Runs synchronously; ~5 s from on-disk cache."""
        from transformers import pipeline  # lazy import so tests can mock

        logger.info("loading classifier model=%s", MODEL_ID)
        self._pipeline = pipeline(
            "text-classification",
            model=MODEL_ID,
            device=-1,  # CPU
            truncation=True,
            max_length=MAX_TOKENS,
        )
        logger.info("classifier ready")

    def is_ready(self) -> bool:
        return self._pipeline is not None

    def classify(self, text: str) -> ClassifierVerdict:
        """Run the classifier on a bounded-length input.

        Empty input is treated as SAFE — there's nothing for the classifier
        to flag, and returning an injection verdict would reject every
        empty-body probe (including healthchecks of upstream models).
        """
        if self._pipeline is None:
            raise RuntimeError("classifier not loaded")

        stripped = (text or "").strip()
        if not stripped:
            return ClassifierVerdict(False, "EMPTY", 0.0)

        result = self._pipeline(stripped[:MAX_CHARS])
        label = str(result[0]["label"])
        score = float(result[0]["score"])
        is_injection = label.upper() in INJECTION_LABELS and score >= THRESHOLD
        return ClassifierVerdict(is_injection, label, score)


def extract_classifiable_text(body: dict) -> str:
    """Pull everything we want to screen out of an OpenAI-compatible request.

    OpenAI chat completions use `messages: [{role, content}, ...]` where
    `content` is either a string or a list of content parts. We concatenate
    the string content of every message (regardless of role) with newline
    separators. Tool results and assistant messages are included because
    the injection threat model is "untrusted content poisons the agent's
    instructions", and tool results are exactly that kind of untrusted
    content.

    Non-string content parts (image_url, audio, etc.) are ignored — we
    don't have a way to classify binary content, and the project only
    uses text-only Gemma prompts today.
    """
    parts: list[str] = []
    for msg in body.get("messages", []) or []:
        content = msg.get("content")
        if isinstance(content, str):
            parts.append(content)
        elif isinstance(content, list):
            for p in content:
                if isinstance(p, dict) and p.get("type") == "text":
                    text = p.get("text")
                    if isinstance(text, str):
                        parts.append(text)
    return "\n".join(parts)
