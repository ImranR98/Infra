#!/bin/bash
# DESC: Install the preboot initramfs LUKS-unlock module (dracut-remote-luks-unlock).
# public-exposure: initramfs WireGuard client (pubexp-pre0) handshakes with the
# vps0 hub so dropbear can be reached over the tunnel; keys come from
# config/<hostname>/public-exposure/ and PUBLIC_EXPOSURE_HOST/PORT from
# config/<hostname>/compose.env. crypt-ssh: dropbear SSH on the LAN, ethernet only.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

module="${1:?usage: preboot.sh <public-exposure|crypt-ssh>}"
target="$(hostname)"
work_dir=/tmp/dracut-remote-luks-unlock

rm -rf "$work_dir"
repo_url="${PREBOOT_REPO:-https://github.com/ImranR98/dracut-remote-luks-unlock.git}"
clone_args=(--depth 1)
[ -n "${PREBOOT_REF:-}" ] && clone_args+=(--branch "$PREBOOT_REF")
git clone "${clone_args[@]}" "$repo_url" "$work_dir"

setup_args=(bash "$work_dir/setup.sh" --user "$(id -un)")

if [ "$module" = public-exposure ]; then
    # Retire the superseded preboot module if it is still installed.
    sudo rm -rf /usr/lib/dracut/modules.d/99frpc

    hub_host="$(config_env "$target" PUBLIC_EXPOSURE_HOST)"
    hub_port="$(config_env "$target" PUBLIC_EXPOSURE_PORT)"
    hub_port="${hub_port:-51822}"
    hub_ip=$(getent hosts "$hub_host" | awk '{print $1; exit}')

    keys_dir="$INFRA_ROOT/config/$target/public-exposure"
    conf="$work_dir/pubexp-pre0.wg"
    {
        echo "[Interface]"
        echo "PrivateKey = $(<"$keys_dir/pre0.key")"
        echo
        echo "[Peer]"
        echo "PublicKey = $(<"$keys_dir/server.pub")"
        echo "Endpoint = $hub_ip:$hub_port"
        echo "AllowedIPs = 10.99.0.1/32"
        echo "PersistentKeepalive = 25"
    } >"$conf"
    chmod 600 "$conf"

    setup_args+=(--pubexp-conf "$conf")
else
    sed -i 's/^dropbear_port="22"/dropbear_port="8887"/' "$work_dir/modules/99crypt-ssh/crypt-ssh.conf"
fi

sudo "${setup_args[@]}"
rm -rf "$work_dir"

echo "Preboot $module installed — on the next boot, LUKS unlock runs before root is mounted."
