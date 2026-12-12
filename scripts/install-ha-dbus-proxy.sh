#!/bin/bash
# DESC: Install and start the filtered D-Bus proxy that Home Assistant uses for
# BlueZ. Run ON srv0 as root (or via sudo). The HA pod mounts only the filtered
# socket at /run/ha-dbus-proxy/bus; it no longer mounts the full system bus.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi

unit="/etc/systemd/system/xdg-dbus-proxy-ha.service"
src="$INFRA_ROOT/scripts/xdg-dbus-proxy-ha.service"

[ "$(id -u)" -eq 0 ] || { echo "Error: run as root (sudo bash $0)" >&2; exit 1; }
command -v xdg-dbus-proxy >/dev/null 2>&1 || {
    echo "Error: xdg-dbus-proxy is not installed (dnf install xdg-dbus-proxy)" >&2
    exit 1
}
[ -f "$src" ] || { echo "Error: $src not found" >&2; exit 1; }

install -m 0644 "$src" "$unit"
systemctl daemon-reload
systemctl enable --now xdg-dbus-proxy-ha.service
sleep 1
systemctl --no-pager --full status xdg-dbus-proxy-ha.service | sed -n '1,12p'
ls -l /run/ha-dbus-proxy/bus
