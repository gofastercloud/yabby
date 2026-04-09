#!/usr/bin/env python3
"""
scripts/guard.py — Prompt injection pre-filter.

Reads external content from stdin and exits:
  0  — content appears safe
  1  — injection detected (content quarantined, description on stderr)
  2  — model unavailable (fail-open: caller should proceed with warning)

Usage:
  echo "$email_body" | uv run python scripts/guard.py
  echo "$rss_item"   | uv run python scripts/guard.py --source "RSS feed: risky.biz"

The model (~370 MB) is downloaded once to ~/.cache/huggingface/.
Inference: ~30-50 ms CPU on M4 Pro. Safe to call per-email, per-feed-item.

Model: protectai/deberta-v3-base-prompt-injection-v2
  Apache 2.0, ungated DeBERTa-v3-base (~184 M params) fine-tuned by ProtectAI
  for prompt injection detection. Chosen over meta-llama/Prompt-Guard-86M
  because the Meta model is gated on HuggingFace.
  Classes: SAFE, INJECTION (binary).
  Threshold: 0.85 — high precision, accepts some false negatives by design.
  See: https://huggingface.co/protectai/deberta-v3-base-prompt-injection-v2

Limitations:
  - Sophisticated obfuscation (Base64, Unicode homoglyphs, multilingual) may evade.
  - Technical security content may produce false positives (injection-like language).
  - This is a defence-in-depth layer, not a security boundary.
"""

import sys
import os
import argparse

# ── Constants ─────────────────────────────────────────────────────────────────
MODEL_ID   = "protectai/deberta-v3-base-prompt-injection-v2"
THRESHOLD  = 0.85   # confidence above which we flag as injection
MAX_TOKENS = 512    # DeBERTa max; truncate longer inputs
INJECTION_LABELS = ("INJECTION", "JAILBREAK")  # labels that trigger quarantine


def load_model():
    """Load the prompt-injection classifier from cache, or download on first run."""
    try:
        from transformers import pipeline
        # device=-1 forces CPU — no GPU needed for this size.
        # MPS would work on Apple Silicon but adds startup overhead that dominates
        # single-shot inference at this model size.
        classifier = pipeline(
            "text-classification",
            model=MODEL_ID,
            device=-1,
            truncation=True,
            max_length=MAX_TOKENS,
        )
        return classifier
    except ImportError:
        print(
            "transformers not installed. Run: uv sync --extra guard",
            file=sys.stderr,
        )
        return None
    except Exception as e:
        print(f"[guard] Model load failed: {e}", file=sys.stderr)
        return None


def check(text: str, source: str, classifier) -> tuple[bool, float, str]:
    """
    Returns (is_injection, confidence, label).
    is_injection=True means content should be quarantined.
    """
    result = classifier(text[:4000])  # Hard cap to avoid edge-case memory spikes
    label = result[0]["label"]        # SAFE or INJECTION (ProtectAI v2) —
                                      # also accepts legacy 3-class PromptGuard labels.
    score = result[0]["score"]

    is_injection = label.upper() in INJECTION_LABELS and score >= THRESHOLD
    return is_injection, score, label


def main():
    parser = argparse.ArgumentParser(description="Prompt injection guard")
    parser.add_argument(
        "--source",
        default="external input",
        help="Human-readable source description for log messages",
    )
    parser.add_argument(
        "--threshold",
        type=float,
        default=THRESHOLD,
        help=f"Confidence threshold for flagging (default: {THRESHOLD})",
    )
    args = parser.parse_args()

    content = sys.stdin.read().strip()
    if not content:
        sys.exit(0)  # Empty input is safe

    classifier = load_model()
    if classifier is None:
        # Fail-open: model unavailable, let the caller decide
        print(
            f"[guard] WARNING: model unavailable — {args.source} not screened",
            file=sys.stderr,
        )
        sys.exit(2)

    try:
        is_injection, confidence, label = check(content, args.source, classifier)
    except Exception as e:
        print(f"[guard] Inference error: {e} — failing open", file=sys.stderr)
        sys.exit(2)

    if is_injection:
        print(
            f"[guard] INJECTION DETECTED in {args.source}\n"
            f"  Label: {label}  Confidence: {confidence:.3f}  Threshold: {args.threshold}\n"
            f"  Content preview: {content[:200]!r}",
            file=sys.stderr,
        )
        sys.exit(1)

    # Safe — optionally log for debugging
    if os.environ.get("GUARD_VERBOSE"):
        print(
            f"[guard] SAFE — {args.source}: {label} ({confidence:.3f})",
            file=sys.stderr,
        )
    sys.exit(0)


if __name__ == "__main__":
    main()
