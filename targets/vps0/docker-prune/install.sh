#!/bin/bash
# DESC: Install the monthly Docker image-prune systemd timer on vps0.
set -euo pipefail
SU="sudo"

src_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

$SU install -m 0644 "$src_dir/docker-image-prune.service" /etc/systemd/system/docker-image-prune.service
$SU install -m 0644 "$src_dir/docker-image-prune.timer" /etc/systemd/system/docker-image-prune.timer

$SU systemctl daemon-reload
$SU systemctl enable --now docker-image-prune.timer

echo "Done. Inspect with: systemctl list-timers docker-image-prune.timer"
