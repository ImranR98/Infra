#!/bin/bash
# DESC: Bootstrap THIS machine as the K3s control plane: node prep, the official
# get.k3s.io installer, server config, static node labels, and Kata runtime.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

skip_kata=false
[ "${1:-}" = "--skip-kata" ] && skip_kata=true

SU="sudo"
node_ip="$(get_node_ip)"

echo "==> Node prep"
$SU env K3S_ROLE=server bash "$INFRA_ROOT/scripts/k3s-node-prep.sh"

k3s_version="$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\?\(v[0-9][^"[:space:]]*\)"\?.*/\1/p' \
    "$INFRA_ROOT/targets/srv0/k3s-base/templates/system-upgrade.yaml" | head -1)"
[ -n "$k3s_version" ] || { echo "Error: could not read the K3s Plan version" >&2; exit 1; }

echo "==> Installing K3s $k3s_version"
if ! command -v k3s >/dev/null 2>&1; then
    curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true INSTALL_K3S_VERSION="$k3s_version" sh -
fi

echo "==> Writing server config"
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
for _ in $(seq 60); do
    [ -f /var/lib/rancher/k3s/server/token ] && break
    sleep 5
done
$SU test -f /var/lib/rancher/k3s/server/token

kubectl_bin="$(command -v kubectl)"
for _ in $(seq 24); do
    $SU "$kubectl_bin" get nodes >/dev/null 2>&1 && break
    sleep 5
done
$SU "$kubectl_bin" get nodes >/dev/null

echo "==> Static node labels"
$SU "$kubectl_bin" label node "$(hostname)" \
    infra.local/hostpath-main=true \
    infra.local/external-exposed=true --overwrite

if [ "$skip_kata" != true ]; then
    echo "==> Installing Kata runtime"
    helm_bin="$(command -v helm)"
    $SU env KUBECONFIG=/etc/rancher/k3s/k3s.yaml \
        PATH="$(dirname "$kubectl_bin"):$(dirname "$helm_bin"):$PATH" \
        INFRA_ROOT="$INFRA_ROOT" \
        bash "$INFRA_ROOT/scripts/kata-runtime.sh" install "$(hostname)"
fi

echo "k3s-server: control plane ready."
