#!/bin/bash
# DESC: Apply the Prometheus Operator and Alloy Operator CRDs for the exact
# chart versions pinned by the srv0 chart HelmChart CRs. Run before first
# install or an observability chart bump that changes CRDs.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

prom_version="$(awk '/^  name: kube-prometheus-stack$/{f=1} f && /^  version:/{print $2; exit}' \
    "$INFRA_ROOT/targets/srv0/chart/templates/base/observability/kube-prometheus-stack.yaml")"
k8s_monitoring_version="$(awk '/^  name: k8s-monitoring$/{f=1} f && /^  version:/{print $2; exit}' \
    "$INFRA_ROOT/targets/srv0/chart/templates/base/observability/k8s-monitoring.yaml")"

echo "==> Applying Prometheus Operator CRDs (kube-prometheus-stack $prom_version)"
helm show crds kube-prometheus-stack \
    --repo https://prometheus-community.github.io/helm-charts \
    --version "$prom_version" |
    kubectl apply --server-side --force-conflicts -f -

echo "==> Applying Alloy Operator CRDs (k8s-monitoring $k8s_monitoring_version)"
helm show crds k8s-monitoring \
    --repo https://grafana.github.io/helm-charts \
    --version "$k8s_monitoring_version" |
    kubectl apply --server-side --force-conflicts -f -
