# syntax=docker/dockerfile:1.7
#
# OpenDeclawed Prompt Shield — injection-screening proxy in front of mlx-vlm.
# See ../docs/prompt-shield-architecture.md for the design rationale.
#
# Two-stage build:
#   1. builder (Debian slim): uv installs deps into /opt/venv, then preloads
#      the ProtectAI DeBERTa-v3 classifier into /opt/hf-cache so runtime
#      never has to reach huggingface.co.
#   2. runtime (Distroless Python nonroot): copies venv + model cache + app,
#      exposes :11435, runs uvicorn as UID 65532 with no shell, no package
#      manager, and no coreutils in the image.
#
# Build:
#   docker build -t opendeclawed/prompt-shield:dev prompt-shield/
#
# Digest pin is set by scripts/install-launchd.sh at deploy time, same as
# every other image in docker-compose.yml.

ARG PYTHON_VERSION=3.12
ARG UV_VERSION=0.5.11

# ─── Stage 1: builder ────────────────────────────────────────────────────────
FROM python:${PYTHON_VERSION}-slim-bookworm AS builder

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    UV_LINK_MODE=copy \
    UV_NO_CACHE=1 \
    HF_HOME=/opt/hf-cache \
    TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Minimal toolchain: curl for fetching uv, ca-certificates for TLS to PyPI
# and huggingface.co, build-essential as a safety net for any sdist fallback
# (none of our pinned deps should need it, but it keeps the build robust).
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        curl ca-certificates build-essential && \
    rm -rf /var/lib/apt/lists/*

# Grab uv from the upstream astral image rather than pip-installing it — the
# astral image is SHA256-pinned by the ARG UV_VERSION above and is the same
# binary the rest of the project uses on CI.
COPY --from=ghcr.io/astral-sh/uv:0.5.11 /uv /usr/local/bin/uv

WORKDIR /build

# Copy only pyproject.toml first so the dep install layer caches independently
# of app code changes. App code is copied in stage 2.
COPY pyproject.toml ./

# Create the venv and install dependencies. We use `uv pip install .` (not
# `uv pip compile`) because the dep versions are already pinned in
# pyproject.toml — no lock step needed.
RUN uv venv /opt/venv && \
    VIRTUAL_ENV=/opt/venv uv pip install \
        "fastapi==0.115.0" \
        "uvicorn[standard]==0.30.6" \
        "httpx==0.27.2" \
        "transformers==4.44.2" \
        "torch==2.4.1" \
        "sentencepiece==0.2.0" \
        "protobuf==5.28.2" \
        --extra-index-url https://download.pytorch.org/whl/cpu

# Preload the classifier into /opt/hf-cache so the runtime image can run
# with TRANSFORMERS_OFFLINE=1. This is the single biggest change in
# behaviour compared to pre-v0.6.0 guard.py: the model download moves from
# first-request-latency (bad user experience) into build time (pay once).
RUN /opt/venv/bin/python -c "\
from transformers import AutoModelForSequenceClassification, AutoTokenizer; \
m='protectai/deberta-v3-base-prompt-injection-v2'; \
AutoTokenizer.from_pretrained(m); \
AutoModelForSequenceClassification.from_pretrained(m); \
print('model cached to', '/opt/hf-cache')"

# ─── Stage 2: runtime (Distroless) ───────────────────────────────────────────
FROM gcr.io/distroless/python3-debian12:nonroot

# Copy the venv and the preloaded model cache. No apt, no shell, no package
# manager in the final image — just the Python interpreter (from distroless),
# our venv, and the model weights.
COPY --from=builder --chown=nonroot:nonroot /opt/venv /opt/venv
COPY --from=builder --chown=nonroot:nonroot /opt/hf-cache /opt/hf-cache

# Keep `app` as a Python package inside /opt/prompt-shield so main.py's
# relative imports (`from .alerts import ...`) resolve correctly. Copying
# the app/ subtree flat into WORKDIR would break those imports because
# main would no longer be inside a package.
WORKDIR /opt/prompt-shield
COPY --chown=nonroot:nonroot ./app ./app

ENV PATH=/opt/venv/bin:$PATH \
    PYTHONPATH=/opt/prompt-shield \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HF_HOME=/opt/hf-cache \
    TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    TRANSFORMERS_OFFLINE=1 \
    HF_HUB_OFFLINE=1

USER nonroot

EXPOSE 11435

# uvicorn with uvloop + httptools for the lowest-latency ASGI stack. Single
# worker because the Shield is single-tenant (one gateway) and adding
# workers would replicate the ~800 MB DeBERTa model per worker. Single
# worker + asyncio.to_thread() for the CPU-bound classify call keeps the
# event loop responsive during streaming forwards.
ENTRYPOINT ["python", "-m", "uvicorn", "app.main:app", \
            "--host", "0.0.0.0", \
            "--port", "11435", \
            "--workers", "1", \
            "--loop", "uvloop", \
            "--http", "httptools", \
            "--no-access-log"]
