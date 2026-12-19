#!/bin/bash
# DESC: Install vps0 host hardening: fail2ban for sshd, explicit OpenSSH policy,
# and remove the unused ubuntu NOPASSWD sudo grant. Run ON vps0 as root.
set -euo pipefail
SU="sudo"

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"
require_target_host vps0

usage() {
    echo "Usage: $(basename "$0")"
    echo
    echo "Installs fail2ban sshd jail, 99-hardening.conf, disables X11/TCP forwarding,"
    echo "removes ubuntu NOPASSWD, and reloads sshd. Idempotent; keeps the current"
    echo "session alive. Run from a second SSH session."
    exit 1
}

[ $# -ge 1 ] && { [ "$1" = "-h" ] || [ "$1" = "--help" ]; } && usage
[ $# -gt 0 ] && usage

src_dir="$INFRA_ROOT/targets/vps0/host-hardening"

echo "==> Installing fail2ban"
if ! command -v fail2ban-client >/dev/null 2>&1; then
    $SU apt-get update
    $SU DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban
fi
$SU install -m 0644 "$src_dir/fail2ban-sshd.local" /etc/fail2ban/jail.d/sshd.local
$SU systemctl enable fail2ban
$SU systemctl restart fail2ban
for i in $(seq 1 20); do
    if $SU fail2ban-client status sshd >/dev/null 2>&1; then break; fi
    sleep 1
done
$SU fail2ban-client status sshd

echo "==> Installing sshd hardening"
$SU install -m 0644 "$src_dir/sshd-hardening.conf" /etc/ssh/sshd_config.d/99-hardening.conf
# cloud-init's 50-cloud-init.conf says PasswordAuthentication yes; the earlier
# 00-hardening.conf wins, but remove the ambiguity.
$SU sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config.d/50-cloud-init.conf 2>/dev/null || true
$SU sshd -t
$SU systemctl reload ssh
$SU sshd -T | grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication|x11forwarding|maxauthtries|allowagentforwarding|allowtcpforwarding) '

echo "==> Removing unused ubuntu NOPASSWD grant"
if [ -f /etc/sudoers.d/90-cloud-init-users ]; then
    $SU sed -i '/^ubuntu[[:space:]]/d' /etc/sudoers.d/90-cloud-init-users
    $SU visudo -cf /etc/sudoers.d/90-cloud-init-users
fi

echo "Done. Keep this session open until a second login succeeds."
