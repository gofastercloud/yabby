"""OpenDeclawed Prompt Shield — injection-screening proxy in front of mlx-vlm.

See docs/prompt-shield-architecture.md for the design rationale.

This package is intentionally minimal. The entire request-handling surface
lives in main.py; classifier logic in classifier.py; the Telegram alert
helper in alerts.py. Keep it that way — the Shield is defence-in-depth,
not a load-bearing control, and should not grow.
"""
