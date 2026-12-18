#!/bin/bash
# DESC: Bootstrap the latest ansible-core and repo collections on this host.
# Run locally once before the first Ansible playbook: Ansible cannot install
# itself. Supports Debian/Ubuntu (apt-get) and Fedora (dnf).
set -euo pipefail

INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
VENV_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/infra-ansible"
BIN_DIR="/usr/local/bin"

usage() {
    echo "Usage: $(basename "$0")"
    echo
    echo "Install latest ansible-core in a user venv, symlink the CLI tools into"
    echo "$BIN_DIR, and install ansible/requirements.yml collections."
    exit "${1:-1}"
}

case "${1:-}" in
    -h | --help) usage 0 ;;
    "") ;;
    *) usage 2 ;;
esac
[ $# -le 1 ] || usage 2

SU=()
if [ "$(id -u)" -ne 0 ]; then
    SU=(sudo)
fi

if command -v python3 >/dev/null 2>&1 &&
    python3 -c 'import ensurepip, venv' >/dev/null 2>&1; then
    echo "==> Python 3 venv support already present"
else
    if command -v apt-get >/dev/null 2>&1; then
        echo "==> Installing Python prerequisites with apt-get"
        "${SU[@]}" apt-get update
        "${SU[@]}" apt-get install -y python3 python3-venv ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        echo "==> Installing Python prerequisites with dnf"
        "${SU[@]}" dnf install -y python3 ca-certificates
    else
        echo "Error: unsupported distribution (expected apt-get or dnf)" >&2
        exit 1
    fi
fi

echo "==> Installing latest ansible-core into $VENV_DIR"
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install --upgrade ansible-core

echo "==> Linking Ansible CLI tools into $BIN_DIR"
"${SU[@]}" mkdir -p "$BIN_DIR"
for cmd in ansible ansible-playbook ansible-galaxy; do
    "${SU[@]}" ln -sfn "$VENV_DIR/bin/$cmd" "$BIN_DIR/$cmd"
done

echo "==> Installing Ansible collections"
"$VENV_DIR/bin/ansible-galaxy" collection install -r "$INFRA_ROOT/ansible/requirements.yml"

echo "==> Verifying"
"$VENV_DIR/bin/ansible-playbook" --version | head -1
resolved="$(command -v ansible-playbook || true)"
if [ "$resolved" != "$BIN_DIR/ansible-playbook" ]; then
    echo "Note: ansible-playbook resolves to ${resolved:-nothing}; put $BIN_DIR before other Ansible installs on PATH." >&2
fi
