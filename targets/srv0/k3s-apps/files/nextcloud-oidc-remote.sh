#!/bin/sh
# shellcheck shell=sh
# shellcheck disable=SC2154  # NEXTCLOUD_ADMIN_USER is provided by the container
# shellcheck disable=SC2016  # $j is PHP, not shell
#
# Runs inside the Nextcloud pod as www-data. Configures Nextcloud's HTTP proxy,
# installs/enables user_oidc, and creates/updates the Authelia provider.
set -eu

DOMAIN="${1:?domain argument missing}"
SECRET_FILE=/tmp/nextcloud-oidc-secret

cleanup() {
    rm -f "$SECRET_FILE"
}
trap cleanup 0 1 2 15

echo "Setting the Nextcloud proxy for app-store and OIDC egress..."
php occ config:system:set proxy --value="http://egress-proxy.base.svc.cluster.local:3128" >/dev/null
php occ config:system:delete proxyexclude >/dev/null 2>&1 || true
i=0
for host in localhost 127.0.0.1 ::1 nextcloud nextcloud-postgresql 10.42.0.0/16 10.43.0.0/16 192.168.0.0/16 .svc .cluster.local; do
    php occ config:system:set proxyexclude "$i" --value="$host" >/dev/null
    i=$((i + 1))
done

echo "Installing and enabling user_oidc..."
if ! php occ app:list --output=json --no-warnings |
    php -r '$j = json_decode(stream_get_contents(STDIN), true); exit((isset($j["enabled"]["user_oidc"]) || isset($j["disabled"]["user_oidc"])) ? 0 : 1);'; then
    php occ app:install user_oidc
fi
php occ app:enable user_oidc >/dev/null 2>&1 || true
php occ app:list --output=json --no-warnings |
    php -r '$j = json_decode(stream_get_contents(STDIN), true); exit(isset($j["enabled"]["user_oidc"]) ? 0 : 1);'

echo "Configuring user_oidc..."
php occ config:system:set user_oidc default_token_endpoint_auth_method --value=client_secret_post >/dev/null
php occ config:system:set user_oidc enrich_login_id_token_with_userinfo --value=true --type=boolean >/dev/null
# Make Authelia the default login page. The local admin password remains
# available as a break-glass fallback at /login?direct=1.
php occ config:app:set user_oidc allow_multiple_user_backends --value=0 >/dev/null

echo "Ensuring $NEXTCLOUD_ADMIN_USER is a Nextcloud admin..."
php occ user:info "$NEXTCLOUD_ADMIN_USER" >/dev/null 2>&1 || {
    echo "Nextcloud admin user $NEXTCLOUD_ADMIN_USER does not exist" >&2
    exit 1
}
php occ group:adduser admin "$NEXTCLOUD_ADMIN_USER" >/dev/null 2>&1 || true

echo "Upserting the Authelia OIDC provider..."
php occ user_oidc:provider authelia \
    --clientid=nextcloud \
    --clientsecret-file="$SECRET_FILE" \
    --discoveryuri="https://auth.${DOMAIN}/.well-known/openid-configuration" \
    --scope="openid profile email groups" \
    --mapping-uid=preferred_username \
    --mapping-email=email \
    --mapping-display-name=name \
    --unique-uid=0 >/dev/null

echo "Nextcloud OIDC configuration complete."
