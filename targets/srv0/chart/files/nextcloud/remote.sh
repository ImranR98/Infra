#!/bin/sh
# shellcheck shell=sh
# shellcheck disable=SC2154  # NEXTCLOUD_ADMIN_USER/PASSWORD come from the container
# shellcheck disable=SC2016  # $j/$users are PHP, not shell
#
# Runs inside the Nextcloud pod as www-data. Configures Nextcloud's HTTP proxy,
# installs/updates user_oidc from the Nextcloud app store, configures the
# provider, and syncs Authelia users/groups (admins -> Nextcloud admin).
set -eu

DOMAIN="${1:?domain argument missing}"

SECRET_FILE=/tmp/nextcloud-oidc-secret
USERS_FILE=/tmp/nextcloud-oidc-users.json
NETRC_FILE=/tmp/nextcloud-admin.netrc
USERS_TSV=/tmp/nextcloud-oidc-users.tsv

cleanup() {
    rm -f "$SECRET_FILE" "$USERS_FILE" "$NETRC_FILE" "$USERS_TSV"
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

echo "Installing/updating user_oidc from the Nextcloud app store..."
if php occ app:list --output=json --no-warnings |
    php -r '$j = json_decode(stream_get_contents(STDIN), true); exit(isset($j["enabled"]["user_oidc"]) || isset($j["disabled"]["user_oidc"]) ? 0 : 1);'; then
    php occ app:update user_oidc >/dev/null
else
    php occ app:install user_oidc >/dev/null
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

echo "Synchronizing Authelia users and groups..."
provider_id=$(php occ user_oidc:provider authelia --output=json |
    php -r '$j = json_decode(stream_get_contents(STDIN), true); echo is_array($j) ? (int) ($j["id"] ?? 0) : 0;')
if [ "$provider_id" -le 0 ]; then
    echo "Could not determine the user_oidc provider id" >&2
    exit 1
fi

umask 077
printf 'machine localhost login %s password %s\n' "$NEXTCLOUD_ADMIN_USER" "$NEXTCLOUD_ADMIN_PASSWORD" > "$NETRC_FILE"

# The local admin password is the break-glass credential. If it has drifted
# from the configured value, reset it before using the OCS API.
local_admin_status=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 \
    --netrc-file "$NETRC_FILE" -H 'OCS-APIRequest: true' \
    http://localhost/ocs/v2.php/cloud/capabilities)
if [ "$local_admin_status" = "401" ]; then
    echo "Local admin password mismatch; resetting to the configured break-glass value..."
    NC_PASS="$NEXTCLOUD_ADMIN_PASSWORD" php occ user:resetpassword \
        --password-from-env "$NEXTCLOUD_ADMIN_USER" -n >/dev/null
    local_admin_status=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 \
        --netrc-file "$NETRC_FILE" -H 'OCS-APIRequest: true' \
        http://localhost/ocs/v2.php/cloud/capabilities)
fi
if [ "$local_admin_status" != "200" ]; then
    echo "warning: local admin OCS auth returns HTTP $local_admin_status" >&2
fi

USERS_FILE="$USERS_FILE" php -r '
    $users = json_decode(file_get_contents(getenv("USERS_FILE")), true);
    if (!is_array($users)) { exit(1); }
    foreach ($users as $u) {
        $groups = isset($u["groups"]) && is_array($u["groups"]) ? implode(",", $u["groups"]) : "";
        echo ($u["user"] ?? ""), "\t", ($u["displayname"] ?? ""), "\t", ($u["email"] ?? ""), "\t", $groups, "\n";
    }
' > "$USERS_TSV"

tab=$(printf '\t')
while IFS="$tab" read -r user display email groups; do
    [ -n "$user" ] || continue
    if ! php occ user:info "$user" >/dev/null 2>&1; then
        payload=$(USER="$user" DISPLAY="$display" EMAIL="$email" PROVIDER_ID="$provider_id" php -r '
            echo json_encode([
                "providerId" => (int) getenv("PROVIDER_ID"),
                "userId" => getenv("USER"),
                "displayName" => getenv("DISPLAY"),
                "email" => getenv("EMAIL"),
            ], JSON_THROW_ON_ERROR);
        ')
        status=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 \
            --netrc-file "$NETRC_FILE" \
            -H 'OCS-APIRequest: true' -H 'Content-Type: application/json' \
            -X POST "http://localhost/ocs/v2.php/apps/user_oidc/api/v1/user" \
            -d "$payload")
        case "$status" in
            200|201) ;;
            *) echo "warning: pre-provisioning $user returned HTTP $status" >&2 ;;
        esac
    fi
    old_ifs=$IFS
    IFS=','
    # shellcheck disable=SC2086  # split the comma-separated group list
    for group in $groups; do
        [ -n "$group" ] || continue
        case "$group" in
            admins) mapped='admin' ;;
            *) mapped="$group" ;;
        esac
        php occ group:add "$mapped" >/dev/null 2>&1 || true
        php occ group:adduser "$mapped" "$user" >/dev/null 2>&1 || true
    done
    IFS=$old_ifs
done < "$USERS_TSV"

echo "Nextcloud OIDC configuration complete."
