#!/bin/bash
# DESC: Summarize egress-proxy destinations per app pod.
#
# Usage: bash scripts/egress-report.sh [since]
#   since defaults to 24h and is passed to `kubectl logs --since`.
#
# The proxy is in log-only mode during the observation phase. Its access log
# line is Squid's default format:
#   timestamp elapsed client action/status bytes method URL hierarchy ...
# We map the client pod IP to the pod name and collapse the URL to a hostname.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi

since="${1:-24h}"
command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 1; }

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

# pod-ip -> pod-name
kubectl -n apps get pods -o json 2>/dev/null |
    jq -r '.items[] | select(.status.podIP != null) |
        [.status.podIP, .metadata.name] | @tsv' > "$tmp"

declare -A pod_by_ip=()
while IFS=$'\t' read -r ip pod; do
    [ -n "$ip" ] && pod_by_ip["$ip"]="$pod"
done < "$tmp"

kubectl -n base logs deploy/egress-proxy --since="$since" 2>/dev/null |
    awk '
        # Squid access-log lines: client in field 3, method in 6, URL in 7.
        $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
        $6 ~ /^(GET|POST|HEAD|CONNECT|PUT|DELETE|OPTIONS|PATCH)$/ {
            host = $7
            if ($6 == "CONNECT") {
                sub(/:[0-9]+$/, "", host)
            } else {
                sub(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, "", host)
                sub(/\/.*/, "", host)
                sub(/:[0-9]+$/, "", host)
            }
            if (host ~ /^[A-Za-z0-9._-]+$/)
                print $3 "\t" host
        }
    ' |
    sort | uniq -c | sort -k2,2 -k3,3 |
    while read -r count ip host; do
        pod="${pod_by_ip[$ip]:-}"
        # Historical pod IPs are omitted; the report is about current workloads.
        [ -n "$pod" ] || continue
        printf '%s\t%s\t%s\n' "$pod" "$host" "$count"
    done |
    sort -k1,1 -k3,3nr
