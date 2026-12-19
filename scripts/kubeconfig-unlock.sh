#!/bin/bash
# DESC: Temporarily grant this user's dev session read access to the root-only
# K3s admin kubeconfig via an ACL + ~/.kube/config symlink, then clean up on
# Ctrl-C. Run as your user. `--lock` removes a leftover unlock.
set -euo pipefail

SU="sudo"
K3S_KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
USER_KUBECONFIG="$HOME/.kube/config"

lock() {
    if [ -L "$USER_KUBECONFIG" ] && [ "$(readlink "$USER_KUBECONFIG")" = "$K3S_KUBECONFIG" ]; then
        rm -f "$USER_KUBECONFIG"
    fi
    $SU setfacl -x "u:$(id -un)" "$K3S_KUBECONFIG" 2>/dev/null || true
}

if [ "${1:-}" = "--lock" ]; then
    lock
    echo "kubeconfig locked."
    exit 0
fi

trap lock EXIT
trap 'exit 0' INT TERM HUP

mkdir -p "$HOME/.kube"
chmod 700 "$HOME/.kube"
# The explicit mask keeps the named-user ACL effective despite k3s's chmod 600.
$SU setfacl -m "u:$(id -un):r,m::r" "$K3S_KUBECONFIG"
ln -sfn "$K3S_KUBECONFIG" "$USER_KUBECONFIG"

echo "kubeconfig unlocked for $(id -un). Press Ctrl-C to lock."
while :; do
    sleep 3600
done
