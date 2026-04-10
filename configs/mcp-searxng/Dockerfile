# Pre-bakes mcp-searxng + supergateway so the SSE wrapper has zero npm
# download latency on first connection (OpenClaw's MCP client times out at
# 30s and `npx -y mcp-searxng` cold-cache is slower than that on arm64).
FROM supercorp/supergateway@sha256:095acf4471e142553c1a5514aa5e480abbc5885d00549d4a3481cc70eac53889
USER root
RUN npm install -g mcp-searxng \
 && npm cache clean --force
USER node
ENTRYPOINT ["supergateway"]
