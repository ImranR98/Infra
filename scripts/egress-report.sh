#!/bin/bash
# DESC: Summarize egress-proxy destinations per app pod.
# Usage: bash scripts/egress-report.sh [since]   (since defaults to 24h)
set -euo pipefail

since="${1:-24h}"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

# pod-ip -> pod-name
{
    kubectl -n apps get pods -o json 2>/dev/null
    kubectl -n apps-privileged get pods -o json 2>/dev/null
} | jq -r '.items[] | select(.status.podIP != null) |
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
        [ -n "$pod" ] || continue
        printf '%s\t%s\t%s\n' "$pod" "$host" "$count"
    done |
    sort -k1,1 -k3,3nr
