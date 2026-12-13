#!/bin/bash
# DESC: Apply the K3s audit-logging and secrets-encryption settings to an
# existing server. Run as root on srv0: it backs up the server config, installs
# the audit policy, appends the missing config keys, restarts K3s, and checks
# the result. This is a control-plane restart.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi

config="/etc/rancher/k3s/config.yaml"
policy="/etc/rancher/k3s/audit-policy.yaml"
logdir="/var/lib/rancher/k3s/server/logs"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--reencrypt]

  --reencrypt  After the restart, reencrypt existing Secrets with the new key.
               Safe to run once; it can take a while on a large cluster.
EOF
    exit 1
}

reencrypt=false
case "${1:-}" in
    "") ;;
    --reencrypt) reencrypt=true ;;
    -h | --help) usage ;;
    *) usage ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "Error: run as root" >&2; exit 1; }
command -v k3s >/dev/null 2>&1 || { echo "Error: k3s not found" >&2; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl not found" >&2; exit 1; }
[ -f "$config" ] || { echo "Error: $config not found" >&2; exit 1; }
[ -f "$INFRA_ROOT/scripts/k3s-audit-policy.yaml" ] || {
    echo "Error: scripts/k3s-audit-policy.yaml not found" >&2
    exit 1
}

backup="$config.bak.$(date +%Y%m%d-%H%M%S)"
cp -a "$config" "$backup"
echo "==> Backed up $config to $backup"

install -d -m 0700 "$logdir"
install -m 0600 "$INFRA_ROOT/scripts/k3s-audit-policy.yaml" "$policy"
echo "==> Installed audit policy at $policy"

add_key() {
    local key="$1" line="$2"
    if grep -q "^${key}:" "$config"; then
        echo "==> $key already set; leaving it"
    else
        printf '%s\n' "$line" >>"$config"
        echo "==> Added $key"
    fi
}
# Older runs/versions may have written the audit-* keys at the top level.
# Current K3s rejects those with "Unknown flag"; remove them and use the
# kube-apiserver-arg passthrough instead.
sed -i -E '/^audit-(policy-file|log-path|log-maxage|log-maxbackup|log-maxsize):/d' "$config"
add_key secrets-encryption "secrets-encryption: true"
if ! grep -q '^kube-apiserver-arg:' "$config"; then
    cat >>"$config" <<EOF
kube-apiserver-arg:
  - audit-policy-file=$policy
  - audit-log-path=$logdir/audit.log
  - audit-log-maxage=7
  - audit-log-maxbackup=7
  - audit-log-maxsize=100
EOF
    echo "==> Added kube-apiserver-arg audit flags"
else
    echo "==> kube-apiserver-arg already present; merge the audit flags manually if missing"
fi

echo "==> Restarting K3s"
systemctl restart k3s

echo "==> Waiting for the API"
for _ in $(seq 1 60); do
    if kubectl get --raw /readyz >/dev/null 2>&1; then
        break
    fi
    sleep 5
done
kubectl get --raw /readyz >/dev/null 2>&1 || {
    echo "Error: API did not become ready; restore $backup and restart K3s" >&2
    exit 1
}

echo "==> Audit log"
# Generate an auditable metadata event before checking the file.
kubectl get secrets -n kube-system >/dev/null 2>&1 || true
sleep 2
ls -l "$logdir/audit.log" || echo "WARNING: audit log not created yet"
echo "==> Secrets encryption status"
for _ in $(seq 1 12); do
    if k3s secrets-encrypt status; then
        break
    fi
    sleep 5
done

if [ "$reencrypt" = true ]; then
    echo "==> Reencrypting existing Secrets"
    k3s secrets-encrypt reencrypt -f
    k3s secrets-encrypt status
fi

echo "k3s hardening applied. Rollback: restore $backup and restart K3s."
