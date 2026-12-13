#!/bin/bash
# DESC: Install the official Rancher system-upgrade-controller release
# manifests. The official Helm chart ships no Plan CRD and binds the controller
# to cluster-admin; the release manifests include the CRD and upstream's
# least-privilege RBAC, so apply those instead of vendoring or using a
# third-party chart. The version, manifest checksums and controller image
# digest are pinned below.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"
require_target srv0

# Renovate tracks SUC_VERSION and SUC_IMAGE_DIGEST. When it bumps them, update
# the two manifest SHA256 pins from the release assets.
SUC_VERSION="v0.21.1"
SUC_CRD_SHA256="1393ba034e7691273fc519b721a7f72a0cdbef8c7b051c9e408be96090b8478d"
SUC_CONTROLLER_SHA256="5b46172058b198f8297c9966aacdcd9da2604f740254f0beae74e61b1ad84eac"
SUC_IMAGE_DIGEST="sha256:14636476f2801b9b6556dd4942f3e2371e8ac9e2b33986d5a59b742bc35f5152"

for tool in curl sha256sum kubectl; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "apply-system-upgrade-controller: $tool not found" >&2
        exit 1
    }
done
if ! kubectl get nodes >/dev/null 2>&1; then
    echo "apply-system-upgrade-controller: cannot reach the cluster (run scripts/kubeconfig-unlock.sh)" >&2
    exit 1
fi

base_url="https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}"
tmpdir="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/suc.XXXXXX")"
trap 'rm -rf "$tmpdir"' EXIT

echo "apply-system-upgrade-controller: fetching ${SUC_VERSION} manifests" >&2
curl -fsSL "${base_url}/crd.yaml" -o "$tmpdir/crd.yaml"
curl -fsSL "${base_url}/system-upgrade-controller.yaml" -o "$tmpdir/controller.yaml"

echo "${SUC_CRD_SHA256}  ${tmpdir}/crd.yaml" | sha256sum -c - >/dev/null
echo "${SUC_CONTROLLER_SHA256}  ${tmpdir}/controller.yaml" | sha256sum -c - >/dev/null

kubectl apply --server-side --force-conflicts -f "$tmpdir/crd.yaml"
kubectl apply --server-side --force-conflicts -f "$tmpdir/controller.yaml"

# The official namespace only sets enforce=privileged; keep the audit/warn
# surface consistent with the rest of the system namespaces.
kubectl label namespace system-upgrade \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=restricted \
    pod-security.kubernetes.io/warn=restricted \
    --overwrite >/dev/null

# The release manifest is tag-only. Pin the controller image by digest.
kubectl -n system-upgrade set image deployment/system-upgrade-controller \
    system-upgrade-controller="rancher/system-upgrade-controller@${SUC_IMAGE_DIGEST}" >/dev/null
kubectl -n system-upgrade rollout status deployment/system-upgrade-controller --timeout=180s

# One-time cleanup for the retired third-party chart. This is a no-op on a
# fresh install. The HelmChart CR itself is removed by the migration before
# this script runs; deleting its completed install Job here would otherwise
# make the k3s helm-controller recreate the Job/SA/CRB trio.
kubectl -n system-upgrade delete configmap \
    system-upgrade-controller-env chart-content-system-upgrade-controller \
    --ignore-not-found >/dev/null
kubectl -n system-upgrade get secret -l owner=helm,name=system-upgrade-controller -o json 2>/dev/null |
    jq -r '.items[].metadata.name' |
    xargs -r kubectl -n system-upgrade delete secret >/dev/null
kubectl -n system-upgrade delete job helm-install-system-upgrade-controller --ignore-not-found >/dev/null
kubectl -n system-upgrade delete pod -l job-name=helm-install-system-upgrade-controller --ignore-not-found >/dev/null
kubectl -n system-upgrade delete sa helm-system-upgrade-controller --ignore-not-found >/dev/null
kubectl delete clusterrolebinding \
    helm-system-upgrade-system-upgrade-controller \
    system-upgrade-controller system-upgrade-controller-drainer \
    --ignore-not-found >/dev/null
kubectl -n system-upgrade delete rolebinding system-upgrade-controller --ignore-not-found >/dev/null

echo "apply-system-upgrade-controller: OK (${SUC_VERSION})" >&2
