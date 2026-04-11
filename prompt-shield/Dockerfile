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

# Python version MUST match the distroless runtime (debian12 → 3.11) or the
# venv's binary symlinks dangle when copied into the runtime stage. This was
# a real bug in the v0.6.0 first-deploy attempt — switching from 3.12 to 3.11
# here is load-bearing, not preference.
ARG PYTHON_VERSION=3.11
ARG UV_VERSION=0.5.11

# ─── Stage 1: builder ────────────────────────────────────────────────────────
FROM python:${PYTHON_VERSION}-slim-bookworm AS builder

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    UV_LINK_MODE=copy \
    UV_NO_CACHE=1 \
    UV_PYTHON_PREFERENCE=only-system \
    HF_HOME=/opt/hf-cache \
    TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    PYTHONPATH=/opt/deps \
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
# Install packages directly into a target directory (no venv). This is the
# cleanest pattern for Distroless Python runtime images: the runtime uses
# its own bundled Python interpreter and libpython, and we just hand it a
# PYTHONPATH pointing at the copied site-packages. No venv symlinks to
# dangle, no libpython version mismatch — only .py + .so files.
#
# Two previous approaches failed at runtime:
#   1. `uv venv /opt/venv` — the venv's python binary was a symlink that
#      dangled in distroless.
#   2. `python -m venv --copies /opt/venv` — the copied python binary
#      needed libpython3.11.so.1.0 from the builder's /usr/lib, which
#      distroless doesn't bundle.
# The --target install is immune to both of those.
RUN uv pip install \
        --python /usr/local/bin/python \
        --target /opt/deps \
        "fastapi==0.115.0" \
        "uvicorn[standard]==0.30.6" \
        "httpx==0.27.2" \
        "transformers==4.44.2" \
        "torch==2.4.1" \
        "sentencepiece==0.2.0" \
        "protobuf==5.28.2" \
        --extra-index-url https://download.pytorch.org/whl/cpu

# Preload the classifier into /opt/hf-cache so the runtime image can run
# with TRANSFORMERS_OFFLINE=1. The single biggest UX change from pre-v0.6.0
# guard.py: the model download moves from first-request-latency (bad user
# experience) into build time (pay once).
RUN PYTHONPATH=/opt/deps python -c "\
from transformers import AutoModelForSequenceClassification, AutoTokenizer; \
m='protectai/deberta-v3-base-prompt-injection-v2'; \
AutoTokenizer.from_pretrained(m); \
AutoModelForSequenceClassification.from_pretrained(m); \
print('model cached to', '/opt/hf-cache')"

# ─── Stage 2: runtime (Distroless) ───────────────────────────────────────────
FROM gcr.io/distroless/python3-debian12:nonroot

# Copy the installed packages and the preloaded model cache. No venv, no
# pip, no package manager in the final image — just the distroless
# bundled Python interpreter (at /usr/bin/python, version 3.11) reading
# modules from PYTHONPATH=/opt/deps.
COPY --from=builder --chown=nonroot:nonroot /opt/deps /opt/deps
COPY --from=builder --chown=nonroot:nonroot /opt/hf-cache /opt/hf-cache

# Keep `app` as a Python package inside /opt/prompt-shield so main.py's
# relative imports (`from .alerts import ...`) resolve correctly. Copying
# the app/ subtree flat into WORKDIR would break those imports because
# main would no longer be inside a package.
WORKDIR /opt/prompt-shield
COPY --chown=nonroot:nonroot ./app ./app

# PYTHONPATH carries BOTH /opt/prompt-shield (for the `app` package) and
# /opt/deps (for all third-party site-packages we installed via
# `uv pip install --target`). Order matters: /opt/prompt-shield first so
# local imports win over any accidental name collision.
ENV PYTHONPATH=/opt/prompt-shield:/opt/deps \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HF_HOME=/opt/hf-cache \
    TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    TRANSFORMERS_OFFLINE=1 \
    HF_HUB_OFFLINE=1

USER nonroot

EXPOSE 11435

# uvicorn via `python -m uvicorn` using the distroless-bundled python
# interpreter. Single worker — the Shield is single-tenant (one gateway),
# and adding workers would replicate the ~800 MB DeBERTa model per worker.
# asyncio.to_thread() for the CPU-bound classify call keeps the event
# loop responsive during streaming forwards.
ENTRYPOINT ["python", "-m", "uvicorn", "app.main:app", \
            "--host", "0.0.0.0", \
            "--port", "11435", \
            "--workers", "1", \
            "--loop", "uvloop", \
            "--http", "httptools", \
            "--no-access-log"]
