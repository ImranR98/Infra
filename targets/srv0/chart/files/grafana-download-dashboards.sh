#!/bin/sh
set -eu
dotdc_dir=/var/lib/grafana/dashboards/dotdc
mkdir -p "$dotdc_dir" /var/lib/grafana/dashboards/kubernetes-logs /var/lib/grafana/dashboards/falco
curl_base="https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards"
for name in k8s-system-api-server k8s-system-coredns k8s-views-global k8s-views-namespaces k8s-views-nodes k8s-views-pods; do
  curl -skf --connect-timeout 60 --max-time 60 \
    -H "Accept: application/json" \
    -H "Content-Type: application/json;charset=UTF-8" \
    "$curl_base/$name.json" > "$dotdc_dir/$name.json"
done
fetch_dashboard() {
  url="$1" placeholder="$2" replacement="$3" datasource="$4" out="$5"
  tmp="${out}.tmp"
  curl -skf --connect-timeout 60 --max-time 60 \
    -H "Accept: application/json" \
    -H "Content-Type: application/json;charset=UTF-8" \
    "$url" -o "$tmp"
  # Resolve Grafana.com datasource-input placeholders anywhere in the JSON
  # (including nested datasource objects such as Falco's uid), then normalize
  # legacy single-line datasource fields. Fail if any input placeholder remains.
  sed \
    -e "s/\${$placeholder}/$replacement/g" \
    -e "s/\${PROMETHEUS-DATA-SOURCE}/prometheus/g" \
    -e "/-- .* --/! s/\"datasource\": \"[^\"]*\"/\"datasource\": \"$datasource\"/g" \
    "$tmp" > "$out"
  if grep -qE '\$\{(DS_|PROMETHEUS-DATA-SOURCE)' "$out"; then
    echo "unresolved dashboard datasource placeholder in $out" >&2
    exit 1
  fi
  rm -f "$tmp"
}
fetch_dashboard "https://grafana.com/api/dashboards/24355/revisions/1/download" DS_PROMETHEUS prometheus Prometheus /var/lib/grafana/dashboards/falco/falco-drilldown.json
fetch_dashboard "https://grafana.com/api/dashboards/15141/revisions/1/download" DS_LOKI Loki Loki /var/lib/grafana/dashboards/kubernetes-logs/loki-kubernetes-logs.json
