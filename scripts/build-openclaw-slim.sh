#!/usr/bin/env bash
# scripts/build-openclaw-slim.sh — Build the slim openclaw gateway image.
#
# Clones the upstream openclaw repo (shallow), builds with OPENCLAW_VARIANT=slim
# (which selects node:24-bookworm-slim as the base instead of the full bookworm
# image), and tags the result as yabby/openclaw-gateway:slim.
#
# Why: the full upstream image ships 419 packages including ImageMagick, zlib-dev,
# OpenEXR, libaom3, and SQLite-dev — all build-time dependencies that were never
# cleaned up. These produce 32 of the 34 critical CVEs in the image. The slim
# variant uses node:24-bookworm-slim which doesn't include any of them. sharp
# bundles its own libvips; sqlite-vec is statically linked — neither needs the
# system packages at runtime.
#
# Result: 34 → 2 critical CVEs, 2.4 GB → 1.55 GB image size.
#
# Usage:
#   bash scripts/build-openclaw-slim.sh
#   OPENCLAW_TAG=2026.3.24 bash scripts/build-openclaw-slim.sh
set -euo pipefail

BLUE='\033[0;34m'; GREEN='\033[0;32m'; RESET='\033[0m'
info() { printf "${BLUE}[INFO]${RESET}  %s\n" "$*"; }
ok()   { printf "${GREEN}[OK]${RESET}    %s\n" "$*"; }

OPENCLAW_TAG="${OPENCLAW_TAG:-}"
BUILD_DIR="${BUILD_DIR:-/tmp/openclaw-slim-build}"
IMAGE_NAME="yabby/openclaw-gateway:slim"

# Clone upstream (shallow, specific tag if given)
if [[ -d "$BUILD_DIR/.git" ]]; then
  info "Reusing existing clone at $BUILD_DIR"
  cd "$BUILD_DIR"
  git fetch --depth 1 origin
  git reset --hard origin/HEAD
else
  info "Cloning openclaw upstream..."
  if [[ -n "$OPENCLAW_TAG" ]]; then
    git clone --depth 1 --branch "$OPENCLAW_TAG" https://github.com/openclaw/openclaw.git "$BUILD_DIR"
  else
    git clone --depth 1 https://github.com/openclaw/openclaw.git "$BUILD_DIR"
  fi
  cd "$BUILD_DIR"
fi

COMMIT="$(git rev-parse --short HEAD)"
info "Building slim variant from commit $COMMIT..."

docker build \
  --build-arg OPENCLAW_VARIANT=slim \
  -t "$IMAGE_NAME" \
  .

ok "Built $IMAGE_NAME (commit $COMMIT)"
docker images "$IMAGE_NAME" --format 'Size: {{.Size}}'

info "Scan with: grype $IMAGE_NAME"
