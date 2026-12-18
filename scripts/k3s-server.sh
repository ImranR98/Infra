#!/bin/bash
# DESC: Bootstrap THIS machine as the K3s control plane: node prep, the official
# get.k3s.io installer, server config (cluster-init, flannel-wireguard), and
# static node labels. Run ON the node — no args.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--skip-kata]   (run ON the control-plane machine)

  --skip-kata   do not install the Kata Containers runtime on this node
EOF
    exit 1
}

skip_kata=false
while [ $# -gt 0 ]; do
    case "$1" in
        --skip-kata) skip_kata=true; shift ;;
        -h | --help) usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage ;;
    esac
done

SU="sudo"
node_ip="$(get_node_ip)"
[ -n "$node_ip" ] || { echo "Error: cannot determine this machine's IP" >&2; exit 1; }

echo "==> Node prep"
$SU env K3S_ROLE=server bash "$INFRA_ROOT/scripts/k3s-node-prep.sh"

# The installer only runs when k3s is missing — re-running never re-installs,
# so it can't fight system-upgrade-controller's ownership of upgrades.
echo "==> Installing K3s"
if ! command -v k3s >/dev/null 2>&1; then
    curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true INSTALL_K3S_VERSION=stable sh -
fi

echo "==> Writing server config"
# Flannel selects the interface owning node-ip, so no flannel-iface is needed
# to keep VPN interfaces out. Shared keys (SELinux, kubeconfig mode, flannel
# backend, leader-election lease tolerances) live in
# scripts/k3s-server-config-common.yaml.
$SU mkdir -p /etc/rancher/k3s
{
    printf 'node-ip: %s\n' "$node_ip"
    echo 'cluster-init: true'
    cat "$INFRA_ROOT/scripts/k3s-server-config-common.yaml"
} | $SU tee /etc/rancher/k3s/config.yaml >/dev/null

echo "==> Installing audit policy"
$SU install -d -m 0700 /var/lib/rancher/k3s/server/logs
$SU install -m 0600 "$INFRA_ROOT/scripts/k3s-audit-policy.yaml" /etc/rancher/k3s/audit-policy.yaml

echo "==> Starting K3s"
$SU systemctl daemon-reload
$SU systemctl enable --now k3s

echo "==> Waiting for the server token and the API"
for _ in $(seq 1 60); do
    [ -f /var/lib/rancher/k3s/server/token ] && break
    sleep 5
done
[ -f /var/lib/rancher/k3s/server/token ] || { echo "Error: k3s server token never appeared" >&2; exit 1; }

# The kubeconfig is root-only — run the cluster calls as root.
kubectl_bin="$(command -v kubectl)" || { echo "Error: kubectl not found" >&2; exit 1; }
for _ in $(seq 1 24); do
    $SU "$kubectl_bin" get nodes >/dev/null 2>&1 && break
    sleep 5
done
$SU "$kubectl_bin" get nodes >/dev/null 2>&1 || { echo "Error: Kubernetes API never became reachable" >&2; exit 1; }

echo "==> Static node labels"
$SU "$kubectl_bin" label node "$(hostname)" \
    infra.local/hostpath-main=true \
    infra.local/external-exposed=true --overwrite

if [ "$skip_kata" != true ]; then
    echo "==> Installing Kata runtime"
    helm_bin="$(command -v helm)" || { echo "Error: helm not found (run scripts/prereqs.sh)" >&2; exit 1; }
    $SU env KUBECONFIG=/etc/rancher/k3s/k3s.yaml \
        PATH="$(dirname "$kubectl_bin"):$(dirname "$helm_bin"):$PATH" \
        INFRA_ROOT="$INFRA_ROOT" \
        bash "$INFRA_ROOT/scripts/kata-runtime.sh" install "$(hostname)"
fi

echo "k3s-server: control plane ready."
