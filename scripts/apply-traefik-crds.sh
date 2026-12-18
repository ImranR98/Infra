#!/bin/bash
# DESC: Apply the Traefik CRDs for the exact Traefik chart version pinned by the
# srv0-base HelmChart CR. The upstream chart ships its CRDs under crds/, which
# Helm installs on first install but never upgrades. Run this before deploying a
# Traefik chart bump (and on first install); it renders the pinned upstream
# chart and applies only its CustomResourceDefinitions server-side.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() {
    echo "Usage: $(basename "$0")" >&2
    echo "Re-renders and applies the Traefik CRDs for the pinned chart version." >&2
    exit "${1:-1}"
}
case "${1:-}" in
    -h | --help) usage 0 ;;
    "") ;;
    *) echo "Error: unexpected argument '$1'" >&2; usage 2 ;;
esac
[ $# -le 1 ] || { echo "Error: unexpected arguments: $*" >&2; usage 2; }

base_chart="$INFRA_ROOT/targets/srv0/k3s-base"
values="$base_chart/values.yaml"
config="$INFRA_ROOT/config/srv0/values.yaml"

command -v helm >/dev/null 2>&1 || { echo "Error: helm not found" >&2; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl not found" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq not found" >&2; exit 1; }
[ -f "$values" ] || { echo "Error: $values not found" >&2; exit 1; }
[ -f "$config" ] || { echo "Error: $config not found — fill config/srv0/values.yaml" >&2; exit 1; }

# The base chart depends on the local k3s-common library; Helm needs it built
# before it can render the HelmChart CR. This is offline and a no-op after the
# first run.
if ! compgen -G "$base_chart/charts/*.tgz" >/dev/null 2>&1; then
    helm dependency build "$base_chart" >/dev/null
fi

tmp="$(umask 077; mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

helm template srv0-base "$base_chart" -n base \
    -f "$values" -f "$config" \
    --show-only templates/traefik.yaml >"$tmp/chart.yaml"

version=$(yq -r 'select(.kind == "HelmChart" and .metadata.name == "traefik") | .spec.version' "$tmp/chart.yaml")
case "$version" in
    "" | null)
        echo "Error: could not resolve the pinned Traefik chart version from $base_chart/templates/traefik.yaml" >&2
        exit 1
        ;;
esac

echo "==> Rendering Traefik $version CRDs"
helm template traefik traefik \
    --repo https://traefik.github.io/charts \
    --version "$version" \
    -n edge --include-crds >"$tmp/upstream.yaml"

yq 'select(.kind == "CustomResourceDefinition")' "$tmp/upstream.yaml" >"$tmp/crds.yaml"
count=$(yq -N 'select(.kind == "CustomResourceDefinition") | .metadata.name' "$tmp/crds.yaml" | awk 'NF' | wc -l)
if [ "$count" -eq 0 ]; then
    echo "Error: the Traefik $version chart rendered no CustomResourceDefinitions" >&2
    exit 1
fi

echo "==> Applying $count Traefik CRDs (server-side)"
kubectl apply --server-side --force-conflicts -f "$tmp/crds.yaml"
