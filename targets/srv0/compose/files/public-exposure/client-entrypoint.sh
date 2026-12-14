#!/bin/bash
# DESC: Bring up the srv0 host side of the public-exposure tunnel and tear it
# down on stop. Runs inside the public-exposure-client-wg container (host
# network, NET_ADMIN). The raw INPUT/FORWARD accepts bypass firewalld, which
# drops packets arriving on an interface created at runtime (it gets no zone).
set -euo pipefail

IF=pubexp-client0
CONF=/etc/wireguard/pubexp-client0.conf
HEALTH_PID=""

cleanup() {
    if [[ -n "$HEALTH_PID" ]]; then
        kill "$HEALTH_PID" 2>/dev/null || true
    fi
    wg-quick down "$CONF" 2>/dev/null || true
    ip link del "$IF" 2>/dev/null || true
    while iptables -D INPUT -i "$IF" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$IF" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -o "$IF" -j ACCEPT 2>/dev/null; do :; done
    while iptables -t mangle -D FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
        -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
    while iptables -t mangle -D OUTPUT -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
        -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
}
trap 'cleanup; exit 0' TERM INT

cleanup
iptables -I INPUT 1 -i "$IF" -j ACCEPT
iptables -I FORWARD 1 -i "$IF" -j ACCEPT
iptables -I FORWARD 1 -o "$IF" -j ACCEPT
# The tunnel MTU is static at 1280 (see docs/architecture.md). Clamp forwarded pod
# traffic and locally-originated host traffic so large segments are never
# black-holed.
iptables -t mangle -A FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
    -j TCPMSS --clamp-mss-to-pmtu
iptables -t mangle -A OUTPUT -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
    -j TCPMSS --clamp-mss-to-pmtu
wg-quick up "$CONF"
# Rebind the UDP flow when the current CGNAT mapping goes lossy.
bash /usr/local/bin/tunnel-watch.sh "$IF" "$CONF" &
HEALTH_PID=$!
echo "public-exposure-client-wg: $IF up"

while true; do
    sleep 3600 &
    wait $!
done
