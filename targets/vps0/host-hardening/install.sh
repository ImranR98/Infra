#!/bin/bash
# DESC: Install vps0 host hardening: fail2ban for sshd, explicit OpenSSH policy,
# and remove the unused ubuntu NOPASSWD sudo grant. Run ON vps0 as root.
set -euo pipefail
SU="sudo"

src_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

echo "==> Installing fail2ban"
if ! command -v fail2ban-client >/dev/null 2>&1; then
    $SU apt-get update
    $SU DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban
fi
$SU install -m 0644 "$src_dir/fail2ban-sshd.local" /etc/fail2ban/jail.d/sshd.local
$SU systemctl enable fail2ban
$SU systemctl restart fail2ban
for _ in $(seq 20); do
    $SU fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 1
done
$SU fail2ban-client status sshd

echo "==> Installing sshd hardening"
$SU install -m 0644 "$src_dir/sshd-hardening.conf" /etc/ssh/sshd_config.d/99-hardening.conf
$SU sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config.d/50-cloud-init.conf 2>/dev/null || true
$SU sshd -t
$SU systemctl reload ssh
$SU sshd -T | grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication|x11forwarding|maxauthtries|allowagentforwarding|allowtcpforwarding|permitopen) '

echo "==> Removing unused ubuntu NOPASSWD grant"
if [ -f /etc/sudoers.d/90-cloud-init-users ]; then
    $SU sed -i '/^ubuntu[[:space:]]/d' /etc/sudoers.d/90-cloud-init-users
    $SU visudo -cf /etc/sudoers.d/90-cloud-init-users
fi

echo "Done. Keep this session open until a second login succeeds."
