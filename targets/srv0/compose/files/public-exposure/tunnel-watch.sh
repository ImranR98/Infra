#!/bin/bash
# DESC: Keep the public-exposure tunnel on a healthy CGNAT/UDP flow.
#
# The srv0<->vps0 WireGuard flow can get pinned to a degraded upstream path
# (observed 15-40% loss and +30 ms RTT) while another WireGuard peer on the
# same host and ISP stays clean. TCP over the tunnel then collapses (cwnd 2,
# ~80 kbps effective) even though the raw ISP uplink is fine. Rebinding the
# client's UDP socket to a fresh source port forces a new NAT mapping and
# normally lands on a clean path.
#
# Usage: tunnel-watch.sh <interface> <conf> [hub-inner-ip]
#
# Tunables (environment):
#   TUNNEL_WATCH_INTERVAL    seconds between checks            (default 60)
#   TUNNEL_WATCH_COUNT       ICMP probes per check             (default 50)
#   TUNNEL_WATCH_PING_WAIT   per-probe timeout in seconds      (default 2)
#   TUNNEL_WATCH_LOSS_MAX    loss percent considered bad       (default 5)
#   TUNNEL_WATCH_BAD_CHECKS  consecutive bad checks to rebind  (default 2)
#   TUNNEL_WATCH_SETTLE      seconds to wait after a rebind    (default 90)
#   TUNNEL_WATCH_MAX_TRIES   rebinds before a long backoff     (default 3)
#   TUNNEL_WATCH_BACKOFF     seconds after max tries           (default 1800)
#   TUNNEL_WATCH_STARTUP     seconds before the first check    (default 60)
set -uo pipefail

IF=${1:?interface is required}
CONF=${2:?conf is required}
HUB_IP=${3:-10.99.0.1}

INTERVAL=${TUNNEL_WATCH_INTERVAL:-60}
COUNT=${TUNNEL_WATCH_COUNT:-50}
PING_WAIT=${TUNNEL_WATCH_PING_WAIT:-2}
LOSS_MAX=${TUNNEL_WATCH_LOSS_MAX:-5}
BAD_CHECKS=${TUNNEL_WATCH_BAD_CHECKS:-2}
SETTLE=${TUNNEL_WATCH_SETTLE:-90}
MAX_TRIES=${TUNNEL_WATCH_MAX_TRIES:-3}
BACKOFF=${TUNNEL_WATCH_BACKOFF:-1800}
STARTUP=${TUNNEL_WATCH_STARTUP:-60}

log() {
    printf '%s [tunnel-watch:%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$IF" "$*"
}

for bin in ping wg awk sed ip; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        log "missing $bin; watchdog disabled"
        exit 0
    fi
done

endpoint_host() {
    awk -F'=' '/^[[:space:]]*Endpoint[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print $2; exit}' "$CONF" 2>/dev/null |
        sed -e 's/^\[//' -e 's/\].*$//' -e 's/:[0-9]*$//'
}

# ping exits non-zero when no reply arrives; treat that as "not usable".
outer_ok() {
    local host
    host=$(endpoint_host || true)
    [[ -n "$host" ]] || return 0
    ping -n -c 2 -W "$PING_WAIT" "$host" >/dev/null 2>&1
}

loss_pct() {
    local out
    out=$(ping -n -c "$COUNT" -i 0.2 -W "$PING_WAIT" "$HUB_IP" 2>&1 || true)
    printf '%s\n' "$out" | sed -n 's/.*, \([0-9][0-9]*\)% packet loss.*/\1/p' | head -n1
}

rebind() {
    local port
    port=$(( (RANDOM % 20000) + 40000 ))
    if wg set "$IF" listen-port "$port" 2>/dev/null; then
        log "rebound UDP socket to port $port"
        # Generate traffic so the peer learns the new endpoint immediately.
        ping -n -c 3 -i 0.3 -W "$PING_WAIT" "$HUB_IP" >/dev/null 2>&1 || true
    else
        log "listen-port rebind failed; cycling the interface"
        wg-quick down "$CONF" >/dev/null 2>&1 || true
        if wg-quick up "$CONF" >/dev/null 2>&1; then
            log "interface cycled"
        else
            log "interface cycle failed"
        fi
    fi
}

bad=0
tries=0
recovering=0
reported_down=0
log "started (hub=$HUB_IP interval=${INTERVAL}s count=$COUNT loss_max=${LOSS_MAX}%)"
sleep "$STARTUP"

while true; do
    if ! ip link show "$IF" >/dev/null 2>&1; then
        log "interface $IF is down; waiting"
        bad=0
        sleep "$INTERVAL"
        continue
    fi

    # Only rebind when the outer path works. A dead WAN or hub is not a
    # flow-pinning problem and restarting the tunnel would not help.
    if ! outer_ok; then
        if [[ "$reported_down" -eq 0 ]]; then
            log "outer endpoint unreachable; skipping checks (WAN/hub outage)"
            reported_down=1
        fi
        sleep "$INTERVAL"
        continue
    fi
    reported_down=0

    loss=$(loss_pct)
    loss=${loss:-100}

    if (( loss <= LOSS_MAX )); then
        if (( recovering == 1 )); then
            log "recovered: loss ${loss}%"
            recovering=0
        fi
        bad=0
        tries=0
        sleep "$INTERVAL"
        continue
    fi

    bad=$((bad + 1))
    log "loss ${loss}% (bad check ${bad}/${BAD_CHECKS})"
    if (( bad < BAD_CHECKS )); then
        sleep "$INTERVAL"
        continue
    fi

    rebind
    bad=0
    recovering=1
    tries=$((tries + 1))
    if (( tries >= MAX_TRIES )); then
        log "still unhealthy after ${tries} rebinds; backing off ${BACKOFF}s"
        tries=0
        sleep "$BACKOFF"
    else
        sleep "$SETTLE"
    fi
done
