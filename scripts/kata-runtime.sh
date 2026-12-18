#!/bin/bash
# DESC: Install or remove the Kata Containers microVM runtime on a K3s node.
# Uses the pinned upstream kata-deploy image/stages, but runs the one-shot node
# Jobs privileged with SELinux type spc_t instead of loading kata-deploy's
# installer policy module. No host SELinux setting, file label, or module is
# changed. RuntimeClass and workload opt-in live in the base/apps charts.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"

KATA_VERSION="4.4.0"
KATA_CHART="oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy"
KATA_NAMESPACE="${KATA_NAMESPACE:-kube-system}"
KATA_NODE_LABEL="katacontainers.io/kata-runtime=true"

usage() {
    cat <<EOF
Usage: $(basename "$0") <install|uninstall> [node]

  install    install the pinned Kata runtime on the node (default: the
             infra.local/hostpath-main=true node) and label it kata-capable
  uninstall  remove Kata from the node, restart K3s, and remove the label

Runs with the caller's kubectl access. Requires helm, kubectl, python3 + PyYAML.
The base chart owns the RuntimeClass; apps opt in with a runtimeClassName.
EOF
    exit 1
}

action="${1:-}"
case "$action" in
    install | uninstall) ;;
    -h | --help) usage ;;
    *) usage ;;
esac
[ $# -le 2 ] || usage

for tool in kubectl helm python3; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "Error: $tool not found" >&2
        exit 1
    }
done
python3 -c 'import yaml' 2>/dev/null || {
    echo "Error: python3 PyYAML not found" >&2
    exit 1
}

node="${2:-}"
if [ -z "$node" ]; then
    node=$(kubectl get nodes -l infra.local/hostpath-main=true \
        -o jsonpath='{.items[0].metadata.name}')
    [ -n "$node" ] || {
        echo "Error: no infra.local/hostpath-main=true node found" >&2
        exit 1
    }
fi
kubectl get node "$node" >/dev/null

tmp="$(umask 077; mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Render only the qemu-runtime-rs shim's per-node Job templates. The chart's
# job mode dispatcher/RBAC are not applied; this script drives the same staged
# install/cleanup Jobs directly, pinned to the chosen node.
helm template kata-deploy "$KATA_CHART" --version "$KATA_VERSION" \
    --set k8sDistribution=k3s \
    --set deploymentMode=job \
    --set "job.nodes={$node}" \
    --set imagePullPolicy=IfNotPresent \
    --set shims.disableAll=true \
    --set shims.qemu-runtime-rs.enabled=true >"$tmp/rendered.yaml"

stage="$action"
if [ "$stage" = uninstall ]; then stage="cleanup"; fi
job_name="kata-deploy-${stage}-$(printf '%s' "$node" | tr -c 'a-z0-9-' '-' | sed 's/-*$//')"

runtime_version=$(kubectl get node "$node" \
    -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}')
[ -n "$runtime_version" ] || {
    echo "Error: cannot read $node containerRuntimeVersion" >&2
    exit 1
}

python3 - "$tmp/rendered.yaml" "$tmp/job.yaml" "$stage" "$job_name" "$KATA_NAMESPACE" "$node" "$runtime_version" <<'PY'
import sys
import yaml

rendered, out, stage, name, namespace, node, runtime_version = sys.argv[1:]
docs = list(yaml.safe_load_all(open(rendered)))
cm = next(d for d in docs if d and d.get("kind") == "ConfigMap" and
          d["metadata"]["name"] == "kata-deploy-job-templates")
job = yaml.safe_load(cm["data"][f"{stage}-job.yaml"])
job["metadata"]["name"] = name
job["metadata"]["namespace"] = namespace
pod = job["spec"]["template"]["spec"]
pod["nodeName"] = node
pod["securityContext"] = {"seLinuxOptions": {"type": "spc_t"}}
for c in pod.get("initContainers", []) + pod.get("containers", []):
    sc = c.setdefault("securityContext", {})
    sc["privileged"] = True
    sc["allowPrivilegeEscalation"] = True
    c["imagePullPolicy"] = "IfNotPresent"
    # The upstream chart's job dispatcher normally injects this; these pods
    # hold no API token, so supply the node's version directly.
    c.setdefault("env", []).append(
        {"name": "CONTAINER_RUNTIME_VERSION", "value": runtime_version}
    )
with open(out, "w") as f:
    yaml.safe_dump(job, f, sort_keys=False)
PY

echo "==> $action Kata $KATA_VERSION on $node ($job_name)"
kubectl -n "$KATA_NAMESPACE" delete job "$job_name" --ignore-not-found >/dev/null
kubectl apply -f "$tmp/job.yaml" >/dev/null

# K3s restarts during the CRI stage, so reconnect rather than rely on a single
# watch stream.
for _ in $(seq 1 360); do
    state=$(kubectl -n "$KATA_NAMESPACE" get job "$job_name" \
        -o jsonpath='{.status.conditions[?(@.type=="Complete")].status} {.status.conditions[?(@.type=="Failed")].status}' \
        2>/dev/null || true)
    case "$state" in
        "True "*) break ;;
        *" True"*)
            kubectl -n "$KATA_NAMESPACE" logs -l "job-name=$job_name" \
                --all-containers --prefix --tail=120 >&2 || true
            echo "Error: $job_name failed" >&2
            exit 1
            ;;
    esac
    sleep 5
done
state=$(kubectl -n "$KATA_NAMESPACE" get job "$job_name" \
    -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
[ "$state" = "True" ] || {
    echo "Error: timed out waiting for $job_name" >&2
    exit 1
}

if [ "$action" = install ]; then
    kubectl label node "$node" "$KATA_NODE_LABEL" --overwrite >/dev/null
    echo "Kata installed on $node; node labelled $KATA_NODE_LABEL"
else
    kubectl label node "$node" "${KATA_NODE_LABEL%%=*}-" >/dev/null 2>&1 || true
    echo "Kata removed from $node"
fi
