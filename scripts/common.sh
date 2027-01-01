#!/bin/bash
# scripts/common.sh — shared environment and small helpers for repo shell scripts.
[[ "${INFRA_LIB_LOADED:-}" = true ]] && return 0
INFRA_LIB_LOADED=true

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$_script_dir/.." >/dev/null 2>&1 && pwd)"
fi
export INFRA_ROOT

if [ -z "${INFRA_STATE_DIR:-}" ]; then
    if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then
        _state_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    else
        _state_home="$HOME"
    fi
    INFRA_STATE_DIR="${_state_home:-$HOME}/infra_state"
    unset _state_home
fi
export INFRA_STATE_DIR

[ -n "${STATE_ROOT:-}" ] || STATE_ROOT="$INFRA_STATE_DIR"
export STATE_ROOT
[ -n "${COMPOSE_STATE_DIR:-}" ] || export COMPOSE_STATE_DIR="$STATE_ROOT/compose_live_state"
[ -n "${K3S_STATE_DIR:-}" ] || export K3S_STATE_DIR="$STATE_ROOT/k3s_live_state"

get_node_ip() {
    local iface
    iface=$(ip -4 route show default | awk '{print $5; exit}')
    ip -4 addr show "$iface" | grep -oP 'inet \K[\d.]+'
}

wait_for_k3s_cluster() {
    local timeout_secs="${1:-150}" i
    for ((i = 0; i < timeout_secs; i += 5)); do
        kubectl get nodes >/dev/null 2>&1 && return 0
        sleep 5
    done
    echo "Error: Kubernetes API not reachable after ${timeout_secs}s." >&2
    return 1
}

set_my_uid() {
    if [ -z "${MY_UID:-}" ]; then
        if [ "$(id -u)" -eq 0 ]; then
            MY_UID="${SUDO_UID:-1000}"
        else
            MY_UID="$(id -u)"
        fi
        export MY_UID
    fi
}

require_target() {
    TARGET="${1:?usage: $(basename "$0") <target>}"
    export TARGET
    set_my_uid
}

# host_timezone — the host's IANA timezone name, falling back to UTC.
host_timezone() {
    local tz=""
    if command -v timedatectl >/dev/null 2>&1; then
        tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    fi
    if [ -z "$tz" ] && [ -L /etc/localtime ]; then
        tz="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's#.*/zoneinfo/##p')"
    fi
    if [ -z "$tz" ] && [ -r /etc/timezone ]; then
        tz="$(tr -d '[:space:]' </etc/timezone 2>/dev/null || true)"
    fi
    printf '%s\n' "${tz:-UTC}"
}

k3s_plan_version() {
    sed -n 's/^[[:space:]]*version:[[:space:]]*"\?\(v[0-9][^"[:space:]]*\)"\?.*/\1/p' \
        "$INFRA_ROOT/targets/srv0/chart/templates/base/cluster/system-upgrade.yaml" | head -1
}

# config_yaml <target> <yq-path> — read a value from config/<target>/values.yaml.
config_yaml() {
    yq -r "${2} // \"\"" "$INFRA_ROOT/config/$1/values.yaml" 2>/dev/null
}

# config_env <target> <KEY> — read one shell-compatible value from
# config/<target>/compose.env.
config_env() {
    local file="$INFRA_ROOT/config/$1/compose.env" key="$2"
    [ -f "$file" ] || return 1
    (
        set -a
        # shellcheck disable=SC1090
        . "$file" >/dev/null 2>&1
        printf '%s' "${!key-}"
    )
}
