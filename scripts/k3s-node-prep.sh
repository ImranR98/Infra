#!/bin/bash
# DESC: Prepare a K3s node: sysctls and firewall ports/trusted CIDRs.
# Runs ON the node as root (sudo). Shared by k3s-server.sh and k3s-join.sh.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() {
    echo "Usage: $(basename "$0")   (run as root on a K3s node)" >&2
    exit "${1:-1}"
}
case "${1:-}" in
    -h | --help) usage 0 ;;
    "") ;;
    *) echo "Error: unexpected argument '$1'" >&2; usage 2 ;;
esac
[ $# -le 1 ] || { echo "Error: unexpected arguments: $*" >&2; usage 2; }

[ "$(id -u)" -eq 0 ] || { echo "Error: must run as root (sudo $0)" >&2; exit 1; }

# ---- sysctls ----------------------------------------------------------------
cat >/etc/sysctl.d/90-k3s.conf <<'EOF'
# K3s node tuning — applied by scripts/k3s-node-prep.sh
fs.inotify.max_user_watches = 6000000
fs.inotify.max_user_instances = 512
user.max_user_namespaces = 28633

# Bound dirty writeback so a burst writer (backup/image pull) cannot queue
# gigabytes behind etcd's fsyncs — a shallow queue keeps commit latency bounded.
# 64M/16M, not 256M/64M: a slow root device shows fsync stalls of 50-290ms
# once bursts queue, and etcd's commit latency scales with the queued depth.
vm.dirty_bytes = 67108864
vm.dirty_background_bytes = 16777216
EOF
sysctl --system >/dev/null

# ---- firewall (K3s ports + pod/service CIDRs + LAN exposure) -----------------
# Open every port the stack needs explicitly, so this works regardless of the
# zone's default range (FedoraWorkstation ships 1025-65535 open; minimal
# installs don't): 80/443 Traefik, 6443 apiserver, 2379/2380 etcd,
# 5001 k3s embedded registry, 8472 flannel VXLAN, 51820/51821 flannel-wireguard.
# etcd stays open deliberately: it is mTLS-authenticated and a future second
# server would need it between control-plane IPs. 10250 stays open because
# clustered Alloy may scrape a node's kubelet from another node, and that
# cross-node pod traffic is SNAT'd to the peer's LAN IP (pod-CIDR trust does
# not apply); kubelet requires auth, so anonymous LAN access is a 401.
# The pod/service CIDRs MUST stay in the trusted zone: firewalld's forward
# path rejects pod traffic (same-node bridge and cross-node VXLAN) without
# them — removing the trust broke DNS and all pod-to-pod traffic cluster-wide
# (tried and reverted; ICMP host-prohibited). Pod-to-LAN is contained at the
# CNI instead (apps-namespace egress NetworkPolicies).
# 9100 stays dropped: node-exporter is unauthenticated and Alloy scrapes it on
# the pod network. Loopback bypasses firewalld and the pod CIDRs are in the
# trusted zone, so the plain drop is safe (no source allowlist needed).
# The VPN subnet gets the same trust as the pod CIDRs: wg0 appears at runtime,
# so firewalld never binds it to a zone.
# priority=-10 keeps it in the zone's _pre chain, ahead of any open range.
if command -v firewall-cmd >/dev/null 2>&1; then
    zone="$(firewall-cmd --get-default-zone)"
    for port in 80/tcp 443/tcp 6443/tcp 2379/tcp 2380/tcp 5001/tcp 8472/udp 51820/udp 51821/udp 10250/tcp; do
        firewall-cmd --permanent --add-port="$port" >/dev/null
    done
    for src in 10.42.0.0/16 10.43.0.0/16 10.100.0.0/24; do
        firewall-cmd --permanent --zone=trusted --add-source="$src" >/dev/null
    done
    rule="rule priority=-10 family=ipv4 port port=9100 protocol=tcp drop"
    firewall-cmd --permanent --zone="$zone" --query-rich-rule="$rule" >/dev/null 2>&1 ||
        firewall-cmd --permanent --zone="$zone" --add-rich-rule="$rule" >/dev/null
    # LAN clients reach Traefik's hostPorts through the forward path. The LAN
    # interface's zone does not forward to the unzoned pod bridge, so allow
    # LAN -> trusted (pod/overlay/VPN) explicitly. Pod NetworkPolicies still
    # gate the pods; host input rules (e.g. the 9100 drop) are unchanged.
    firewall-cmd --permanent --new-policy=lan-to-pods >/dev/null 2>&1 || true
    firewall-cmd --permanent --policy=lan-to-pods --add-ingress-zone="$zone" >/dev/null
    firewall-cmd --permanent --policy=lan-to-pods --add-egress-zone=trusted >/dev/null
    firewall-cmd --permanent --policy=lan-to-pods --set-target=ACCEPT >/dev/null
    firewall-cmd --reload
elif command -v ufw >/dev/null 2>&1; then
    ufw allow from 10.42.0.0/16
    ufw allow from 10.43.0.0/16
    ufw allow from 10.100.0.0/24
    ufw allow 80/tcp
    ufw allow 443/tcp
    ufw allow 6443/tcp
    ufw allow 2379/tcp
    ufw allow 2380/tcp
    ufw allow 5001/tcp
    ufw allow 8472/udp
    ufw allow 51820/udp
    ufw allow 51821/udp
    ufw allow 10250/tcp
    ufw deny 9100/tcp
fi

# ---- control-plane I/O protection (server nodes only) ------------------------
# etcd/apiserver/kubelet run in system.slice; pods run in kubepods.slice. The
# pod slice's IOWeight only binds on an elevator that honors weights (BFQ);
# where the device runs `none` it is inert (this node's NVMe does), but it is
# applied for the nodes/devices where it does bind. Agents don't run etcd, so
# this is server-only.
role="${K3S_ROLE:-${K3S_JOIN_ROLE:-}}"
if [ -z "$role" ] && { [ -d /var/lib/rancher/k3s/server ] || systemctl is-active --quiet k3s; }; then
    role=server
fi
if [ "$role" = server ]; then
    install -d -m 755 /etc/systemd/system/kubepods.slice.d
    cat >/etc/systemd/system/kubepods.slice.d/io.conf <<'EOF'
[Slice]
IOAccounting=true
IOWeight=10
EOF
    # A weekly fstrim of the LUKS root can stall etcd's fdatasyncs for seconds;
    # idle CPU priority keeps the trim from starving the control plane (the
    # idle I/O class is inert while the device elevator is `none`).
    install -d -m 755 /etc/systemd/system/fstrim.service.d
    cat >/etc/systemd/system/fstrim.service.d/io-priority.conf <<'EOF'
[Service]
Nice=19
IOSchedulingClass=idle
EOF
    systemctl daemon-reload
    systemctl set-property --runtime kubepods.slice IOAccounting=true IOWeight=10 2>/dev/null || true
    echo "k3s-node-prep: control-plane I/O protection applied (kubepods.slice IOWeight=10, fstrim idle priority)"
fi

# ---- K3s config dir ----------------------------------------------------------
mkdir -p /etc/rancher/k3s

echo "k3s-node-prep: done."
