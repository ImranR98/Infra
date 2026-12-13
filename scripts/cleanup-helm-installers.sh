#!/bin/bash
# DESC: Remove the standing cluster-admin ServiceAccount and ClusterRoleBinding
# that the K3s helm-controller creates for each HelmChart install Job. The
# completed Job is left in place on purpose: deleting it makes the controller
# recreate the Job, ServiceAccount and binding together. Re-run this after any
# HelmChart upgrade; the next operation recreates the pair only for its duration.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"

command -v kubectl >/dev/null 2>&1 || {
    echo "cleanup-helm-installers: kubectl not found" >&2
    exit 1
}

if ! kubectl get nodes >/dev/null 2>&1; then
    echo "cleanup-helm-installers: cannot reach the cluster (run scripts/kubeconfig-unlock.sh)" >&2
    exit 1
fi

cleaned=0
skipped=0
while IFS=$'\t' read -r ns chart; do
    [ -n "$ns" ] || continue
    job="helm-install-$chart"
    sa="helm-$chart"
    crb="helm-$ns-$chart"

    # Only clean up after the install Job completed. An in-flight Job needs the
    # identity it is running under.
    complete=$(kubectl -n "$ns" get job "$job" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
    completed_at=$(kubectl -n "$ns" get job "$job" -o jsonpath='{.status.completionTime}' 2>/dev/null || true)
    if [ "$complete" != "True" ] || [ -z "$completed_at" ]; then
        skipped=$((skipped + 1))
        continue
    fi
    # Do not race a replacement Job that the controller may have just created.
    completed_epoch=$(date -d "$completed_at" +%s 2>/dev/null || true)
    if [ -n "$completed_epoch" ] && [ "$completed_epoch" -gt "$(( $(date +%s) - 120 ))" ]; then
        skipped=$((skipped + 1))
        continue
    fi

    kubectl -n "$ns" delete serviceaccount "$sa" --ignore-not-found >/dev/null
    kubectl delete clusterrolebinding "$crb" --ignore-not-found >/dev/null
    echo "cleaned $ns/$chart (kept completed Job $job)"
    cleaned=$((cleaned + 1))
done < <(kubectl get helmcharts.helm.cattle.io -A -o json |
    jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv')

echo "cleanup-helm-installers: $cleaned cleaned, $skipped skipped (job not complete)"
