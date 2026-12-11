#!/bin/sh
# shellcheck shell=sh
# shellcheck disable=SC2154  # the Job env provides SERVICES_DOMAIN and the app pin
#
# Wait for Nextcloud to finish installing, then run the OIDC seed script inside
# the Nextcloud pod as www-data. The client secret is mounted into this Job and
# written to a short-lived 0600 file in the Nextcloud pod; it never appears in
# the Job spec, command line, or container environment.
set -eu

: "${SERVICES_DOMAIN:?SERVICES_DOMAIN is required}"
: "${NEXTCLOUD_USER_OIDC_VERSION:?NEXTCLOUD_USER_OIDC_VERSION is required}"
: "${NEXTCLOUD_USER_OIDC_SHA256:?NEXTCLOUD_USER_OIDC_SHA256 is required}"

NAMESPACE=apps
TARGET=deploy/nextcloud
CONTAINER=nextcloud

echo "Waiting for Nextcloud to finish installing..."
i=0
while [ "$i" -lt 48 ]; do
    if timeout 30 kubectl -n "$NAMESPACE" exec "$TARGET" -c "$CONTAINER" -- \
        su -p -s /bin/sh www-data -c 'php occ status' 2>/dev/null |
        grep -q 'installed: true'; then
        if timeout 30 kubectl -n "$NAMESPACE" exec "$TARGET" -c "$CONTAINER" -- \
            su -p -s /bin/sh www-data -c 'php occ status' 2>/dev/null |
            grep -q 'maintenance: false'; then
            break
        fi
    fi
    i=$((i + 1))
    sleep 5
done
if [ "$i" -ge 48 ]; then
    echo "Nextcloud did not become ready in time" >&2
    exit 1
fi

echo "Writing the OIDC client secret into the Nextcloud pod..."
timeout 30 kubectl -n "$NAMESPACE" exec -i "$TARGET" -c "$CONTAINER" -- \
    su -p -s /bin/sh www-data -c 'umask 077; cat > /tmp/nextcloud-oidc-secret' \
    < /secrets/nextcloud-oidc/client-secret

echo "Staging Authelia users/groups in the Nextcloud pod..."
timeout 30 kubectl -n "$NAMESPACE" exec -i "$TARGET" -c "$CONTAINER" -- \
    su -p -s /bin/sh www-data -c 'umask 077; cat > /tmp/nextcloud-oidc-users.json' \
    < /config/users.json

echo "Configuring Nextcloud OIDC..."
timeout 240 kubectl -n "$NAMESPACE" exec -i "$TARGET" -c "$CONTAINER" -- \
    su -p -s /bin/sh www-data -c \
    "sh -s -- '$SERVICES_DOMAIN' '$NEXTCLOUD_USER_OIDC_VERSION' '$NEXTCLOUD_USER_OIDC_SHA256'" \
    < /scripts/remote.sh

echo "Nextcloud OIDC seeded."
