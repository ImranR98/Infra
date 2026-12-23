#!/bin/bash
# DESC: Create/update a read-only Grafana Viewer token Secret for the OpenCode sandbox.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

BASE_NS="base"
APPS_NS="apps-privileged"
SERVICE_ACCOUNT="opencode-viewer"
SECRET_NAME="opencode-grafana-token"
LOCAL_PORT="${LOCAL_PORT:-13080}"

admin_password="$(kubectl -n "$BASE_NS" get secret grafana-admin-secret \
    -o jsonpath='{.data.admin-password}' | base64 -d)"

pf_log="$(mktemp)"
kubectl -n "$BASE_NS" port-forward svc/grafana "${LOCAL_PORT}:80" >"$pf_log" 2>&1 &
pf_pid=$!
cleanup() {
    kill "$pf_pid" 2>/dev/null || true
    wait "$pf_pid" 2>/dev/null || true
    rm -f "$pf_log"
}
trap cleanup EXIT

ready=0
for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${LOCAL_PORT}/api/health" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
if [ "$ready" -ne 1 ]; then
    echo "Error: Grafana port-forward did not become ready" >&2
    exit 1
fi

api="http://127.0.0.1:${LOCAL_PORT}"

sa_id="$(curl -fsS -u "admin:${admin_password}" \
    "${api}/api/serviceaccounts/search?query=${SERVICE_ACCOUNT}&perpage=100" |
    python3 -c '
import json, sys
name = sys.argv[1]
for item in json.load(sys.stdin).get("serviceAccounts", []):
    if item.get("name") == name:
        print(item.get("id", ""))
        break
' "$SERVICE_ACCOUNT")"

if [ -z "$sa_id" ]; then
    sa_id="$(curl -fsS -u "admin:${admin_password}" \
        -H 'Content-Type: application/json' \
        -d "{\"name\":\"${SERVICE_ACCOUNT}\",\"role\":\"Viewer\",\"isDisabled\":false}" \
        "${api}/api/serviceaccounts" |
        python3 -c 'import json, sys; print(json.load(sys.stdin).get("id", ""))')"
fi
if [ -z "$sa_id" ]; then
    echo "Error: could not create or find Grafana Viewer service account" >&2
    exit 1
fi

token="$(curl -fsS -u "admin:${admin_password}" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"opencode-$(date +%s)\"}" \
    "${api}/api/serviceaccounts/${sa_id}/tokens" |
    python3 -c 'import json, sys; print(json.load(sys.stdin).get("key", ""))')"
if [ -z "$token" ]; then
    echo "Error: could not create Grafana Viewer token" >&2
    exit 1
fi

kubectl -n "$APPS_NS" create secret generic "$SECRET_NAME" \
    --from-literal="token=${token}" --dry-run=client -o yaml |
    kubectl apply -f - >/dev/null
echo "Updated ${APPS_NS}/${SECRET_NAME} (Grafana Viewer token)"
