# opendeclawed-prompt-shield

Injection-screening proxy in front of `mlx_vlm.server`.

This subproject lives inside the OpenDeclawed repo. It is **not** a
standalone library — it is a deployment-coupled component of the
OpenDeclawed stack. See [`docs/prompt-shield-architecture.md`](../docs/prompt-shield-architecture.md)
for the full design rationale and threat model.

## What it does

- Receives every LLM request the OpenClaw gateway makes (via a
  one-line `extra_hosts` hijack in `docker-compose.yml` — callers
  still think they're talking to `http://host.docker.internal:11435/v1`
  directly).
- Runs the request body through ProtectAI's DeBERTa-v3 prompt-injection
  classifier (~30-50 ms CPU).
- Forwards clean requests to the real `mlx_vlm.server` on the host
  with full SSE streaming passthrough.
- Rejects flagged requests with an opaque HTTP 500 and a Telegram
  ping to the operator.

## What it is not

- **Not a security boundary.** Defence-in-depth. The real controls
  are the egress firewall, isolated-session cron, read-only rootfs,
  SHA256-pinned images, and FileVault. If the host is compromised
  the Shield offers zero protection.
- **Not an output sanitiser.** Scans the request, not the response.
- **Not a rate limiter.** Single-tenant; queueing was explicitly
  descoped from v0.6.0.
- **Not standalone-ready.** Do not factor it out into a separate
  repo without also producing the documentation, generalisation,
  and threat-model work that a public OSS release requires. That
  work is explicitly deferred.

## Repo layout

```
prompt-shield/
├── Dockerfile              # two-stage Distroless Python build
├── pyproject.toml          # pinned deps (≥14 days old per supply-chain gate)
├── README.md               # you are here
├── app/
│   ├── __init__.py
│   ├── main.py             # FastAPI entrypoint, routes, forwarding
│   ├── classifier.py       # DeBERTa wrapper + content extraction
│   └── alerts.py           # Telegram rejection alerting
└── tests/
    ├── conftest.py         # fake classifier fixture, stub http client
    ├── test_main.py        # route-level contracts (clean, reject, stream)
    ├── test_classifier.py  # extract_classifiable_text + wrapper behaviour
    └── test_alerts.py      # MarkdownV2 escaping + fire-and-forget contract
```

## Running the tests

Tests mock the classifier and upstream HTTP so they don't need torch
or the 370 MB model download:

```sh
cd prompt-shield
PYTHONPATH=. uv run --no-project --python 3.12 \
    --with 'fastapi==0.115.0' \
    --with 'uvicorn[standard]==0.30.6' \
    --with 'httpx==0.27.2' \
    --with 'pytest>=8.0.0' \
    --with 'pytest-asyncio>=0.23.0' \
    python -m pytest tests/ -v
```

CI runs the same command. A dedicated job in `.github/workflows/ci.yml`
keeps this fast (< 1 s) by avoiding torch entirely.

## Building the image

```sh
docker build -t opendeclawed/prompt-shield:dev prompt-shield/
```

First build pulls the base images and the DeBERTa model (~400 MB
combined); subsequent builds hit the docker layer cache. The final
Distroless image is ~1.3 GB (torch CPU wheel + sentencepiece +
transformers + model weights — DeBERTa is not tiny).

## Configuration

Environment variables consumed at runtime:

| Var | Default | Purpose |
|---|---|---|
| `PROMPT_SHIELD_UPSTREAM` | `http://host.docker.internal:11435/v1` | Real mlx-vlm endpoint. |
| `PROMPT_SHIELD_UPSTREAM_TIMEOUT` | `300` | Per-request timeout, seconds. 300 s accommodates long Gemma decode turns. |
| `TELEGRAM_BOT_TOKEN` | unset → alerts off | Rejection alert routing. Injected via `secrets.env`. |
| `TELEGRAM_USER_ID` | unset → alerts off | Operator chat id. Injected via `secrets.env`. |
| `LOG_LEVEL` | `INFO` | Python logging level. |

## Updating the classifier

Change the `MODEL_ID` constant in `app/classifier.py` (and the
Dockerfile's preload step). That's the only place. Keep the API
stable — the rest of the code treats the classifier as an opaque
`classify(text) → ClassifierVerdict` function.

## Changelog

See the root [`CHANGELOG.md`](../CHANGELOG.md). This subproject
versions in lockstep with the OpenDeclawed parent project.
