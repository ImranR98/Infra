#!/bin/bash
# DESC: Render the vps0 Authelia configuration from the committed base file
# plus the deployment-specific access-control rules in
# config/vps0/authelia/access_control.yml. Run ON vps0 before `docker compose up`
# (or from an unlocked checkout targeting the vps0 state dir).
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../../scripts/common.sh"

base_file="$INFRA_ROOT/targets/vps0/authelia/configuration.base.yml"
rules_file="$INFRA_ROOT/config/vps0/authelia/access_control.yml"
env_file="$INFRA_ROOT/config/vps0/compose.env"
out_file="${COMPOSE_STATE_DIR:-$INFRA_STATE_DIR/compose_live_state}/authelia/config/configuration.yml"

set -a
# shellcheck disable=SC1090
. "$env_file"
set +a

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == *"__AUTHELIA_ACCESS_RULES__"* ]]; then
        sed 's/^/    /' "$rules_file"
    else
        printf '%s\n' "$line"
    fi
done < "$base_file" > "$tmp"

for var in CLOUD_SERVICES_DOMAIN AUTHELIA_JWT_SECRET AUTHELIA_SESSION_SECRET AUTHELIA_REDIS_PASSWORD AUTHELIA_DB_ENCRYPTION_KEY; do
    val="${!var}"
    esc=${val//\\/\\\\}
    esc=${esc//&/\\&}
    esc=${esc//|/\\|}
    sed -i "s|\\\${$var}|$esc|g" "$tmp"
done

mkdir -p "$(dirname "$out_file")"
(umask 077; cp "$tmp" "$out_file")
chmod 600 "$out_file"
echo "render-vps0-authelia: wrote $out_file"
