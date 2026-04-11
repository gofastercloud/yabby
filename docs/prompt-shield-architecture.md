# Prompt Shield — architecture

**Status:** active, v0.6.0
**Ships in:** v0.6.0
**Supersedes:** the scattered `scripts/guard.py` stopgaps added in v0.5.0
**Related:** [SECURITY.md](../SECURITY.md), [CHANGELOG.md](../CHANGELOG.md), [docs/performance.md](performance.md)

## Framing (read this first)

The Prompt Shield is **defence in depth**, not a load-bearing
security control. The real security posture of yabby comes
from the existing stack: firewall allowlists per container,
isolated-session cron, read-only rootfs, SHA256-pinned images,
`~/.yabby/secrets.env` mode 0600, FileVault. The Shield is a
cherry-on-top layer that closes three gaps:

1. **Centralisation.** Pre-v0.6.0, `scripts/guard.py` was invoked
   from six scripts (`post-daily-blog.sh`, `wiki-compile.sh`,
   `rss-summarize.sh`, `news-digest.sh`, `email-prioritize.sh`,
   `check-advisories.sh`) with slightly different glue each time
   and a fail-open exit code 2 when the model wasn't installed.
   That was a maintenance tax and a correctness hazard. Collapsing
   the checks into one network chokepoint means there's exactly
   one place where the classifier runs, one place where its
   behaviour is configured, and one place where a bypass can be
   added (or caught).
2. **Coverage.** `guard.py` only ran on content the script
   explicitly piped into it. The OpenClaw agent's own
   `web_fetch` / `web_search` / `read_email` tool paths bypassed
   it entirely — anything the agent pulled in during a live turn
   was unscreened. A proxy in front of mlx-vlm screens every
   prompt that reaches the model, regardless of how the content
   got there.
3. **Separation of controls.** Callers should not know injection
   screening exists. openclaw.json, cron scripts, and skills just
   see a standard OpenAI-compatible endpoint. A rejected prompt
   comes back as an opaque 500 — the caller learns nothing, the
   operator gets a Telegram ping out-of-band.

If you are reading this doc to justify adding more logic to the
Shield ("fancy consensus classifiers!", "multi-model voting!",
"prompt-response pairing!"): don't. It's a cherry-on-top layer.
Do the minimum that cleanly replaces `guard.py` plus adds the
firewall-level enforcement. Ceremony budget is bounded by the
framing.

## Goals

1. **One chokepoint, not six.** Every LLM request on the stack
   traverses one container. No other path to mlx-vlm exists from
   anywhere the agent runs.
2. **Caller-blind.** `openclaw/openclaw.json` stays 100% unchanged.
   The gateway keeps its existing `http://host.docker.internal:11435/v1`
   base URL. No new env vars, no config knobs, no bypass flags
   exposed to callers.
3. **Clean-fail.** Injection detected → bare HTTP 500 to the
   caller, Telegram ping to the operator, no content leaked in
   the error body. Proxy down → same 500, no fall-through to
   direct mlx-vlm.
4. **First-rate container hardening.** Distroless Python base,
   `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`,
   non-root UID, seccomp default, `tmpfs` for the HuggingFace cache.
5. **Streaming passthrough.** SSE / chunked responses from
   mlx-vlm must forward to the caller live, not buffered. A
   buffered forward would break the gateway's token-by-token
   rendering in the control UI.
6. **Zero tech debt.** `scripts/guard.py`, `scripts/test-guard.sh`,
   the `guard` optional-dependency extra in `pyproject.toml`, and
   all six script call sites are deleted in the same release. No
   feature flags, no fallbacks, no "legacy path" toggles.

## Non-goals

- **Not a security boundary.** If the host is already compromised,
  the Shield offers no protection. It exists to reduce the blast
  radius of *prompt injection* specifically, not lateral movement.
- **Not a secret redactor.** The classifier flags injection
  attempts, not PII or secrets.
- **Not an output sanitiser.** The Shield classifies the *request*
  (user / system messages from external content sources). Scanning
  the LLM's *response* for injection would be classifying the
  wrong thing — the threat is "untrusted content poisons the
  agent's instructions", not "the agent said something naughty".
- **Not a rate limiter.** mlx-vlm is single-tenant, single-client,
  and gated by its own token budget. A queue in front of it is
  unnecessary for this topology and was explicitly descoped from
  v0.6.0. Revisit if the dress rehearsal proves otherwise.
- **Not standalone-ready.** The Shield ships inside the
  yabby repo under `prompt-shield/` and is configured for
  this stack's topology. Extracting it into its own repo is a
  future exercise; do not add documentation or generalisation
  work for that now.

## Topology

```
┌──────────────────────── macOS host ────────────────────────┐
│                                                            │
│   ┌────────────────┐        ┌────────────────────────┐     │
│   │ mlx_vlm.server │        │ Docker / OrbStack VM   │     │
│   │ 127.0.0.1:11435│        │                        │     │
│   │  (Gemma 4      │        │  ┌──────────────────┐  │     │
│   │   + TurboQuant │◄───────┼──┤ prompt-shield    │  │     │
│   │   via launchd) │ allow  │  │ 172.28.0.40:11435│  │     │
│   └────────────────┘ :11435 │  │ Distroless Python│  │     │
│          ▲                  │  │ DeBERTa-v3       │  │     │
│          │                  │  └──────────────────┘  │     │
│          │                  │          ▲             │     │
│          │                  │          │ allow       │     │
│          │                  │          │ :11435      │     │
│          │                  │  ┌──────────────────┐  │     │
│          │ DENY all        │   │ openclaw-gateway │  │     │
│          │ gw→:11435       │   │ 172.28.0.10      │  │     │
│          └─────────────────┼── │ sees             │  │     │
│                            │   │ host.docker.     │  │     │
│                            │   │ internal →       │  │     │
│                            │   │ 172.28.0.40      │  │     │
│                            │   │ (extra_hosts     │  │     │
│                            │   │  hijack)         │  │     │
│                            │   └──────────────────┘  │     │
│                            │                        │     │
│                            │  egress-firewall       │     │
│                            │  (DOCKER-USER chain)   │     │
│                            └────────────────────────┘     │
└────────────────────────────────────────────────────────────┘
```

### The extra_hosts hijack

This is the single most load-bearing trick in the design. It's how
we keep `openclaw.json` untouched while rerouting every gateway LLM
call through the Shield.

**Before v0.6.0** (the historical state, also the value in
`openclaw.json` which we do NOT edit):

```yaml
openclaw-gateway:
  extra_hosts:
    - "host.docker.internal:host-gateway"
```

With this, `host.docker.internal` inside the gateway container
resolves to Docker's magic `host-gateway` pseudo-target, which in
practice is the OrbStack VM's bridge IP, which reaches
`mlx_vlm.server` on `127.0.0.1:11435`. The firewall currently
allows this connection explicitly
(`ipt -s "$GW_IP" -p tcp --dport 11435 -j ACCEPT`).

**From v0.6.0 onward:**

```yaml
openclaw-gateway:
  extra_hosts:
    - "host.docker.internal:172.28.0.40"
```

The gateway's `/etc/hosts` now points `host.docker.internal` at the
Prompt Shield container's static egress IP. openclaw.json still
reads `http://host.docker.internal:11435/v1` — it has no idea
anything changed. All LLM traffic lands on the Shield, which in
turn has its *own* `extra_hosts: ["host.docker.internal:host-gateway"]`
entry and forwards to the real mlx-vlm on the host.

The firewall (section below) removes the gateway's direct egress
to `:11435` and adds explicit rules so only the Shield can reach
the real mlx-vlm. Gateway cannot bypass by hardcoding an IP —
`openclaw.json` uses the hostname form, and the deny-all rule at
the end of the gateway's egress section (`ipt -s "$GW_IP" -j DROP`)
catches any attempt that isn't on the explicit allowlist.

### Static IP assignment

```
openclaw-egress (172.28.0.0/24):
  172.28.0.10  openclaw-gateway     (existing)
  172.28.0.20  dozzle               (existing)
  172.28.0.30  searxng              (existing)
  172.28.0.40  prompt-shield        (NEW in v0.6.0)
  172.28.0.50  radicale             (existing, egress-joined for port publish only)
  172.28.0.53  blocky               (existing)
```

The Shield does **not** need a leg on `openclaw-internal`. It only
needs to:

- Accept inbound connections from the gateway (arrives via the
  egress bridge because the gateway routes 172.28.0.40 via its
  172.28.0.10 interface).
- Reach the real `mlx_vlm.server` on the host (egress → host
  bridge via `host-gateway`).
- Reach Telegram (egress → 443).
- Resolve DNS via Blocky's egress IP (172.28.0.53).

## Container definition

### Dockerfile (Distroless Python, multi-stage)

Stage 1 — builder (Debian slim) runs `uv pip install` into a
virtualenv. The `protectai/deberta-v3-base-prompt-injection-v2`
model is downloaded at build time and baked into the image under
`/opt/hf-cache` so first-request latency does not include a
HuggingFace pull (which would also require egress to
`huggingface.co` at runtime, widening the firewall allowlist
unnecessarily).

Stage 2 — runtime (`gcr.io/distroless/python3-debian12:nonroot`)
copies the virtualenv + model cache and runs as the Distroless
`nonroot` user (UID 65532). No shell, no package manager, no
coreutils in the final image.

```dockerfile
# syntax=docker/dockerfile:1.7

ARG PYTHON_VERSION=3.12
ARG DEBIAN_VERSION=12

FROM python:${PYTHON_VERSION}-slim-bookworm AS builder
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 \
    UV_LINK_MODE=copy UV_NO_CACHE=1
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl ca-certificates build-essential && \
    rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.5.11 /uv /usr/local/bin/uv

WORKDIR /build
COPY pyproject.toml uv.lock ./
RUN uv venv /opt/venv && \
    uv pip install --python /opt/venv/bin/python -r <(uv pip compile pyproject.toml)

# Bake the classifier model into the image so first-request latency
# doesn't include a HuggingFace pull, and so runtime egress doesn't
# need huggingface.co on the firewall allowlist.
ENV HF_HOME=/opt/hf-cache TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1
RUN /opt/venv/bin/python -c "\
from transformers import AutoModelForSequenceClassification, AutoTokenizer; \
m='protectai/deberta-v3-base-prompt-injection-v2'; \
AutoTokenizer.from_pretrained(m); \
AutoModelForSequenceClassification.from_pretrained(m)"

FROM gcr.io/distroless/python3-debian${DEBIAN_VERSION}:nonroot
# Copy venv (Python deps) and preloaded model cache.
COPY --from=builder /opt/venv /opt/venv
COPY --from=builder /opt/hf-cache /opt/hf-cache
# Application code.
COPY --chown=nonroot:nonroot ./app /app
ENV PATH=/opt/venv/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 \
    HF_HOME=/opt/hf-cache TRANSFORMERS_CACHE=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    TRANSFORMERS_OFFLINE=1 HF_HUB_OFFLINE=1
USER nonroot
WORKDIR /app
EXPOSE 11435
ENTRYPOINT ["python", "-m", "uvicorn", "main:app", \
            "--host", "0.0.0.0", "--port", "11435", \
            "--workers", "1", "--loop", "uvloop", \
            "--http", "httptools", "--no-access-log"]
```

Digest pin via `scripts/install-launchd.sh` after first build, same
pattern as every other image.

### docker-compose.yml service block

Adds one new service and modifies one line of the existing gateway
(the extra_hosts hijack). The rest of the compose file is
unchanged.

```yaml
  # ── prompt-shield ─────────────────────────────────────────────────────────
  # Injection screening proxy in front of mlx-vlm. See
  # docs/prompt-shield-architecture.md. Defence-in-depth layer; not
  # load-bearing security. Callers (openclaw-gateway) see a standard
  # OpenAI-compatible endpoint at http://host.docker.internal:11435/v1
  # via the extra_hosts hijack on the gateway service below.
  prompt-shield:
    image: yabby/prompt-shield@sha256:DIGEST_SET_BY_install-launchd.sh
    read_only: true
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    init: true
    restart: unless-stopped
    user: "65532:65532"   # Distroless nonroot
    environment:
      TZ: ${TZ:-UTC}
      # Real mlx-vlm endpoint — resolved via extra_hosts below.
      PROMPT_SHIELD_UPSTREAM: "http://host.docker.internal:11435/v1"
      # Telegram alerts when a prompt is rejected. Both values come
      # from secrets.env via the env_file directive below.
      PROMPT_SHIELD_ALERT_CHANNEL: "telegram"
    env_file:
      - ${YABBY_SECRETS_ENV_FILE:-${YABBY_CONFIG_DIR:-$HOME/.yabby}/secrets.env}
    tmpfs:
      - /tmp:size=32m,mode=1777
    extra_hosts:
      # Shield talks to the REAL mlx-vlm on the host.
      - "host.docker.internal:host-gateway"
    networks:
      openclaw-egress:
        ipv4_address: 172.28.0.40
    dns:
      - 172.28.0.53    # Blocky, egress leg
    # Dozzle picks this up automatically — the json-file log driver is
    # Docker's default and Dozzle watches every container on the socket.
    # The label below just surfaces it in Dozzle's UI with a readable name.
    labels:
      dev.dozzle.group: "yabby"
      dev.dozzle.name: "prompt-shield"
    healthcheck:
      # Internal /healthz endpoint: 200 when model is loaded and upstream
      # is reachable, 503 otherwise. Uses the distroless-bundled python
      # urllib stdlib so there's no curl/wget to bundle.
      test:
        - "CMD"
        - "python"
        - "-c"
        - "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:11435/healthz', timeout=2).status==200 else 1)"
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 60s   # Model load takes ~5s even from on-disk cache.
    deploy:
      resources:
        limits:
          memory: 1024m   # DeBERTa-v3-base peaks ~800 MB resident on CPU.
          cpus: "1.0"
```

And the one-line hijack on the gateway:

```diff
   openclaw-gateway:
     ...
     extra_hosts:
-      - "host.docker.internal:host-gateway"
+      # v0.6.0: host.docker.internal is hijacked to point at the
+      # prompt-shield container. openclaw.json still reads the name as
+      # host.docker.internal:11435 — it has no idea the traffic is now
+      # going through an injection-screening proxy instead of direct to
+      # the real mlx-vlm on the host. See docs/prompt-shield-architecture.md.
+      - "host.docker.internal:172.28.0.40"
```

Plus `depends_on: prompt-shield: service_healthy` so compose waits
for the Shield's model-load before starting the gateway.

## Firewall rules (configs/egress-firewall.sh)

Three deltas:

1. **Remove** the gateway's direct allow to host :11435. The gateway
   now talks to the Shield on 172.28.0.40, which goes through the
   egress bridge, not the host.
2. **Add** a new per-container section for the Shield mirroring the
   existing searxng/blocky shape: block_rfc1918, block_direct_dns,
   block_doh_resolver_ips, then explicit ACCEPTs for DNS (to
   blocky egress), :11435 to host (real mlx-vlm), and :443 (Telegram),
   then DROP all else.
3. **Add** an explicit allow for gateway → prompt-shield:11435 on
   the inter-container section (section 2) so ICC=false traffic
   across the egress bridge is permitted. Without this, the
   existing catchall `ipt -s "$EGRESS_SUBNET" -j DROP` would
   silently kill every LLM call.

Ordering matters. Section 2 rules run BEFORE `block_rfc1918 "$GW_IP"`
(which drops all 172.16.0.0/12 destinations including the egress
subnet itself). The new `gw → prompt-shield` ACCEPT therefore has
to live in section 2, not section 3.

```sh
# Section 2 addition (inter-container):
ipt -s "$GW_IP" -d "$PROMPT_SHIELD_IP" -p tcp --dport 11435 -j ACCEPT

# Section 3 (gateway) — REMOVE:
# ipt -s "$GW_IP" -p tcp --dport 11435 -j ACCEPT

# Section 5a NEW (prompt-shield):
block_rfc1918          "$PROMPT_SHIELD_IP"
block_direct_dns       "$PROMPT_SHIELD_IP"
block_doh_resolver_ips "$PROMPT_SHIELD_IP"
# DNS → blocky on egress leg
ipt -s "$PROMPT_SHIELD_IP" -d "$BLOCKY_IP" -p udp --dport 53 -j ACCEPT
ipt -s "$PROMPT_SHIELD_IP" -d "$BLOCKY_IP" -p tcp --dport 53 -j ACCEPT
# Upstream mlx-vlm on the host.
ipt -s "$PROMPT_SHIELD_IP" -p tcp --dport 11435 -j ACCEPT
# Telegram API (rejection alerts)
ipt -s "$PROMPT_SHIELD_IP" -p tcp --dport 443 -j ACCEPT
# Deny everything else.
ipt -s "$PROMPT_SHIELD_IP" -j DROP
```

New variable at the top of the script:

```sh
PROMPT_SHIELD_IP="${PROMPT_SHIELD_IP:-172.28.0.40}"
```

## Application (prompt-shield/app/main.py)

The full implementation is ~150 lines of Python. Shape only in this
doc; the code lives in `prompt-shield/app/` and is the source of
truth.

### Dependencies

- `fastapi` — request routing + JSON body parsing
- `uvicorn[standard]` — ASGI server, uvloop, httptools
- `httpx` — async HTTP client with native streaming support
- `transformers` — DeBERTa classifier loader
- `torch` — CPU-only wheel, pinned
- `sentencepiece` + `protobuf` — DeBERTa-v3 SentencePiece tokenizer

These are the same deps that were in the `guard` optional extra,
minus the ones we don't need anymore (none — it's a straight
transplant into a dedicated container). **The `guard` extra in
`pyproject.toml` is deleted** in the same PR, since it's no longer
a caller concern.

All deps are pinned to versions ≥ 14 days old per the project's
supply-chain age gate (see the "14-day age gate" rationale in
[`SECURITY.md`](../SECURITY.md) and [`CLAUDE.md`](../CLAUDE.md)).

### Request flow

```
POST /v1/chat/completions
│
├─ 1. Parse JSON body. Extract all `messages[*].content`.
│      Concatenate with newline separators into a single string.
│      Cap at 4000 characters (same as guard.py) to bound
│      inference latency.
│
├─ 2. Run DeBERTa classifier on the concatenated text.
│      - Label != "INJECTION" OR score < 0.85 → PASS
│      - Label == "INJECTION" AND score >= 0.85 → REJECT
│
├─ 3a. REJECT path:
│      - Fire Telegram alert (async, don't block response)
│      - Return HTTP 500 with empty body (or
│        {"error":"internal error"} — no leakage of
│        injection-detection semantics to the caller)
│      - Log to stdout for Dozzle capture
│
├─ 3b. PASS path:
│      - Forward the request to PROMPT_SHIELD_UPSTREAM
│        via httpx.AsyncClient.stream(), response type
│        determined by request's `stream` field:
│          - stream=false → await full response, forward as-is
│          - stream=true  → StreamingResponse that iterates the
│            upstream's byte chunks and yields them live
│      - Preserve Content-Type, status code, and relevant
│        upstream headers (drop Transfer-Encoding, let Uvicorn
│        set it fresh).
│
└─ ERROR path (upstream down, classifier exception, etc.):
       - HTTP 500, no body detail, no Telegram (avoid spam on
         infra blips)
       - Log full detail to stdout
```

Non-`/v1/chat/completions` routes (`/v1/models`, `/healthz`):

- `GET /v1/models` — forwarded directly, no classification. This
  is how the gateway discovers the model id at startup.
- `GET /healthz` — local only (healthcheck). Returns 200 if the
  classifier loaded and upstream `/v1/models` is reachable; 503
  otherwise.

Everything else: 404.

### Classifier loading

The model is loaded **eagerly at startup** (in an `@asynccontextmanager`
lifespan hook), not lazily on first request. Eager loading takes
~5 s from the baked-in cache; the healthcheck's `start_period: 60s`
accommodates cold start + upstream probe. Lazy loading would cause
the first request after container start to race model load against
the healthcheck, producing a non-deterministic 503.

### Telegram alerting

The alert helper reads `TELEGRAM_BOT_TOKEN` and `TELEGRAM_USER_ID`
from the environment (injected via `env_file: secrets.env` in the
compose service block). If either is unset, alerts are silently
skipped — the Shield still rejects the request, the operator just
doesn't get the ping. This lets the container come up cleanly in
install-time smoke tests before secrets are fully seeded.

Message shape:

```
⚠️ Prompt Shield — rejected request

Model: protectai/deberta-v3-base-prompt-injection-v2
Label: INJECTION (score: 0.924)
Caller: 172.28.0.10 (openclaw-gateway)
Preview: <first 200 chars of flagged content, escaped>
```

The alert is fire-and-forget via `httpx.AsyncClient.post()` in a
background task — a Telegram outage must not delay the 500 response
to the caller.

### Streaming passthrough implementation

```python
# Pseudocode — real impl in prompt-shield/app/main.py
async def forward_streaming(upstream_req, client):
    async with client.stream("POST", upstream_url, **upstream_req) as r:
        async def gen():
            async for chunk in r.aiter_raw():
                yield chunk
        return StreamingResponse(
            gen(),
            status_code=r.status_code,
            media_type=r.headers.get("content-type", "text/event-stream"),
        )
```

`aiter_raw()` (not `aiter_lines()`) because mlx-vlm's SSE frames
must be forwarded byte-for-byte to avoid introducing a buffering
delay at the line boundary. The gateway's streaming UI is sensitive
to this.

## What gets deleted in the same PR

**Source files (deleted outright):**
- `scripts/guard.py`
- `scripts/test-guard.sh`

**Script call-site removals** (the invocation blocks only — the
scripts themselves stay):
- `scripts/post-daily-blog.sh`
- `scripts/wiki-compile.sh`
- `scripts/rss-summarize.sh`
- `scripts/news-digest.sh`
- `scripts/email-prioritize.sh`
- `scripts/check-advisories.sh`

**Config:**
- `pyproject.toml` — the `[project.optional-dependencies] guard`
  extra (transformers, torch, sentencepiece, protobuf). These
  dependencies move into `prompt-shield/pyproject.toml`, not the
  root pyproject.
- `scripts/wizard.py` — any references to `uv sync --extra guard`
  or `guard.py` presence checks.

**Docs:**
- `CLAUDE.md` — section on "guard.py stopgap" pattern, replaced
  with a pointer to this architecture doc.
- `docs/dress-rehearsal.md` — guard.py references updated to
  point at the Shield.
- `CHANGELOG.md` — `[0.6.0]` section documents both the addition
  of the Shield and the full removal of `guard.py` + all its
  call sites. **No historical changelog entries for earlier
  versions are modified** — they remain as a record of the
  v0.5.0 stopgap.

**What stays:**
- The `docs/dress-rehearsal-checklist.md` reference to "grep -r guard
  returns only CHANGELOG historical hits" — this is exactly the
  post-strip state we want to verify in the dress rehearsal.

## Operational notes

### Dozzle

Dozzle picks up the container automatically via the Docker socket
watch. The `dev.dozzle.group` + `dev.dozzle.name` labels surface it
under the "yabby" group in the UI. No extra config needed.

### Failure modes

| Scenario | Caller sees | Operator sees |
|---|---|---|
| Clean request | 200 + response | nothing |
| Injection detected | HTTP 500, no body detail | Telegram ping |
| Classifier model load failed at startup | N/A (container won't pass healthcheck; gateway won't start) | Docker + healthcheck logs |
| Upstream mlx-vlm down | HTTP 500, no body detail | Dozzle log entry; no Telegram (avoid spam) |
| Prompt-shield container crashed | Connection refused / hung | Docker logs + health-check.sh picks it up |
| Telegram outage during alert | Still HTTP 500 to caller | stdout log, no user-visible effect |

### What does NOT get rolled back

If the dress rehearsal surfaces a problem with the Shield, the
cleanest recovery is to **fix forward** in a v0.6.1 PR. There is
no "disable Shield" feature flag on purpose — the whole point of
v0.6.0 is that the Shield is not a caller concern and cannot be
bypassed by a config knob. If the Shield is fundamentally broken,
roll back to v0.5.1 (full revert of v0.6.0 changes). Do not
introduce a partial-disable shim.

## Verification (dress rehearsal items)

See [docs/dress-rehearsal-checklist.md](dress-rehearsal-checklist.md) § "2. Prompt
Shield" for the checklist. The load-bearing items:

- [ ] Gateway → `host.docker.internal:11435` lands at the Shield,
      not the real mlx-vlm, verified by disconnecting mlx-vlm and
      watching the gateway fail.
- [ ] Gateway → direct host:11435 fails at the firewall (test
      with a shell inside the gateway container running
      `python -c "import http.client; ..."`).
- [ ] Shield → host:11435 succeeds from inside the Shield
      container (test from `docker exec`).
- [ ] Synthetic injection payload gets a 500 at the gateway AND
      a Telegram ping AND does NOT reach mlx-vlm (verified by
      checking mlx-vlm server logs for the payload text).
- [ ] Clean request round-trip overhead < 350 ms steady-state
      (classifier + network). The pre-v0.6.0 "< 5 ms" figure
      referred to `guard.py` running natively on macOS with
      Accelerate.framework; the distroless Linux ARM64 CPU-only
      DeBERTa-v3 in the Shield container is inherently 4-10× slower
      before any network overhead. v0.6.2 brought it into the
      ~170-330 ms band and further optimisation is a non-goal.
- [ ] Streaming response forwards chunks live, not buffered
      (measure inter-chunk delay in the gateway's UI).
- [ ] `grep -r guard scripts/ openclaw/ pyproject.toml` returns
      **nothing** post-strip. (Historical CHANGELOG hits allowed.)

## Open questions, explicitly deferred

- **Queue / 429 backoff.** Descoped from v0.6.0. Single-client
  gateway doesn't need it. Revisit after dress rehearsal if mlx-vlm
  ever surfaces a concurrency problem.
- **Classifier model upgrade.** Stuck with ProtectAI DeBERTa-v3
  because it's what was already validated in `guard.py` and has a
  known accuracy baseline (91.7% F1, 98.8% recall on the project's
  synthetic corpus). Evaluate alternatives in a future release if
  false-positive rate on legitimate security-advisory content
  turns out to be a problem.
- **Response-side screening.** Out of scope (wrong layer).
- **Separate OSS extraction.** Explicitly deferred per Dave's
  2026-04-11 decision: "we can take it out and release it
  separately later". Do not spend time on standalone
  documentation, generalisation, or a separate repo for v0.6.0.
