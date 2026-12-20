#!/bin/bash
# DESC: Initialise a target's gitignored config tree from config_template and
# optionally set srv0 platform.uid. Existing files are never overwritten.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

target="${1:?usage: $(basename "$0") <target> [--detect]}"
config_dir="$INFRA_ROOT/config/$target"
template="$INFRA_ROOT/targets/$target/config_template"

mkdir -p "$config_dir"
[ -d "$template" ] && cp -an "$template/." "$config_dir/" 2>/dev/null || true

if [ "${2:-}" = "--detect" ]; then
    yq -i ".platform.uid = $(id -u)" "$config_dir/values.yaml"
fi

echo "==> Config initialised at $config_dir"
