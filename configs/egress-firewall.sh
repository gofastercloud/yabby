#!/bin/sh
# Egress firewall for OpenDeclawed — iptables DOCKER-USER chain, rebuilt every 60s.
#
# Runs inside the egress-firewall container (network_mode: host, NET_ADMIN + NET_RAW).
# Only containers on the openclaw-egress network have a route to the internet;
# this script enforces per-container allowlists in that network.
#
# TRAFFIC SEPARATION — EXIT NODE CLIENTS ARE NATURALLY EXCLUDED
# -------------------------------------------------------------
# The DOCKER-USER chain only fires for traffic that traverses the Docker bridge
# (i.e. traffic originating from or destined to a Docker container). Tailscale
# exit node traffic is native macOS networking — it flows through the primary
# network interface (en0) and never enters OrbStack's Linux VM or crosses the
# Docker bridge. It is therefore completely unaffected by these rules.
#
# DNS separation works the same way: containers use Blocky via the explicit
# "dns: 172.27.0.53" directive in docker-compose.yml. Exit node clients use
# their own DNS. The block_rfc1918 rules below also drop any container attempt
# to reach 100.64.0.0/10 (Tailscale CGNAT range), providing defence-in-depth
# against a container trying to reach a tailnet nameserver.
#
# Result: OpenClaw → Blocky + egress firewall. Your devices → clean routing.
#
# SUBNET CONFIGURATION
# --------------------
# Default subnets match docker-compose.yml. Override by setting these variables
# in a file mounted at /etc/egress-firewall.env (see EGRESS_FIREWALL_ENV in
# docker-compose.yml), or by exporting them before calling this script.
#
# If you change subnets here, you must also update:
#   - docker-compose.yml (networks.*.ipam.config.subnet and ipv4_address fields)
#   - configs/blocky-config.yml (clientGroupsBlock source IPs)

# Load optional subnet overrides
if [ -f /etc/egress-firewall.env ]; then
    # shellcheck disable=SC1091
    . /etc/egress-firewall.env
fi

# Internal network (172.27.0.0/24 by default) — internal:true, no internet.
INTERNAL_SUBNET="${INTERNAL_SUBNET:-172.27.0.0/24}"

# Egress network (172.28.0.0/24 by default) — filtered internet access.
EGRESS_SUBNET="${EGRESS_SUBNET:-172.28.0.0/24}"

# Per-container IPs on the egress network. Must match docker-compose.yml ipv4_address.
GW_IP="${GW_IP:-172.28.0.10}"       # openclaw-gateway
DOZZLE_IP="${DOZZLE_IP:-}"          # dozzle is internal-only, no egress IP
SEARXNG_IP="${SEARXNG_IP:-172.28.0.30}"   # searxng
PROMPT_SHIELD_IP="${PROMPT_SHIELD_IP:-172.28.0.40}"   # prompt-shield (v0.6.0+)
BLOCKY_IP="${BLOCKY_IP:-172.28.0.53}"     # blocky
# Note: radicale lives only on openclaw-internal (172.27.0.50). It has no
# egress IP and therefore no rules in this file.

# Blocky's internal-network IP — used as the authoritative DNS by all containers.
BLOCKY_INTERNAL_IP="${BLOCKY_INTERNAL_IP:-172.27.0.53}"

# ─── Helpers ─────────────────────────────────────────────────────────────────

CHAIN="DOCKER-USER"

# Flush and rebuild. Brief rule-free window (~ms) is acceptable for a local deployment.
# For zero-downtime production use, switch to iptables-restore with a prebuilt ruleset.
iptables -F "$CHAIN" 2>/dev/null || true

# ipt ARGS — idempotent rule insertion: check first, insert only if absent.
ipt() {
    if ! iptables -C "$CHAIN" "$@" 2>/dev/null; then
        iptables -A "$CHAIN" "$@"
    fi
}

# block_rfc1918 SRC
# Drop NEW connections from SRC to private/link-local address space.
# Prevents DNS rebinding attacks and lateral movement to the host LAN.
block_rfc1918() {
    local src="$1"
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
        ipt -s "$src" -d "$net" -m conntrack --ctstate NEW -j DROP
    done
}

# block_direct_dns SRC
# Force SRC to use Blocky for DNS — drop any attempt to speak DNS elsewhere.
block_direct_dns() {
    local src="$1"
    ipt -s "$src" -p udp --dport 53 -j DROP
    ipt -s "$src" -p tcp --dport 53 -j DROP
}

# block_doh_resolver_ips SRC
# Drop connections from SRC to well-known public resolver IPs so containers
# cannot speak DoH directly to 1.1.1.1, 8.8.8.8, etc., bypassing Blocky.
block_doh_resolver_ips() {
    local src="$1"
    for ip in \
        1.1.1.1 1.0.0.1 \
        8.8.8.8 8.8.4.4 \
        9.9.9.9 149.112.112.112 \
        208.67.222.222 208.67.220.220 \
        94.140.14.14 94.140.15.15; do
        ipt -s "$src" -d "$ip" -j DROP
    done
}

# ─── 1. Allow ESTABLISHED/RELATED globally ────────────────────────────────────
# Return traffic for existing connections does not need per-container matching.
ipt -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# ─── 2. Inter-container traffic on the egress bridge ─────────────────────────
# With ICC=false on openclaw-egress, container-to-container traffic is routed
# through FORWARD (and therefore DOCKER-USER) instead of staying in the L2
# bridge. These ACCEPT rules must come BEFORE block_rfc1918, which drops all
# traffic to 172.16.0.0/12 (the egress subnet falls within that range).

# Gateway → Blocky: DNS (TCP fallback for large responses)
ipt -s "$GW_IP" -d "$BLOCKY_IP" -p tcp --dport 53 -j ACCEPT
# SearXNG → Blocky: DNS (UDP + TCP)
ipt -s "$SEARXNG_IP" -d "$BLOCKY_IP" -p udp --dport 53 -j ACCEPT
ipt -s "$SEARXNG_IP" -d "$BLOCKY_IP" -p tcp --dport 53 -j ACCEPT
# Prompt Shield → Blocky: DNS (UDP + TCP). Shield is egress-only, so its
# resolver is Blocky's egress leg (172.28.0.53), not the internal one.
ipt -s "$PROMPT_SHIELD_IP" -d "$BLOCKY_IP" -p udp --dport 53 -j ACCEPT
ipt -s "$PROMPT_SHIELD_IP" -d "$BLOCKY_IP" -p tcp --dport 53 -j ACCEPT
# Gateway → Prompt Shield: the LLM call path. ICC=false on openclaw-egress
# forces inter-container traffic through DOCKER-USER, so this rule must
# live in section 2 BEFORE block_rfc1918 drops 172.16.0.0/12 (which the
# egress subnet falls within). v0.6.0 introduction.
ipt -s "$GW_IP" -d "$PROMPT_SHIELD_IP" -p tcp --dport 11435 -j ACCEPT
# Blocky → containers: DNS replies are covered by ESTABLISHED/RELATED above.

# ─── 3. openclaw-gateway ──────────────────────────────────────────────────────
# Deny lateral movement and DNS bypass, then allow specific egress destinations.
block_rfc1918        "$GW_IP"
block_direct_dns     "$GW_IP"
block_doh_resolver_ips "$GW_IP"

# v0.6.0: the gateway NO LONGER has a direct path to mlx_vlm.server on
# the host. Every LLM call must traverse the prompt-shield container on
# 172.28.0.40, which is enforced by:
#   (a) docker-compose.yml extra_hosts hijack — the gateway's
#       /etc/hosts maps host.docker.internal → 172.28.0.40 (not
#       host-gateway), so the historical URL still works but lands at
#       the Shield;
#   (b) the inter-container ACCEPT rule added in section 2 above for
#       GW_IP → PROMPT_SHIELD_IP:11435;
#   (c) NO rule here for GW_IP → host:11435, which the gateway deny-all
#       (last line of this section) then kills.
# Removed the historical `ipt -s "$GW_IP" -p tcp --dport 11435 -j ACCEPT`
# line deliberately. See docs/prompt-shield-architecture.md.
# Gateway→Blocky DNS and Gateway→SearXNG are handled in section 2 above
# (before block_rfc1918, which would DROP them since 172.28.x falls in 172.16/12).
# Outbound HTTP/HTTPS to any destination. 443 covers external APIs (Resend,
# Telegram, Cloudflare, Tailscale, Slack). 80 covers the long tail of skills
# that fetch from services still served over HTTP — most notably wttr.in,
# which the bundled OpenClaw weather skill uses via `curl wttr.in/...`
# (bare hostname → curl defaults to HTTP). Before 2026-04-11 port 80 was
# blocked and every weather call timed out, which triggered a cascade of
# override skills we'd otherwise need to carry per-skill.
#
# Threat-model note on opening port 80: the egress firewall is a
# deny-by-default allowlist, not a TLS enforcement policy. An attacker who
# can induce the agent to make a network call can already exfiltrate over
# 443 (it's open to any destination). Adding 80 does not materially
# widen the exfiltration surface. Passive-eavesdropping on plaintext HTTP
# is not in our threat model (user's home ISP / Tailscale exit path).
# Malicious-destination blocking is handled upstream by blocky's DNS
# filters and `block_doh_resolver_ips` / `block_direct_dns` on this chain.
# searxng has had port 80 open from day one for the same reasons; this
# change brings the gateway source into alignment with that posture.
ipt -s "$GW_IP" -p tcp --dport 80  -j ACCEPT
ipt -s "$GW_IP" -p tcp --dport 443 -j ACCEPT
# Deny everything else from the gateway
ipt -s "$GW_IP" -j DROP

# ─── 3a. prompt-shield (v0.6.0+) ──────────────────────────────────────────────
# Injection-screening proxy in front of mlx_vlm.server. The only container
# that is allowed to reach the real host:11435 endpoint. Its only legitimate
# outbound destinations are mlx-vlm on the host, Blocky for DNS, and the
# Telegram API for rejection alerts. Everything else is dropped. See
# docs/prompt-shield-architecture.md.
block_rfc1918          "$PROMPT_SHIELD_IP"
block_direct_dns       "$PROMPT_SHIELD_IP"
block_doh_resolver_ips "$PROMPT_SHIELD_IP"

# Real mlx_vlm.server on the host — the Shield is the chokepoint.
ipt -s "$PROMPT_SHIELD_IP" -p tcp --dport 11435 -j ACCEPT
# Telegram API (rejection alerts). HTTPS only, no direct IP hardcoding here —
# api.telegram.org resolution goes via Blocky (DNS rule in section 2 above).
ipt -s "$PROMPT_SHIELD_IP" -p tcp --dport 443 -j ACCEPT
# Deny everything else from the Shield.
ipt -s "$PROMPT_SHIELD_IP" -j DROP

# ─── 4. searxng ───────────────────────────────────────────────────────────────
# Search engines are reachable on HTTP and HTTPS. Nothing else.
block_rfc1918        "$SEARXNG_IP"
block_direct_dns     "$SEARXNG_IP"
block_doh_resolver_ips "$SEARXNG_IP"

ipt -s "$SEARXNG_IP" -p tcp --dport 80  -j ACCEPT
ipt -s "$SEARXNG_IP" -p tcp --dport 443 -j ACCEPT
ipt -s "$SEARXNG_IP" -j DROP

# ─── 5. blocky ────────────────────────────────────────────────────────────────
# Blocky's upstreams are DoH (port 443). Bootstrap resolution needs plain DNS.
# No RFC1918 lateral movement needed.
block_rfc1918 "$BLOCKY_IP"

# DoH upstreams (Cloudflare, Quad9, or whatever is configured in blocky-config.yml)
ipt -s "$BLOCKY_IP" -p tcp --dport 443 -j ACCEPT
# Bootstrap DNS (used on first start before DoH cache is warm)
ipt -s "$BLOCKY_IP" -p udp --dport 53 -j ACCEPT
ipt -s "$BLOCKY_IP" -p tcp --dport 53 -j ACCEPT
ipt -s "$BLOCKY_IP" -j DROP

# ─── 6. Drop unknown egress-network sources; pass everything else ─────────────
# Catch any container that joins the egress network without an explicit ruleset above.
ipt -s "$EGRESS_SUBNET" -j DROP
# RETURN: let Docker's built-in rules handle traffic outside the egress subnet.
ipt -j RETURN

# ─── Summary ──────────────────────────────────────────────────────────────────
DROP_COUNT=$(iptables -L "$CHAIN" -n 2>/dev/null | grep -c "DROP" || echo "?")
echo "[egress-firewall $(date '+%H:%M:%S')] Rules applied — ${DROP_COUNT} DROP rules, egress subnet ${EGRESS_SUBNET}"
