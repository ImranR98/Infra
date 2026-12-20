#!/bin/bash
# DESC: Validate one target. Config templates must have a filled counterpart in
# config/<target>/ with no placeholders and complete keys; the k3s chart is linted
# and rendered with the real values; the rendered manifests get the PSA and app
# pod-security gates. Image refs,
# Helm chart repos, compose mounts and shell/YAML style are checked with the
# standard repo tools. Schema validation uses kubeconform when installed (CI);
# the host does not need it.
set -euo pipefail

script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=scripts/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/lib/validate/config.sh
source "$script_dir/lib/validate/config.sh"
# shellcheck source=scripts/lib/validate/compose.sh
source "$script_dir/lib/validate/compose.sh"
# shellcheck source=scripts/lib/validate/helm.sh
source "$script_dir/lib/validate/helm.sh"
# shellcheck source=scripts/lib/validate/lint.sh
source "$script_dir/lib/validate/lint.sh"

usage() {
    echo "Usage: $(basename "$0") <target>"
    echo
    echo "Checks:"
    echo "  - config/<target>/ mirrors config_template/ with no placeholders and complete keys"
    echo "  - config/chart values ownership and D4TA ingress contract"
    echo "  - compose config renders and config/ mounts exist"
    echo "  - helm lint + template for the srv0 chart"
    echo "  - PSA labels, app pod security, resource tiers, NO_PROXY coverage and Helm chart allowlist"
    echo "  - image policy, shellcheck, yamllint and doc links"
    echo "  - kubeconform schema validation when the binary is installed (CI)"
    exit "${1:-1}"
}

_err() { echo "validate: $*" >&2; }

case "${1:-}" in
    -h | --help) usage 0 ;;
esac
[ $# -ge 1 ] || usage
require_target "$1"
target_dir="$INFRA_ROOT/targets/$TARGET"
template_dir="$target_dir/config_template"
config_dir="$INFRA_ROOT/config/$TARGET"
ok=1

# Image policy is repo-wide, not target-specific.
bash "$INFRA_ROOT/scripts/check-images.sh" || ok=0

if [ -d "$template_dir" ] && [ -d "$config_dir" ]; then
    check_config_files "$template_dir" "$config_dir" || ok=0
elif [ -d "$template_dir" ]; then
    echo "validate: config/$TARGET not present — skipping secret config checks (template only)" >&2
fi

check_global_config || ok=0

if [ -d "$target_dir/chart" ]; then
    check_values_ownership "$target_dir" || ok=0
    check_d4ta_images || ok=0
    check_helm "$target_dir" || ok=0
    check_chart_repos "$target_dir" || ok=0
    check_resource_tiers "$target_dir" || ok=0
fi

if [ -d "$target_dir/compose" ]; then
    check_compose_mounts "$target_dir" || ok=0
    check_compose_config "$target_dir" || ok=0
fi

check_shell_yaml || ok=0
check_doc_links || ok=0

if [ "$ok" = 1 ]; then
    echo "validate: OK ($TARGET)"
    exit 0
fi
exit 1
