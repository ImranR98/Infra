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
    local f
    command -v docker >/dev/null 2>&1 || return 0
    docker compose version >/dev/null 2>&1 || return 0
    # A target's real compose env only exists on that machine (config/ is
    # gitignored). Do not try to render with placeholders or missing vars.
    if [ -d "$target_dir/config_template" ] &&
        [ ! -f "$INFRA_ROOT/config/$TARGET/compose.env" ]; then
        return 0
    fi

    [ -f "$INFRA_ROOT/config/$TARGET/compose.env" ] &&
        args+=(--env-file "$INFRA_ROOT/config/$TARGET/compose.env")
    for f in "$target_dir"/compose/compose.yaml "$target_dir"/compose/compose.private.yaml; do
        [ -f "$f" ] && args+=(-f "$f")
    done
    # The machine-fact .env is generated on the target by prereqs.sh.
    if [ ! -f "$target_dir/compose/.env" ]; then
        return 0
    fi
    args+=(--env-file "$target_dir/compose/.env")

    if ! docker compose "${args[@]}" config --quiet; then
        _err "ERROR: docker compose config failed for $TARGET"
        return 1
    fi
}
