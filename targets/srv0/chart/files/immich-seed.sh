#!/bin/bash
set -euo pipefail
echo "=== Checking Immich admin ==="

# Bound every exec into the Immich pod. When postgres restarts underneath the
# server, an unbounded exec can hang this post-upgrade hook until Helm's timeout.
SEED_EXEC_TIMEOUT=30
exec_immich() {
  timeout "$SEED_EXEC_TIMEOUT" kubectl exec -n apps deploy/immich-server "$@"
}

# Wait on the Deployment rather than every matching Pod; a stale failed pod
# from an old ReplicaSet must not hang the hook.
kubectl -n apps wait --for=condition=Available deployment/immich-server --timeout=60s

ADMIN_EMAIL="${ADMIN_EMAIL:?ADMIN_EMAIL is required}"
USERS=$(exec_immich -- immich-admin list-users 2>/dev/null || true)
if printf '%s\n' "$USERS" | grep -q 'isAdmin: true'; then
  echo "Immich admin already exists. Skipping."
  exit 0
fi

echo "Creating initial Immich admin..."
PWD=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
printf '{"email":"%s","name":"Admin","password":"%s"}' "$ADMIN_EMAIL" "$PWD" | \
  exec_immich -i -- \
  curl -sk -X POST "http://localhost:2283/api/auth/admin-sign-up" \
    -H "Content-Type: application/json" \
    -d @- 2>/dev/null
sleep 2
USERS=$(exec_immich -- immich-admin list-users 2>/dev/null || true)
if ! printf '%s\n' "$USERS" | grep -q 'isAdmin: true'; then
  echo "Error: could not create the initial Immich admin" >&2
  exit 1
fi
echo "Immich admin seeded. OAuth and system settings come from immich-config."
