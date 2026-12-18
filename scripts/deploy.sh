#!/bin/bash
# DESC: Local push deployment for srv0 through Helmfile. Requires a clean
# committed checkout, an unlocked kubeconfig, Helmfile and kubectl on PATH.
# Usage: deploy.sh [diff|apply]
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() {
    echo "Usage: $(basename "$0") [diff|apply]"
    echo
    echo "  diff   validate and render the Helmfile diff against srv0 (default)"
    echo "  apply  require a clean tree, apply Helmfile, then run srv0 health checks"
    exit "${1:-1}"
}

action="${1:-diff}"
case "$action" in
    -h | --help) usage 0 ;;
    diff | apply) ;;
    *) usage 2 ;;
esac

for tool in helm helmfile kubectl git; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "Error: $tool not found on PATH" >&2
        exit 1
    }
done
if ! helm plugin list 2>/dev/null | grep -q '^diff[[:space:]]'; then
    echo "Error: Helm diff plugin is required (helm plugin install https://github.com/databus23/helm-diff)" >&2
    exit 1
fi

if [ -n "$(git -C "$INFRA_ROOT" status --porcelain)" ]; then
    echo "Error: the working tree is not clean; commit or stash changes before deploying." >&2
    exit 1
fi

export DEPLOY_GIT_SHA
DEPLOY_GIT_SHA="$(git -C "$INFRA_ROOT" rev-parse HEAD)"

cd "$INFRA_ROOT"
bash scripts/validate.sh srv0

if [ "$action" = diff ]; then
    exec helmfile diff --skip-diff-on-install --skip-diff-validation-on-install --suppress-secrets
fi

helmfile apply --skip-diff-on-install --skip-diff-validation-on-install --suppress-secrets
bash scripts/verify-srv0.sh
