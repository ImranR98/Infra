#!/bin/bash
# DESC: Prepare this machine for an Infra target checkout: verify host
# prerequisites, install/update pinned Helm, create runtime state dirs,
# machine-fact .env/bind dirs, and the target's systemd Compose unit.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
set_my_uid

SU="sudo"
HELM_VERSION="3.22.2"

usage() {
    echo "Usage: $(basename "$0")"
    echo
    echo "Machine-local (no target): verifies host prerequisites, installs Helm,"
    echo "prepares repo state/compose facts for this hostname's target, and"
    echo "installs infra-compose.service for Compose targets."
    echo
    echo "Host prerequisites (install manually or with a device setup repo):"
    echo "  Docker Engine + Compose v2, git, curl, jq, yq, python3, openssl,"
    echo "  rsync, acl (setfacl), and target-specific NFS/WireGuard packages."
    exit "${1:-1}"
}

case "${1:-}" in
    -h | --help) usage 0 ;;
    "") ;;
    *) echo "Error: unexpected argument '$1'" >&2; usage 2 ;;
esac
[ $# -le 1 ] || { echo "Error: unexpected arguments: $*" >&2; usage 2; }

echo "==> Verifying host prerequisites"
missing=0
for tool in docker git curl jq yq python3 openssl rsync setfacl; do
    if command -v "$tool" >/dev/null 2>&1; then
        echo "  [OK] $tool"
        continue
    fi
    echo "  [MISSING] $tool"
    missing=1
done
if command -v docker >/dev/null 2>&1; then
    if $SU docker compose version >/dev/null 2>&1; then
        echo "  [OK] docker compose"
    else
        echo "  [MISSING] docker compose plugin"
        missing=1
    fi
fi
if [ "$missing" = 1 ]; then
    echo "Error: install the missing host prerequisites first (see docs/reference/operations.md#first-boot)." >&2
    exit 1
fi

# ---- Pinned Helm -------------------------------------------------------------
# Manage the helm that is first in PATH when it is a regular file we can write
# (a user-local install can shadow /usr/local/bin); otherwise manage the
# system-wide copy.
helm_dest=/usr/local/bin/helm
helm_active="$(command -v helm 2>/dev/null || true)"
if [ -n "$helm_active" ] && [ "$helm_active" != "$helm_dest" ] &&
    [ -f "$helm_active" ] && [ ! -L "$helm_active" ] &&
    [ -w "$(dirname "$helm_active")" ]; then
    helm_dest="$helm_active"
fi

helm_version_of() {
    [ -x "$1" ] || return 0
    "$1" version --short 2>/dev/null |
        sed -n 's/^v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -1 || true
}

installed_helm="$(helm_version_of "$helm_dest")"
if [ "$installed_helm" != "$HELM_VERSION" ]; then
    if [ -n "$installed_helm" ]; then
        echo "==> Upgrading helm v$installed_helm -> v$HELM_VERSION"
    else
        echo "==> Installing helm v$HELM_VERSION"
    fi
    case "$(uname -m)" in
        aarch64) arch=arm64 ;;
        *) arch=amd64 ;;
    esac
    helm_tgz="helm-v${HELM_VERSION}-linux-${arch}.tar.gz"
    curl -fsSL "https://get.helm.sh/${helm_tgz}" -o /tmp/helm.tar.gz
    expected=$(curl -fsSL "https://get.helm.sh/${helm_tgz}.sha256sum" | awk '{print $1}')
    actual=$(sha256sum /tmp/helm.tar.gz | awk '{print $1}')
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
        echo "Error: helm tarball checksum verification failed" >&2
        rm -f /tmp/helm.tar.gz
        exit 1
    fi
    tar -xzf /tmp/helm.tar.gz -C /tmp
    if [ -w "$(dirname "$helm_dest")" ]; then
        install -m 0755 "/tmp/linux-${arch}/helm" "$helm_dest"
    else
        $SU install -m 0755 "/tmp/linux-${arch}/helm" "$helm_dest"
    fi
    rm -rf /tmp/helm.tar.gz "/tmp/linux-${arch}"
fi

# ---- Local compose target prep (hostname-matched target only) ---------------
local_target="$(hostname)"
target_dir="$INFRA_ROOT/targets/$local_target"

if [ -d "$target_dir/compose" ] && [ -f "$target_dir/compose/compose.yaml" ]; then
    compose_files=(-f "$target_dir/compose/compose.yaml")
    [ -f "$target_dir/compose/compose.private.yaml" ] &&
        compose_files+=(-f "$target_dir/compose/compose.private.yaml")

    env_args=()
    ensure_machine_env "$local_target"
    echo "==> Wrote machine-fact env: $target_dir/compose/.env"

    echo "==> Ensuring runtime state dirs"
    mkdir -p "$INFRA_STATE_DIR"
    mkdir -p "$STATE_ROOT/compose_live_state" "$STATE_ROOT/k3s_live_state" "$STATE_ROOT/k3s_live_state/app-data"
    # The private overlay can carry secrets; keep it owner-only.
    if [ -f "$target_dir/compose/compose.private.yaml" ]; then
        $SU chmod 600 "$target_dir/compose/compose.private.yaml"
    fi
    env_args+=(--env-file "$target_dir/compose/.env")
    # Deployment config env comes before machine facts (facts win collisions).
    [ -f "$INFRA_ROOT/config/$local_target/compose.env" ] &&
        env_args=(--env-file "$INFRA_ROOT/config/$local_target/compose.env" "${env_args[@]}")

    echo "==> Resolving compose host bind dirs"
    # Host bind dirs come from `docker compose config` itself (the interpolated,
    # resolved output) — the compose file is the single source of truth. Docker
    # would create missing dirs as root; creating them here keeps them writable
    # by containers running as $MY_UID.
    bind_dirs=$(
        $SU docker compose -p "$local_target" "${compose_files[@]}" "${env_args[@]}" \
            config --format yaml 2>/dev/null |
            yq -r '.services[] | select(.volumes) | .volumes[] | (.source? // .) | split(":") | .[0]' |
            grep -F "$STATE_ROOT/" || true
    )
    sort -u <<<"$bind_dirs" | while read -r d; do
        [ -n "$d" ] || continue
        # A dot in the final path component means a file bind — create its parent.
        [[ "${d##*/}" == *.* ]] && d="${d%/*}"
        $SU mkdir -p "$d"
        $SU chown "${MY_UID}:${MY_UID}" "$d"
    done

    # Secret files the compose stack mounts from config/ must be readable by
    # containers running as $MY_UID (they are 0600 on the host).
    sed -n 's/^[[:space:]]*-[[:space:]]*\(\.\.\/\.\.\/\.\.\/config\/[A-Za-z0-9_.\/-]*\).*/\1/p' "$target_dir/compose/compose.yaml" |
        while read -r src; do
            [ -n "$src" ] || continue
            [ -f "$target_dir/compose/$src" ] && $SU chown "${MY_UID}:${MY_UID}" "$target_dir/compose/$src"
        done

    if grep -q 'traefik/acme' "$target_dir/compose/compose.yaml"; then
        acme_dir="$COMPOSE_STATE_DIR/traefik/acme"
        $SU mkdir -p "$acme_dir"
        if [ ! -f "$acme_dir/acme.json" ]; then
            $SU bash -c "printf '{}' > '$acme_dir/acme.json'"
            $SU chown "${MY_UID}:${MY_UID}" "$acme_dir/acme.json"
            $SU chmod 600 "$acme_dir/acme.json"
            echo "==> Seeded $acme_dir/acme.json"
        fi
    fi

    # Compose targets get an independent systemd service for the Infra stack.
    if [ "$local_target" != "srv0" ]; then
        compose_bin="$(command -v docker)"
        unit_compose=("$compose_bin" compose -p "$local_target")
        if [ -f "$INFRA_ROOT/config/$local_target/compose.env" ]; then
            unit_compose+=(--env-file "config/$local_target/compose.env")
        fi
        unit_compose+=(-f "targets/$local_target/compose/compose.yaml")
        if [ -f "$target_dir/compose/compose.private.yaml" ]; then
            unit_compose+=(-f "targets/$local_target/compose/compose.private.yaml")
        fi
        unit_compose+=(--env-file "targets/$local_target/compose/.env")

        unit_tmp="$(mktemp)"
        cat >"$unit_tmp" <<EOF
[Unit]
Description=Infra Compose stack ($local_target)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=$INFRA_ROOT
ExecStart=${unit_compose[*]} up -d --remove-orphans
ExecStop=${unit_compose[*]} down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
        $SU install -m 0644 "$unit_tmp" /etc/systemd/system/infra-compose.service
        rm -f "$unit_tmp"
        $SU systemctl daemon-reload
        $SU systemctl enable infra-compose.service >/dev/null
        echo "==> Installed and enabled infra-compose.service"
    fi
fi

if ! command -v npx >/dev/null 2>&1; then
    echo "Note: npx not found; install Node.js if you run scripts/renovate.sh locally."
fi

echo "==> Prerequisites ready (helm v$HELM_VERSION)"
