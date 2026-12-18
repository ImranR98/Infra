#!/bin/bash
# DESC: Fetch a generated AmneziaWG client profile from the
# remote-access-amneziawg pod's PVC. Run ON any machine with an unlocked
# kubeconfig (scripts/kubeconfig-unlock.sh). The profile is written to
# config/$(hostname)/remote-access/<client>.conf (0600) by default; --stdout
# prints it.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() {
    echo "Usage: $(basename "$0") <client> [out-file | --stdout]"
    echo
    echo "Fetches /wg/<client>.conf from deploy/remote-access-amneziawg"
    echo "(namespace: PLATFORM_NAMESPACE, default platform) and writes"
    echo "config/$(hostname)/remote-access/<client>.conf (0600) by default."
    echo "Requires an unlocked kubeconfig (scripts/kubeconfig-unlock.sh)."
    exit "${1:-1}"
}

client="${1:-}"
out="${2:-$INFRA_ROOT/config/$(hostname)/remote-access/$client.conf}"
case "$client" in
    -h|--help) usage 0 ;;
    "") usage 1 ;;
esac

namespace="${PLATFORM_NAMESPACE:-platform}"
conf="$(kubectl -n "$namespace" exec -c amneziawg deploy/remote-access-amneziawg -- cat "/wg/$client.conf" 2>/dev/null)" || {
    echo "Error: no profile /wg/$client.conf in $namespace/remote-access-amneziawg (unlocked kubeconfig? client name? namespace?)" >&2
    exit 1
}
grep -q '^\[Interface\]' <<<"$conf" || {
    echo "Error: fetched profile for '$client' looks invalid" >&2
    exit 1
}

case "$out" in
    --stdout)
        printf '%s\n' "$conf"
        ;;
    *)
        mkdir -p "$(dirname "$out")"
        (umask 077; printf '%s\n' "$conf" >"$out")
        echo "wrote $out"
        ;;
esac
