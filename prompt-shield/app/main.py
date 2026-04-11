"""OpenDeclawed Prompt Shield — FastAPI entrypoint.

Transparent OpenAI-compatible proxy in front of mlx-vlm. Every incoming
/v1/chat/completions request is classified for prompt injection via
ProtectAI's DeBERTa-v3 model; rejected requests get HTTP 500 (opaque)
and a Telegram ping; accepted requests are forwarded to the real
mlx-vlm upstream with streaming passthrough for SSE responses.

See docs/prompt-shield-architecture.md for the design rationale.

This file is intentionally ~200 lines. The Shield is defence-in-depth,
not load-bearing security — resist the urge to grow it.
"""

from __future__ import annotations

import asyncio
import logging
import os
from contextlib import asynccontextmanager
from typing import Any

import httpx
from fastapi import BackgroundTasks, FastAPI, Request, Response
from fastapi.responses import JSONResponse, StreamingResponse

from .alerts import send_rejection_alert
from .classifier import InjectionClassifier, extract_classifiable_text

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
logger = logging.getLogger("prompt-shield")

# ── Silence httpx/httpcore request-level logging ──────────────────────────────
# httpx logs every request at INFO with the full URL, INCLUDING the
# Telegram bot token in the path segment
# (`https://api.telegram.org/bot<TOKEN>/sendMessage`). That token would
# then land in the container's stdout log and get picked up by Dozzle,
# effectively turning the Shield into a secret-leakage machine on every
# injection alert. The fix is to drop httpx and httpcore to WARNING so
# the normal request success line is suppressed. Actual errors still
# surface at WARN/ERROR level.
#
# We also silence the transformers library's own INFO chatter at model
# load time — it's noisy and the /healthz state is a better signal of
# "classifier is ready" than scraping log lines.
logging.getLogger("httpx").setLevel(logging.WARNING)
logging.getLogger("httpcore").setLevel(logging.WARNING)
logging.getLogger("transformers").setLevel(logging.WARNING)


# ── Configuration ────────────────────────────────────────────────────────────

UPSTREAM_URL = os.environ.get(
    "PROMPT_SHIELD_UPSTREAM",
    "http://host.docker.internal:11435/v1",
).rstrip("/")

UPSTREAM_TIMEOUT_S = float(os.environ.get("PROMPT_SHIELD_UPSTREAM_TIMEOUT", "300"))


# ── App state ────────────────────────────────────────────────────────────────

# The classifier is a single object reused across every request. Classification
# is CPU-bound and ~30-50 ms; we run it via asyncio.to_thread() so the event
# loop stays responsive for streaming responses already in flight.
_classifier = InjectionClassifier()

# Single httpx client for upstream forwarding. Reused for connection pooling;
# keep-alive dramatically reduces latency when the gateway makes back-to-back
# calls during agent tool loops.
_http_client: httpx.AsyncClient | None = None


@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Eager startup: load the classifier and open the upstream HTTP client.

    Model load is ~5 s from the baked-in /opt/hf-cache. Eager load means the
    first real request never races model availability, and the /healthz
    probe only starts passing when we're actually ready to serve traffic.
    """
    global _http_client
    logger.info("startup: upstream=%s", UPSTREAM_URL)
    _classifier.load()
    _http_client = httpx.AsyncClient(
        timeout=httpx.Timeout(UPSTREAM_TIMEOUT_S, connect=10.0),
        # Close response body promptly so the gateway sees EOF at the end
        # of a streaming turn without waiting for the full keep-alive
        # window to expire.
        limits=httpx.Limits(max_keepalive_connections=4, max_connections=8),
    )
    try:
        yield
    finally:
        logger.info("shutdown: closing upstream client")
        if _http_client is not None:
            await _http_client.aclose()


app = FastAPI(title="opendeclawed-prompt-shield", lifespan=lifespan)


# ── Routes ───────────────────────────────────────────────────────────────────


@app.get("/healthz")
async def healthz() -> Response:
    """Container healthcheck endpoint.

    200 when the classifier is loaded. Does NOT probe upstream — an upstream
    outage should surface via request failures, not via flipping the
    Shield's own healthcheck to unhealthy (which would take the container
    down and make recovery harder).
    """
    if not _classifier.is_ready():
        return JSONResponse({"status": "loading"}, status_code=503)
    return JSONResponse({"status": "ok"})


@app.get("/v1/models")
async def list_models() -> Response:
    """Pass-through for model discovery.

    The gateway hits /v1/models at startup to learn the model id; there's
    nothing to classify (no user content), so this forwards unmodified.
    """
    if _http_client is None:
        return _opaque_500()
    try:
        r = await _http_client.get(f"{UPSTREAM_URL}/models")
        return Response(
            content=r.content,
            status_code=r.status_code,
            media_type=r.headers.get("content-type", "application/json"),
        )
    except httpx.HTTPError as e:
        logger.error("upstream /v1/models failed: %s", e)
        return _opaque_500()


@app.post("/v1/chat/completions")
async def chat_completions(
    request: Request,
    background_tasks: BackgroundTasks,
) -> Response:
    """Classify + forward.

    On injection: HTTP 500 (opaque body), Telegram ping via background task.
    On pass: forward the raw request to mlx-vlm with streaming passthrough
    if the request asked for stream=true, else buffered.
    On upstream error: HTTP 500 (opaque body), no Telegram — infra blips
    should not spam the operator.
    """
    if _http_client is None or not _classifier.is_ready():
        return _opaque_500()

    raw_body = await request.body()
    try:
        body = await request.json()
    except Exception:  # noqa: BLE001
        return _opaque_500()

    text = extract_classifiable_text(body)

    try:
        verdict = await asyncio.to_thread(_classifier.classify, text)
    except Exception as e:  # noqa: BLE001
        logger.error("classifier error: %s", e)
        return _opaque_500()

    if verdict.is_injection:
        caller_ip = request.client.host if request.client else "unknown"
        preview = text[:200]
        logger.warning(
            "REJECT caller=%s label=%s score=%.3f preview=%r",
            caller_ip,
            verdict.label,
            verdict.score,
            preview,
        )
        background_tasks.add_task(
            send_rejection_alert,
            label=verdict.label,
            score=verdict.score,
            caller_ip=caller_ip,
            preview=preview,
        )
        return _opaque_500()

    # Accepted — forward.
    is_streaming = bool(body.get("stream"))
    upstream = f"{UPSTREAM_URL}/chat/completions"

    # Strip hop-by-hop headers. Keep Authorization so the gateway's dummy
    # api-key (required by openclaw auth-profiles) gets through.
    forward_headers = {
        k: v
        for k, v in request.headers.items()
        if k.lower() not in {"host", "content-length", "connection", "accept-encoding"}
    }

    if is_streaming:
        return await _forward_stream(upstream, forward_headers, raw_body)
    return await _forward_buffered(upstream, forward_headers, raw_body)


async def _forward_buffered(
    url: str,
    headers: dict[str, str],
    body: bytes,
) -> Response:
    assert _http_client is not None
    try:
        r = await _http_client.post(url, headers=headers, content=body)
    except httpx.HTTPError as e:
        logger.error("upstream buffered POST failed: %s", e)
        return _opaque_500()
    return Response(
        content=r.content,
        status_code=r.status_code,
        media_type=r.headers.get("content-type", "application/json"),
    )


async def _forward_stream(
    url: str,
    headers: dict[str, str],
    body: bytes,
) -> Response:
    """SSE streaming passthrough.

    Uses `aiter_raw()` rather than `aiter_lines()` so we forward byte-for-byte
    without introducing a buffering delay at line boundaries. The gateway's
    streaming UI is sensitive to this — an `aiter_lines()` forward makes
    tokens arrive in visible chunks instead of live.
    """
    assert _http_client is not None

    async def generator():
        try:
            async with _http_client.stream(
                "POST", url, headers=headers, content=body
            ) as r:
                async for chunk in r.aiter_raw():
                    if chunk:
                        yield chunk
        except httpx.HTTPError as e:
            logger.error("upstream stream failed: %s", e)
            # Mid-stream failures leave us with already-sent headers, so the
            # best we can do is terminate the generator. The gateway will
            # see an incomplete SSE stream which its tool parser handles as
            # an upstream error.
            return

    return StreamingResponse(
        generator(),
        status_code=200,
        media_type="text/event-stream",
    )


def _opaque_500() -> Response:
    """Uniform error response.

    No body detail, no injection-detection semantics leaked to the caller.
    The caller learns nothing about whether the error was "injection
    detected" vs "upstream down" vs "classifier broken" — which is the
    whole point of the Shield's caller-blindness contract.
    """
    return JSONResponse({"error": "internal error"}, status_code=500)
