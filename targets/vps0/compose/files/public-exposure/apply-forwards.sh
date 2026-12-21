#!/bin/bash
# DESC: Apply (up) or remove (down) the public-exposure kernel port mappings in
# the host netns. Reads forwards.conf:
#   "<tcp|udp> <public_port> <target_ip> <target_port> [masq]"
# "masq" SNATs the flow to the hub address so replies from targets that route
# via their own default (host services, initramfs) come back through the
# tunnel. Also clamps TCP MSS to the tunnel MTU. The tunnel MTU is static at
# 1280 to leave headroom for upstream encapsulation on srv0's path plus the
# public-exposure outer header; see docs/guide/05-tunnels-and-remote-access.md.
#
# The only host services allowed to initiate traffic through the tunnel are the
# mapped targets above and the Traefik container's home-proxy path to
# srv0:8443. Every FORWARD accept is scoped to one mapping and one direction;
# there is intentionally no broad "-i/-o pubexp-server0 -j ACCEPT" rule.
#
# Invoked by the public-exposure-server-wg entrypoint, so every host rule is
# tied to that container's lifecycle; `up` removes stale copies first.
set -euo pipefail

[[ $# -eq 1 && ( $1 == up || $1 == down ) ]] || { echo "Usage: $0 <up|down>" >&2; exit 1; }
action="$1"

IF=pubexp-server0
FORWARDS=/etc/public-exposure/forwards.conf
HUB_ADDR=10.99.0.1
QBIT_ADDR=10.99.0.3
WG_PORT=51822
PUBLIC_IF="${PUBLIC_IF:-eth0}"
# Pinned in compose.yaml (traefik service ipv4_address + public-exposure env).
TRAEFIK_IP="${TRAEFIK_IP:-172.19.0.7}"
HOME_PROXY_IP=10.99.0.2
HOME_PROXY_PORT=8443

[ -r "$FORWARDS" ] || { echo "Error: $FORWARDS not readable" >&2; exit 1; }

down() {
    local proto port tip tport flag _
    while read -r proto port tip tport flag _; do
        while iptables -t nat -D PREROUTING -p "$proto" --dport "$port" \
            -j DNAT --to-destination "$tip:$tport" 2>/dev/null; do :; done
        while iptables -D FORWARD -o "$IF" -d "$tip" -p "$proto" \
            --dport "$tport" -j ACCEPT 2>/dev/null; do :; done
        while iptables -D FORWARD -i "$IF" -s "$tip" -p "$proto" \
            --sport "$tport" -j ACCEPT 2>/dev/null; do :; done
        if [ "$flag" = masq ]; then
            while iptables -t nat -D POSTROUTING -o "$IF" -d "$tip" -p "$proto" \
                --dport "$tport" -j MASQUERADE 2>/dev/null; do :; done
        fi
    done < <(grep -vE '^[[:space:]]*(#|$)' "$FORWARDS")

    # Home websecure-proxy path: only the Traefik container may source this.
    while iptables -D FORWARD -s "$TRAEFIK_IP" -o "$IF" -d "$HOME_PROXY_IP" \
        -p tcp --dport "$HOME_PROXY_PORT" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$IF" -s "$HOME_PROXY_IP" -d "$TRAEFIK_IP" \
        -p tcp --sport "$HOME_PROXY_PORT" -j ACCEPT 2>/dev/null; do :; done

    while iptables -D INPUT -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null; do :; done
    while iptables -t mangle -D FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
        -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -s "$TRAEFIK_IP" -o "$IF" \
        -j SNAT --to-source "$HUB_ADDR" 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -s "$QBIT_ADDR" -o "$PUBLIC_IF" \
        -j MASQUERADE 2>/dev/null; do :; done

    # Remove rules from older versions of this script, when present.
    while iptables -t nat -D POSTROUTING -s 172.19.0.0/24 -o "$IF" \
        -j SNAT --to-source "$HUB_ADDR" 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -s "$QBIT_ADDR" ! -o "$IF" \
        -j MASQUERADE 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$IF" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -o "$IF" -j ACCEPT 2>/dev/null; do :; done
}

up() {
    local proto port tip tport flag _
    iptables -I INPUT 1 -p udp --dport "$WG_PORT" -j ACCEPT

    # The home-proxy path is only Traefik -> srv0:8443.
    iptables -t nat -A POSTROUTING -s "$TRAEFIK_IP" -o "$IF" \
        -j SNAT --to-source "$HUB_ADDR"
    iptables -I FORWARD 1 -s "$TRAEFIK_IP" -o "$IF" -d "$HOME_PROXY_IP" \
        -p tcp --dport "$HOME_PROXY_PORT" -j ACCEPT
    iptables -I FORWARD 1 -i "$IF" -s "$HOME_PROXY_IP" -d "$TRAEFIK_IP" \
        -p tcp --sport "$HOME_PROXY_PORT" -j ACCEPT

    # qBittorrent traffic to the internet is masqueraded on the public NIC only.
    iptables -t nat -A POSTROUTING -s "$QBIT_ADDR" -o "$PUBLIC_IF" -j MASQUERADE

    iptables -t mangle -A FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN \
        -j TCPMSS --clamp-mss-to-pmtu

    while read -r proto port tip tport flag _; do
        iptables -t nat -A PREROUTING -p "$proto" --dport "$port" \
            -j DNAT --to-destination "$tip:$tport"
        iptables -I FORWARD 1 -o "$IF" -d "$tip" -p "$proto" \
            --dport "$tport" -j ACCEPT
        iptables -I FORWARD 1 -i "$IF" -s "$tip" -p "$proto" \
            --sport "$tport" -j ACCEPT
        if [ "$flag" = masq ]; then
            iptables -t nat -A POSTROUTING -o "$IF" -d "$tip" -p "$proto" \
                --dport "$tport" -j MASQUERADE
        fi
    done < <(grep -vE '^[[:space:]]*(#|$)' "$FORWARDS")
}

case "$action" in
    up)
        down
        up
        echo "public-exposure: port mappings applied"
        ;;
    down)
        down
        echo "public-exposure: port mappings removed"
        ;;
esac
