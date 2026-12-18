#!/bin/bash
# DESC: Health gate after a srv0 Helmfile deploy. Waits for Helm release
# workloads and K3s HelmChart install Jobs to complete or fail.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

command -v kubectl >/dev/null 2>&1 || {
    echo "Error: kubectl not found on PATH" >&2
    exit 1
}

if ! kubectl get nodes >/dev/null 2>&1; then
    echo "Error: cannot reach the Kubernetes API (unlock kubeconfig first)" >&2
    exit 1
fi

# Wait for every namespaced workload to have its observed generation and
# available replicas reconciled by the API server. This is a bounded poll;
# Helm has already applied every release.
deadline=$((SECONDS + 600))
while [ "$SECONDS" -lt "$deadline" ]; do
    pending=$(kubectl get deploy,statefulset,daemonset -A -o json |
        jq -r '
          .items[] |
          select(
            (.metadata.namespace != "kube-system") and
            (
              (.kind == "Deployment" and
                ((.status.observedGeneration // 0) < (.metadata.generation // 1) or
                 (.status.availableReplicas // 0) < (.spec.replicas // 1))) or
              (.kind == "StatefulSet" and
                ((.status.observedGeneration // 0) < (.metadata.generation // 1) or
                 (.status.readyReplicas // 0) < (.spec.replicas // 1))) or
              (.kind == "DaemonSet" and
                ((.status.observedGeneration // 0) < (.metadata.generation // 1) or
                 (.status.numberReady // 0) < (.status.desiredNumberScheduled // 1)))
            )
          ) | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"' 2>/dev/null || true)
    [ -z "$pending" ] && break
    sleep 5
done

if [ -n "$pending" ]; then
    echo "Error: workloads still not ready:" >&2
    echo "$pending" >&2
    exit 1
fi

failed=$(kubectl get jobs -A -l 'helmcharts.helm.cattle.io/chart' -o json 2>/dev/null |
    jq -r '.items[] | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) |
        "\(.metadata.namespace)/\(.metadata.name)"' 2>/dev/null || true)
if [ -n "$failed" ]; then
    echo "Error: HelmChart install Jobs failed:" >&2
    echo "$failed" >&2
    exit 1
fi

failed_charts=$(kubectl get helmcharts.helm.cattle.io -A -o json 2>/dev/null |
    jq -r '.items[] | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) |
        "\(.metadata.namespace)/\(.metadata.name)"' 2>/dev/null || true)
if [ -n "$failed_charts" ]; then
    echo "Error: HelmChart resources failed:" >&2
    echo "$failed_charts" >&2
    exit 1
fi

echo "verify-srv0: all observed workloads are ready"
