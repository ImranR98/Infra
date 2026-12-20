#!/bin/bash
# DESC: Apply the Traefik CRDs for the exact Traefik chart version pinned by the
# srv0 chart HelmChart CR. Run before a Traefik chart bump or first install.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

version="$(yq -r 'select(.kind == "HelmChart" and .metadata.name == "traefik") | .spec.version' \
    "$INFRA_ROOT/targets/srv0/chart/templates/base/network/traefik.yaml")"

echo "==> Applying Traefik $version CRDs (server-side)"
helm show crds traefik \
    --repo https://traefik.github.io/charts \
    --version "$version" |
    kubectl apply --server-side --force-conflicts -f -
