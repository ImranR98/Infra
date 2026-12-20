#!/bin/bash
# shellcheck disable=SC2016  # single-quoted sh -c scripts expand inside the remote shell
set -euo pipefail
echo "=== Checking Immich configuration ==="

# Bound every exec into the Immich pod. When postgres restarts
# underneath the server, `immich-admin` can block on a dead DB
# connection; an unbounded exec then hung this post-upgrade hook
# until Helm's timeout failed the release (revision 480 on
# 2026-11-15, cleared by deleting the Job and re-running). A
# bound turns that into a fast, visible hook failure.
SEED_EXEC_TIMEOUT=30
exec_immich() {
  timeout "$SEED_EXEC_TIMEOUT" kubectl exec -n apps deploy/immich-server "$@"
}

# Wait on the Deployment rather than every matching Pod. A
# node reboot can leave an old ReplicaSet pod in a failed
# state; a pod-label wait would then hang forever even though
# the current server is Ready.
kubectl -n apps wait --for=condition=Available deployment/immich-server --timeout=60s

ADMIN_EMAIL="${ADMIN_EMAIL:?ADMIN_EMAIL is required}"
TOKEN=""

# Password persisted by the first seed, so later runs can log in
# via the API instead of the immich-admin prompt flow.
ADMIN_PWD=""
if kubectl -n apps get secret immich-seed-admin >/dev/null 2>&1; then
  ADMIN_PWD=$(kubectl -n apps get secret immich-seed-admin -o jsonpath='{.data.password}' | base64 -d)
fi

_try_login() {
  TOKEN=$(printf '{"email":"%s","password":"%s"}' "$ADMIN_EMAIL" "$1" | \
    exec_immich -i -- \
    curl -sk -X POST http://localhost:2283/api/auth/login \
      -H "Content-Type: application/json" \
      -d @- 2>/dev/null | jq -r '.accessToken // empty' 2>/dev/null || echo "")
  [ -n "$TOKEN" ]
}

USERS=$(exec_immich -- immich-admin list-users 2>/dev/null || true)
ADMIN_OAUTH_ID=$(printf '%s\n' "$USERS" | awk '
  /^  \{/ {inobj=1; oauth=""; isadmin=0}
  inobj && /oauthId: / { oauth=$0 }
  inobj && /isAdmin: true/ { isadmin=1 }
  inobj && /^  \},?$/ && isadmin { print oauth; exit }
' | sed -n "s/.*oauthId: '\([^']*\)'.*/\1/p")

if [ -n "$ADMIN_OAUTH_ID" ]; then
  echo "OAuth already configured (oauthId=$ADMIN_OAUTH_ID). Skipping."
  exit 0
fi
echo "OAuth not yet configured. Seeding configuration..."

if echo "$USERS" | grep -q "isAdmin: true"; then
  # Admin exists but has no OAuth identity. Password login must be
  # available for the API login to work.
  exec_immich -- immich-admin enable-password-login >/dev/null 2>&1 || true
  if [ -z "$ADMIN_PWD" ] || ! _try_login "$ADMIN_PWD"; then
    echo "Error: admin exists without an OAuth identity and no persisted seed password." >&2
    echo "Reset the admin password manually (immich-admin reset-admin-password), then re-run." >&2
    exit 1
  fi
else
  # Fresh database: create the admin through the sign-up API and
  # persist the generated password for future runs.
  PWD=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
  printf '{"email":"%s","name":"Admin","password":"%s"}' "$ADMIN_EMAIL" "$PWD" | \
    exec_immich -i -- \
    curl -sk -X POST "http://localhost:2283/api/auth/admin-sign-up" \
      -H "Content-Type: application/json" \
      -d @- 2>/dev/null
  sleep 2
  if ! _try_login "$PWD"; then
    echo "Error: could not create or authenticate as admin" >&2
    exit 1
  fi
  ADMIN_PWD="$PWD"
  kubectl -n apps create secret generic immich-seed-admin \
    --from-literal=password="$ADMIN_PWD" --dry-run=client -o yaml | \
    kubectl -n apps apply -f -
  echo "Admin seeded; password stored in apps/immich-seed-admin."
fi

echo "Configuring OAuth and system settings..."
CONFIG_JSON=$(printf '%s\n' "$TOKEN" | exec_immich -i -- \
  sh -c 'IFS= read -r tok; curl -sk "http://localhost:2283/api/system-config" \
      -H "Authorization: Bearer $tok" 2>/dev/null')
UPDATED_JSON=$(jq -c \
  --arg sec "$AUTHELIA_IMMICH_CLIENT_SECRET" \
  --arg iss "https://auth.${SERVICES_DOMAIN}" \
  '.oauth.enabled=true
   | .oauth.issuerUrl=$iss
   | .oauth.clientId="immich"
   | .oauth.clientSecret=$sec
   | .oauth.buttonText="Login with Authelia"
   | .oauth.autoRegister=true
   | .oauth.autoLaunch=true
   | .oauth.scope="openid profile email"
   | .ffmpeg.accel="vaapi"
   | .passwordLogin.enabled=false
   | .library.watch.enabled=false
   | .library.scan.enabled=true
   | .library.scan.cronExpression="*/10 * * * *"' <<< "$CONFIG_JSON")
{ printf '%s\n' "$TOKEN"; printf '%s\n' "$UPDATED_JSON"; } | exec_immich -i -- \
  sh -c 'IFS= read -r tok; curl -sk -X PUT "http://localhost:2283/api/system-config" \
      -H "Authorization: Bearer $tok" \
      -H "Content-Type: application/json" \
      -d @- 2>/dev/null'
echo "Immich configuration seeded."
