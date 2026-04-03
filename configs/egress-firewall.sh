#!/bin/sh
# Egress firewall rules for OpenDeclawed local deployment.
# Runs on the HOST network namespace (network_mode: host) with NET_ADMIN.
# Rebuilds iptables DOCKER-USER chain every 60s.
# Uses direct rule replacement instead of iptables-restore for compatibility.

set -e

CHAIN="DOCKER-USER"

# Flush and rebuild (brief window — acceptable for local deployment)
iptables -F "$CHAIN" 2>/dev/null || true

# 1. Drop NEW connections from OpenClaw to RFC1918/link-local (DNS rebinding defense)
iptables -A "$CHAIN" -s 172.28.0.10 -d 10.0.0.0/8 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 172.16.0.0/12 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 192.168.0.0/16 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 100.64.0.0/10 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 169.254.0.0/16 -m conntrack --ctstate NEW -j DROP

# 2. Accept established/related connections
iptables -A "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# 3. Force OpenClaw through Blocky DNS — drop direct DNS
iptables -A "$CHAIN" -s 172.28.0.10 -p udp --dport 53 -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -p tcp --dport 53 -j DROP

# 4. Block OpenClaw access to known DoH provider IPs (bypass prevention)
for ip in 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 208.67.222.222 208.67.220.220; do
    iptables -A "$CHAIN" -s 172.28.0.10 -d "$ip" -j DROP
done

# 5. Block OpenClaw access to RFC1918 + RFC6598 (no lateral movement)
iptables -A "$CHAIN" -s 172.28.0.10 -d 10.0.0.0/8 -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 172.16.0.0/12 -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 192.168.0.0/16 -j DROP
iptables -A "$CHAIN" -s 172.28.0.10 -d 100.64.0.0/10 -j DROP

# 6. Block SearXNG and Blocky from reaching RFC1918 (prevent lateral movement if compromised)
for src in 172.28.0.30 172.28.0.53; do
    iptables -A "$CHAIN" -s "$src" -d 10.0.0.0/8 -m conntrack --ctstate NEW -j DROP
    iptables -A "$CHAIN" -s "$src" -d 172.16.0.0/12 -m conntrack --ctstate NEW -j DROP
    iptables -A "$CHAIN" -s "$src" -d 192.168.0.0/16 -m conntrack --ctstate NEW -j DROP
done

# 7. Life-firewall (172.28.0.40): DNS rebinding defense + force Blocky DNS
iptables -A "$CHAIN" -s 172.28.0.40 -d 10.0.0.0/8 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -d 172.16.0.0/12 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -d 192.168.0.0/16 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -d 100.64.0.0/10 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -d 169.254.0.0/16 -m conntrack --ctstate NEW -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -p udp --dport 53 -j DROP
iptables -A "$CHAIN" -s 172.28.0.40 -p tcp --dport 53 -j DROP
for ip in 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 208.67.222.222 208.67.220.220; do
    iptables -A "$CHAIN" -s 172.28.0.40 -d "$ip" -j DROP
done
iptables -A "$CHAIN" -s 172.28.0.40 -p tcp --dport 993 -j ACCEPT
iptables -A "$CHAIN" -s 172.28.0.40 -p tcp --dport 465 -j ACCEPT
iptables -A "$CHAIN" -s 172.28.0.40 -p tcp --dport 443 -j ACCEPT

# 8. Allow Blocky outbound HTTPS (DoH upstream)
iptables -A "$CHAIN" -s 172.28.0.53 -p tcp --dport 443 -j ACCEPT

# 8. Allow SearXNG outbound HTTPS (search queries)
iptables -A "$CHAIN" -s 172.28.0.30 -p tcp --dport 443 -j ACCEPT

# 9. Allow OpenClaw outbound HTTPS (443), IMAPS (993), Ollama (11434)
iptables -A "$CHAIN" -s 172.28.0.10 -p tcp --dport 443 -j ACCEPT
iptables -A "$CHAIN" -s 172.28.0.10 -p tcp --dport 993 -j ACCEPT
iptables -A "$CHAIN" -s 172.28.0.10 -p tcp --dport 11434 -j ACCEPT

# 10. Drop everything else from egress network
iptables -A "$CHAIN" -s 172.28.0.0/24 -j DROP

# 11. Return for non-docker traffic
iptables -A "$CHAIN" -j RETURN

echo "[egress-firewall] Rules applied: $(iptables -L $CHAIN -n 2>/dev/null | grep -c DROP) DROP rules active"
