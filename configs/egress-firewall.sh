#!/bin/sh
# Egress firewall rules for OpenDeclawed local deployment.
# Runs on the HOST network namespace (network_mode: host) with NET_ADMIN.
# Atomically rebuilds iptables DOCKER-USER chain every 60s.

set -e

CHAIN="DOCKER-USER"
TMP_CHAIN="OPENCLAW-STAGING"

# Create staging chain (or flush if it exists)
iptables -N "$TMP_CHAIN" 2>/dev/null || iptables -F "$TMP_CHAIN"

# 1. Drop NEW connections from OpenClaw to RFC1918/link-local (DNS rebinding defense)
#    Must come BEFORE established/related rule to prevent rebinding bypass.
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 10.0.0.0/8 -m conntrack --ctstate NEW -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 172.16.0.0/12 -m conntrack --ctstate NEW -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 192.168.0.0/16 -m conntrack --ctstate NEW -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 100.64.0.0/10 -m conntrack --ctstate NEW -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 169.254.0.0/16 -m conntrack --ctstate NEW -j DROP

# 2. Accept established/related connections
iptables -A "$TMP_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# 3. Force OpenClaw through Blocky DNS — drop direct DNS
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -p udp --dport 53 -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -p tcp --dport 53 -j DROP

# 3. Block OpenClaw access to known DoH provider IPs (bypass prevention)
for ip in 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 208.67.222.222 208.67.220.220; do
    iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d "$ip" -j DROP
done

# 4. Block OpenClaw access to RFC1918 + RFC6598 (no lateral movement)
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 10.0.0.0/8 -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 172.16.0.0/12 -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 192.168.0.0/16 -j DROP
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -d 100.64.0.0/10 -j DROP

# 5. Block SearXNG and Blocky from reaching RFC1918 (prevent lateral movement if compromised)
for src in 172.28.0.30 172.28.0.53; do
    iptables -A "$TMP_CHAIN" -s "$src" -d 10.0.0.0/8 -m conntrack --ctstate NEW -j DROP
    iptables -A "$TMP_CHAIN" -s "$src" -d 172.16.0.0/12 -m conntrack --ctstate NEW -j DROP
    iptables -A "$TMP_CHAIN" -s "$src" -d 192.168.0.0/16 -m conntrack --ctstate NEW -j DROP
done

# 6. Allow Blocky outbound HTTPS (DoH upstream)
iptables -A "$TMP_CHAIN" -s 172.28.0.53 -p tcp --dport 443 -j ACCEPT

# 6. Allow SearXNG outbound HTTPS (search queries)
iptables -A "$TMP_CHAIN" -s 172.28.0.30 -p tcp --dport 443 -j ACCEPT

# 7. Allow OpenClaw outbound HTTPS (443) and IMAPS (993)
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -p tcp --dport 443 -j ACCEPT
iptables -A "$TMP_CHAIN" -s 172.28.0.10 -p tcp --dport 993 -j ACCEPT

# 8. Drop everything else from egress network
iptables -A "$TMP_CHAIN" -s 172.28.0.0/24 -j DROP

# 9. Return for non-docker traffic
iptables -A "$TMP_CHAIN" -j RETURN

# Atomic swap: flush DOCKER-USER then copy rules from staging
iptables -F "$CHAIN" 2>/dev/null || true
iptables-save -t filter | grep "$TMP_CHAIN" | sed "s/$TMP_CHAIN/$CHAIN/g" | iptables-restore --noflush
iptables -F "$TMP_CHAIN" 2>/dev/null || true
iptables -X "$TMP_CHAIN" 2>/dev/null || true
