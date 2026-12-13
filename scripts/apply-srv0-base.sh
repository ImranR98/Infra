#!/bin/bash
# DESC: Render srv0-base with Helm and apply it with kubectl. A direct Helm
# release stores every rendered Secret value in a release Secret in `base`;
# this path keeps Helm templating and dependency management without that
# Secret. Do not run `helm upgrade --install srv0-base` afterwards.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"
require_target srv0

chart="$INFRA_ROOT/targets/srv0/k3s-base"
config="$INFRA_ROOT/config/srv0/values.yaml"
[ -f "$config" ] || {
    echo "apply-srv0-base: missing $config (run scripts/init-config.sh srv0)" >&2
    exit 1
}
command -v helm >/dev/null 2>&1 || {
    echo "apply-srv0-base: helm not found" >&2
    exit 1
}
command -v kubectl >/dev/null 2>&1 || {
    echo "apply-srv0-base: kubectl not found" >&2
    exit 1
}

if ! kubectl get nodes >/dev/null 2>&1; then
    echo "apply-srv0-base: cannot reach the cluster (run scripts/kubeconfig-unlock.sh)" >&2
    exit 1
fi

echo "apply-srv0-base: building chart dependencies" >&2
helm dependency build "$chart" >/dev/null

# The rendered output carries the same Secret values as the chart values;
# keep it private and remove it on exit.
rendered="$(umask 077; mktemp "${TMPDIR:-/tmp}/srv0-base.XXXXXX.yaml")"
nonpvc="$(umask 077; mktemp "${TMPDIR:-/tmp}/srv0-base-nonpvc.XXXXXX.yaml")"
pvcs="$(umask 077; mktemp "${TMPDIR:-/tmp}/srv0-base-pvc.XXXXXX.yaml")"
trap 'rm -f "$rendered" "$nonpvc" "$pvcs"' EXIT

helm template srv0-base "$chart" -n base \
    -f "$chart/values.yaml" -f "$config" \
    --include-crds >"$rendered"

# Bound PVCs reject a server-side apply that omits spec.volumeName. Split the
# manifest textually (yq would rewrite the HelmChart valuesContent block
# scalars) and only create PVCs that do not exist yet.
awk -v nonpvc="$nonpvc" -v pvcs="$pvcs" '
    function flush() {
        if (doc == "") return
        if (doc ~ /(^|\n)kind: PersistentVolumeClaim(\n|$)/) {
            print "---" >> pvcs
            printf "%s", doc >> pvcs
        } else {
            print "---" >> nonpvc
            printf "%s", doc >> nonpvc
        }
        doc = ""
    }
    /^---[[:space:]]*$/ { flush(); next }
    { doc = doc $0 "\n" }
    END { flush() }
' "$rendered"

kubectl apply --server-side --force-conflicts --field-manager=srv0-base -f "$nonpvc"

while IFS=$'\t' read -r ns name; do
    [ -n "$ns" ] || continue
    if kubectl -n "$ns" get pvc "$name" >/dev/null 2>&1; then
        echo "apply-srv0-base: keeping existing PVC $ns/$name" >&2
    else
        yq -N "select(.kind == \"PersistentVolumeClaim\" and .metadata.namespace == \"$ns\" and .metadata.name == \"$name\")" "$pvcs" |
            kubectl create -f -
    fi
done < <(yq -N -o=json 'select(.kind == "PersistentVolumeClaim") |
    [.metadata.namespace, .metadata.name]' "$pvcs" | jq -r '@tsv')

# The direct Helm release metadata is the reason for this wrapper. Remove it
# only after the apply succeeds; the k3s HelmChart releases in other namespaces
# keep their own release Secrets.
if kubectl -n base get secret -l owner=helm,name=srv0-base -o json 2>/dev/null |
    jq -e '.items | length > 0' >/dev/null 2>&1; then
    kubectl -n base get secret -l owner=helm,name=srv0-base -o json |
        jq -r '.items[].metadata.name' |
        xargs -r kubectl -n base delete secret
    echo "apply-srv0-base: removed the legacy srv0-base Helm release Secret" >&2
fi

echo "apply-srv0-base: OK (rendered by Helm, applied by kubectl)" >&2
