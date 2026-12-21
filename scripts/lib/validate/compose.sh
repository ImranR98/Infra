#!/bin/bash
# Validation module: Compose mount and render checks.


check_compose_mounts() {
    local target_dir="$1"
    local ok=1 f src
    # config/ is gitignored and only present on the target. Skip the mount
    # existence check elsewhere; the compose render below is skipped too.
    [ -d "$INFRA_ROOT/config/$TARGET" ] || return 0
    for f in "$target_dir"/compose/compose*.yaml; do
        [ -f "$f" ] || continue
        while read -r src; do
            [ -f "$target_dir/compose/$src" ] || {
                _err "ERROR: compose mount points at a missing file: $src"
                ok=0
            }
        done < <(sed -n 's/^[[:space:]]*-[[:space:]]*\(\.\.\/\.\.\/\.\.\/config\/[A-Za-z0-9_.\/-]*\).*/\1/p' "$f")
    done
    [ "$ok" = 1 ]
}

check_compose_config() {
    local target_dir="$1"
    local -a args=()
    local f config_env_file env_file tmp_env="" out
    command -v docker >/dev/null 2>&1 || return 0
    docker compose version >/dev/null 2>&1 || return 0
    [ -d "$target_dir/compose" ] || return 0

    # Use the real gitignored env on the target; elsewhere (CI) fall back to
    # the template so interpolation/config syntax is still checked.
    if [ -f "$INFRA_ROOT/config/$TARGET/compose.env" ]; then
        config_env_file="$INFRA_ROOT/config/$TARGET/compose.env"
    elif [ -f "$target_dir/config_template/compose.env" ]; then
        config_env_file="$target_dir/config_template/compose.env"
    fi
    if [ -n "${config_env_file:-}" ]; then
        args+=(--env-file "$config_env_file")
    fi

    for f in "$target_dir"/compose/compose.yaml "$target_dir"/compose/compose.private.yaml; do
        if [ -f "$f" ]; then args+=(-f "$f"); fi
    done

    # Machine facts are generated on the target by prereqs.sh. Synthesize them
    # when absent so rendering is exercised in CI too.
    if [ -f "$target_dir/compose/.env" ]; then
        env_file="$target_dir/compose/.env"
    else
        tmp_env="$(mktemp)"
        cat >"$tmp_env" <<EOF
MY_UID=$(id -u)
DOCKER_GID=$(getent group docker 2>/dev/null | cut -d: -f3 || echo 999)
MY_USERNAME=compose-validate
INFRA_STATE_DIR=/tmp/infra-compose-validate/state
STATE_ROOT=/tmp/infra-compose-validate/state
COMPOSE_STATE_DIR=/tmp/infra-compose-validate/state/compose_live_state
K3S_STATE_DIR=/tmp/infra-compose-validate/state/k3s_live_state
TARGET=$TARGET
EOF
        env_file="$tmp_env"
    fi
    args+=(--env-file "$env_file")

    if ! out=$(docker compose "${args[@]}" config --quiet 2>&1); then
        _err "ERROR: docker compose config failed for $TARGET:"
        printf '%s\n' "$out" >&2
        if [ -n "$tmp_env" ]; then rm -f "$tmp_env"; fi
        return 1
    fi
    if [ -n "$tmp_env" ]; then rm -f "$tmp_env"; fi
    return 0
}
