#!/bin/bash
# DESC: Update K3s node IP after a network change
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

SU="sudo"

new_ip="$(get_node_ip | head -1)"
if [ "${1:-}" = "--ip" ]; then
    new_ip="$2"
fi

current_node_ip=$(grep -hPo '^\s*node-ip: \K.*' /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d/*.yaml 2>/dev/null | head -1 || true)
if [ "$current_node_ip" = "$new_ip" ]; then
    echo "Node IP matches ($new_ip). Nothing to do."
    exit 0
fi
if [ -n "$current_node_ip" ]; then
    echo "Updating K3s node IP: $current_node_ip → $new_ip"
else
    echo "Setting K3s node IP to $new_ip."
fi

$SU mkdir -p /etc/rancher/k3s/config.yaml.d
for f in /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d/*.yaml; do
    [ -f "$f" ] || continue
    $SU sed -i "s/^\([[:space:]]*\)node-ip: .*/\1node-ip: ${new_ip}/" "$f"
done
printf 'node-ip: %s\n' "$new_ip" |
    $SU tee /etc/rancher/k3s/config.yaml.d/50-node-ip.yaml >/dev/null

$SU systemctl daemon-reload

_etcd_reachable() {
    curl -sk --connect-timeout 2 https://127.0.0.1:2379/version >/dev/null 2>&1
}

_etcdctl() {
    $SU etcdctl \
        --endpoints=https://127.0.0.1:2379 \
        --cacert=/var/lib/rancher/k3s/server/tls/etcd/server-ca.crt \
        --cert=/var/lib/rancher/k3s/server/tls/etcd/server-client.crt \
        --key=/var/lib/rancher/k3s/server/tls/etcd/server-client.key \
        "$@"
}

_ensure_etcdctl() {
    command -v etcdctl >/dev/null 2>&1 && return 0
    _etcd_reachable || return 1
    echo "Installing etcdctl..."
    local etcd_ver
    etcd_ver=$(curl -sk https://127.0.0.1:2379/version 2>/dev/null |
        grep -oP '"etcdserver":"\K[^"]+' | sed 's/^v//; s/+.*//; s/-k3s.*//' | head -1 || true)
    if [ -z "$etcd_ver" ]; then
        echo "Error: could not determine etcd server version for etcdctl download." >&2
        return 1
    fi
    curl -fsSL --connect-timeout 10 --max-time 60 \
        "https://github.com/etcd-io/etcd/releases/download/v${etcd_ver}/etcd-v${etcd_ver}-linux-amd64.tar.gz" |
        $SU tar xz -C /usr/local/bin --strip-components=1 "etcd-v${etcd_ver}-linux-amd64/etcdctl"
}

_etcd_update_members() {
    local member_ids member_id
    member_ids=$(_etcdctl member list 2>/dev/null |
        awk -F, -v n="$(hostname)-" '$3 ~ "^"n {print $1}' || true)
    for member_id in $member_ids; do
        if _etcdctl member update "$member_id" --peer-urls="https://${new_ip}:2380" >/dev/null 2>&1; then
            echo "Updated etcd member $member_id peer URL to https://${new_ip}:2380"
        fi
    done
}

if [ -d /var/lib/rancher/k3s/server/db/etcd ] && _etcd_reachable && _ensure_etcdctl; then
    # etcd's peer URL must be updated before k3s restarts; a synchronous
    # restart otherwise deadlocks waiting for the member URL to match.
    echo "Updating etcd member peer URL before k3s restart..."
    _etcd_update_members
fi

if systemctl is-active --quiet k3s.service 2>/dev/null; then
    $SU systemctl restart --no-block k3s.service
elif systemctl is-active --quiet k3s-agent.service 2>/dev/null; then
    $SU systemctl restart --no-block k3s-agent.service
fi

if [ -d /var/lib/rancher/k3s/server/db/etcd ]; then
    echo "Waiting for etcd..."
    etcd_up=false
    for _ in $(seq 12); do
        if _etcd_reachable; then
            etcd_up=true
            break
        fi
        sleep 5
    done
    if [ "$etcd_up" = true ] && _ensure_etcdctl; then
        _etcd_update_members
    fi
fi

echo "Waiting for cluster to be ready..."
wait_for_k3s_cluster 150

node_name=$(kubectl get node "$(hostname)" -o jsonpath='{.metadata.name}' 2>/dev/null || true)
if [ -n "$node_name" ]; then
    kubectl annotate node "$node_name" flannel.alpha.coreos.com/public-ip="$new_ip" --overwrite 2>/dev/null || true
    patch=$(kubectl get node "$node_name" -o json 2>/dev/null |
        jq --arg ip "$new_ip" '{status: {addresses: (.status.addresses | map(if .type == "InternalIP" then .address = $ip else . end))}}') &&
        kubectl patch node "$node_name" --subresource=status --type=merge -p "$patch" 2>/dev/null || true
fi

echo "Done. K3s node IP updated to $new_ip."
