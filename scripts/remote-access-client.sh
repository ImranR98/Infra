#!/bin/bash
# DESC: Fetch a generated AmneziaWG client profile from the
# remote-access-amneziawg pod's PVC. Run with an unlocked kubeconfig.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

client="${1:?usage: remote-access-client.sh <client> [out-file|--stdout]}"
out="${2:-$INFRA_ROOT/config/$(hostname)/remote-access/$client.conf}"
namespace="${PLATFORM_NAMESPACE:-platform}"

conf="$(kubectl -n "$namespace" exec -c amneziawg deploy/remote-access-amneziawg -- cat "/wg/$client.conf")"

if [ "$out" = "--stdout" ]; then
    printf '%s\n' "$conf"
else
    mkdir -p "$(dirname "$out")"
    (umask 077; printf '%s\n' "$conf" >"$out")
    echo "wrote $out"
fi
