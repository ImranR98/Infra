#!/bin/bash
# DESC: Apply the Prometheus Operator CRDs for the exact kube-prometheus-stack
# chart version pinned by the srv0 chart HelmChart CR. Run before first install
# or an observability chart bump that changes CRDs.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

prom_version="$(awk '/^  name: kube-prometheus-stack$/{f=1} f && /^  version:/{print $2; exit}' \
    "$INFRA_ROOT/targets/srv0/chart/templates/base/observability/kube-prometheus-stack.yaml")"

echo "==> Applying Prometheus Operator CRDs (kube-prometheus-stack $prom_version)"
helm show crds kube-prometheus-stack \
    --repo https://prometheus-community.github.io/helm-charts \
    --version "$prom_version" |
    kubectl apply --server-side --force-conflicts -f -
