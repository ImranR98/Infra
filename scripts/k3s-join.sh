#!/bin/bash
# DESC: Join a node to the K3s cluster. Run ON the control plane: reads the
# token there, streams node prep + the official installer to the joining node
# over SSH (the token travels via stdin only — never argv), waits for Ready,
# then applies optional node labels. Prompts for sudo on both machines (they
# may differ).
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"

SU="sudo"
kubectl_bin="$(command -v kubectl)" || { echo "Error: kubectl not found" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $(basename "$0") <node_ip> <node_user> [options]

  --role agent|server          joining role (default: agent)
  --hostpath-main              label the node infra.local/hostpath-main=true
  --skip-kata                  do not install the Kata Containers runtime

Run ON the control plane. The first SSH to the node prompts to accept the host
key — the same trust model as plain ssh.
EOF
    exit 1
}

[ $# -ge 2 ] || usage
node_ip="$1"
node_user="$2"
shift 2

k3s_role=agent
hostpath_main=false
skip_kata=false
while [ $# -gt 0 ]; do
    case "$1" in
        --role) k3s_role="${2:?--role needs agent|server}"; shift 2 ;;
        --hostpath-main) hostpath_main=true; shift ;;
        --skip-kata) skip_kata=true; shift ;;
        -h | --help) usage ;;
        *) echo "Error: unknown option '$1'" >&2; usage ;;
    esac
done

[[ "$node_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "Error: node_ip must be an IPv4 address" >&2; exit 1; }
[[ "$node_user" =~ ^[a-zA-Z0-9_-]+$ ]] || { echo "Error: invalid node_user" >&2; exit 1; }
[[ "$k3s_role" == agent || "$k3s_role" == server ]] || { echo "Error: --role must be agent or server" >&2; exit 1; }

echo "==> Reading the K3s server token (sudo on this machine)"
token="$($SU cat /var/lib/rancher/k3s/server/token)"
server_ip="$(get_node_ip)"
[ -n "$server_ip" ] || { echo "Error: cannot determine the control plane's IP" >&2; exit 1; }

echo "==> Provisioning $node_ip over SSH (sudo on the node)"
remote_script="$(
    # Role/connection vars first: k3s-node-prep.sh reads K3S_JOIN_ROLE to apply
    # the control-plane I/O protection only on server nodes.
    printf 'K3S_JOIN_ROLE=%q\n' "$k3s_role"
    printf 'K3S_JOIN_TOKEN=%q\n' "$token"
    printf 'K3S_SERVER_IP=%q\n' "$server_ip"
    printf 'K3S_NODE_IP=%q\n' "$node_ip"
    cat "$INFRA_ROOT/scripts/k3s-node-prep.sh"
    cat <<'REMOTE_SCRIPT'

# ---- K3s install (the official get.k3s.io installer — runs only when k3s is
# missing, so re-provision never fights system-upgrade-controller) ----
if [ "$K3S_JOIN_ROLE" = agent ]; then
    install -d -m 755 /etc/systemd/system
    umask 077
    printf 'K3S_TOKEN=%s\n' "$K3S_JOIN_TOKEN" >/etc/systemd/system/k3s-agent.service.env
    export INSTALL_K3S_EXEC="agent --server https://$K3S_SERVER_IP:6443 --node-ip $K3S_NODE_IP"
    if ! command -v k3s >/dev/null 2>&1; then
        curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true INSTALL_K3S_VERSION=stable sh -
    fi
    systemctl daemon-reload
    systemctl enable --now k3s-agent
else
    install -d -m 755 /etc/rancher/k3s
    umask 077
    cat >/etc/rancher/k3s/config.yaml <<EOF2
node-ip: $K3S_NODE_IP
server: https://$K3S_SERVER_IP:6443
token: $K3S_JOIN_TOKEN
EOF2
REMOTE_SCRIPT
    # Shared server config keys (SELinux, kubeconfig mode, flannel backend,
    # leader-election lease tolerances) appended to the role-specific keys.
    printf "cat >>/etc/rancher/k3s/config.yaml <<'K3S_CONFIG_COMMON_EOF'\n"
    cat "$INFRA_ROOT/scripts/k3s-server-config-common.yaml"
    printf 'K3S_CONFIG_COMMON_EOF\n'
    # The audit policy must exist before kube-apiserver reads the config key.
    printf 'install -d -m 0700 /var/lib/rancher/k3s/server/logs\n'
    printf "cat >/etc/rancher/k3s/audit-policy.yaml <<'K3S_AUDIT_POLICY_EOF'\n"
    cat "$INFRA_ROOT/scripts/k3s-audit-policy.yaml"
    printf 'K3S_AUDIT_POLICY_EOF\n'
    cat <<'REMOTE_SCRIPT2'
    if ! command -v k3s >/dev/null 2>&1; then
        curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true INSTALL_K3S_VERSION=stable sh -
    fi
    systemctl daemon-reload
    systemctl enable --now k3s
fi
REMOTE_SCRIPT2
)"
ssh -t "$node_user@$node_ip" "sudo bash -s" <<<"$remote_script"

echo "==> Waiting for the node to register and become Ready"
node_name=""
for _ in $(seq 1 30); do
    node_name=$($SU "$kubectl_bin" get nodes -o json 2>/dev/null |
        jq -r --arg ip "$node_ip" '.items[] | select((.status.addresses // []) | any(.address == $ip)) | .metadata.name' |
        awk 'NR==1')
    [ -n "$node_name" ] || { sleep 5; continue; }
    $SU "$kubectl_bin" get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True && break
    sleep 5
done
[ -n "$node_name" ] || { echo "Error: the joining node never registered" >&2; exit 1; }
echo "Node '$node_name' is Ready."

if [ "$hostpath_main" = true ]; then
    $SU "$kubectl_bin" label node "$node_name" infra.local/hostpath-main=true --overwrite
fi

if [ "$skip_kata" != true ]; then
    echo "==> Installing Kata runtime on $node_name"
    helm_bin="$(command -v helm)" || { echo "Error: helm not found (run scripts/prereqs.sh)" >&2; exit 1; }
    $SU env KUBECONFIG=/etc/rancher/k3s/k3s.yaml \
        PATH="$(dirname "$kubectl_bin"):$(dirname "$helm_bin"):$PATH" \
        INFRA_ROOT="$INFRA_ROOT" \
        bash "$INFRA_ROOT/scripts/kata-runtime.sh" install "$node_name"
fi

echo "k3s-join: node '$node_name' joined."
