#!/usr/bin/env bash
# docs/prompt-cache/gateway-patch.sh
#
# ┌───────────────────────────────────────────────────────────────────────┐
# │  DRAFT — NOT VERIFIED. Reads live container bundle, writes patched    │
# │  copy to $1 (default ~/.opendeclawed/patches/). Run from switch-fork. │
# └───────────────────────────────────────────────────────────────────────┘
#
# Extracts /app/dist/provider-attribution-*.js from the running openclaw
# gateway container, applies the one-line prompt-cache strip bypass from
# openclaw issue #61671, and writes it to the patches directory where it
# can be bind-mounted via docker-compose.override.yml.
#
# NOTE: The bundle filename contains a per-release hash (e.g. BlkKDy6k).
# This script discovers the current hash dynamically so it works across
# OpenClaw image upgrades — but the docker-compose.override.yml target:
# path is still per-release and needs regeneration on every SHA bump.

set -euo pipefail

OUT_DIR="${1:-${OPENDECLAWED_CONFIG_DIR:-$HOME/.opendeclawed}/patches}"
CONTAINER="opendeclawed-openclaw-gateway-1"

mkdir -p "$OUT_DIR"

# 1. Discover the current bundle filename
BUNDLE_NAME=$(docker exec "$CONTAINER" sh -c 'ls /app/dist/ | grep "^provider-attribution-.*\.js$" | head -1') \
  || { echo "FAIL: could not list /app/dist/ in $CONTAINER" >&2; exit 1; }
[[ -n "$BUNDLE_NAME" ]] || { echo "FAIL: no provider-attribution bundle found" >&2; exit 1; }

echo "[INFO] Discovered gateway bundle: $BUNDLE_NAME"

# 2. Extract to the patches dir
docker exec "$CONTAINER" cat "/app/dist/$BUNDLE_NAME" > "$OUT_DIR/$BUNDLE_NAME"

# 3. Sanity check: the expected pre-patch string is present
if ! grep -q 'shouldStripResponsesPromptCache: api !== void 0 && OPENAI_RESPONSES_APIS.has(api) && policy.usesExplicitProxyLikeEndpoint' "$OUT_DIR/$BUNDLE_NAME"; then
  echo "FAIL: expected pre-patch string not found in $BUNDLE_NAME — OpenClaw version may have moved. Audit before patching." >&2
  exit 2
fi

# 4. Apply the one-line rewrite (simplest form — flip the predicate to false)
sed -i.bak \
  's/shouldStripResponsesPromptCache: api !== void 0 && OPENAI_RESPONSES_APIS.has(api) && policy.usesExplicitProxyLikeEndpoint/shouldStripResponsesPromptCache: false/g' \
  "$OUT_DIR/$BUNDLE_NAME"

# 5. Verify the sed landed exactly once
HITS=$(grep -c 'shouldStripResponsesPromptCache: false' "$OUT_DIR/$BUNDLE_NAME" || true)
if [[ "$HITS" != "1" ]]; then
  echo "FAIL: expected exactly 1 patched occurrence, got $HITS" >&2
  exit 3
fi

rm -f "$OUT_DIR/$BUNDLE_NAME.bak"
echo "[OK] Patched bundle written to $OUT_DIR/$BUNDLE_NAME"
echo "[OK] Bind-mount via: $OUT_DIR/$BUNDLE_NAME:/app/dist/$BUNDLE_NAME:ro"
