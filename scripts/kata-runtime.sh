#!/bin/bash
# DESC: Install or remove the Kata Containers microVM runtime on a K3s node.
# Uses the pinned upstream kata-deploy image/stages, running the one-shot node
# Jobs privileged with SELinux type spc_t.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

KATA_VERSION="4.4.0"
KATA_CHART="oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy"
KATA_NAMESPACE="${KATA_NAMESPACE:-kube-system}"
KATA_NODE_LABEL="katacontainers.io/kata-runtime=true"

action="${1:?usage: kata-runtime.sh <install|uninstall> [node]}"
node="${2:-}"
if [ -z "$node" ]; then
    node=$(kubectl get nodes -l infra.local/hostpath-main=true \
        -o jsonpath='{.items[0].metadata.name}')
fi

tmp="$(umask 077; mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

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
    c.setdefault("env", []).append(
        {"name": "CONTAINER_RUNTIME_VERSION", "value": runtime_version}
    )
with open(out, "w") as f:
    yaml.safe_dump(job, f, sort_keys=False)
PY

echo "==> $action Kata $KATA_VERSION on $node ($job_name)"
kubectl -n "$KATA_NAMESPACE" delete job "$job_name" --ignore-not-found >/dev/null
kubectl apply -f "$tmp/job.yaml" >/dev/null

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
