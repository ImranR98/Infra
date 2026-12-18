#!/bin/sh
set -eu
mkdir -p /var/lib/grafana/dashboards/dotdc
mkdir -p /var/lib/grafana/dashboards/kubernetes-logs
mkdir -p /var/lib/grafana/dashboards/falco
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-system-api-server.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-system-api-server.json
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-system-coredns.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-system-coredns.json
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-views-global.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-views-global.json
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-views-namespaces.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-views-namespaces.json
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-views-nodes.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-views-nodes.json
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://raw.githubusercontent.com/dotdc/grafana-dashboards-kubernetes/v3.3.0/dashboards/k8s-views-pods.json" \
  > /var/lib/grafana/dashboards/dotdc/k8s-views-pods.json
falco_tmp=/var/lib/grafana/dashboards/falco/.download.tmp
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://grafana.com/api/dashboards/24355/revisions/1/download" \
  -o "$falco_tmp"
sed '/-- .* --/! s/"datasource":.*,/"datasource": "Prometheus",/g' \
  "$falco_tmp" > /var/lib/grafana/dashboards/falco/falco-drilldown.json
rm -f "$falco_tmp"
loki_tmp=/var/lib/grafana/dashboards/kubernetes-logs/.download.tmp
curl -skf --connect-timeout 60 --max-time 60 \
  -H "Accept: application/json" \
  -H "Content-Type: application/json;charset=UTF-8" \
  "https://grafana.com/api/dashboards/15141/revisions/1/download" \
  -o "$loki_tmp"
sed '/-- .* --/! s/"datasource":.*,/"datasource": "Loki",/g' \
  "$loki_tmp" > /var/lib/grafana/dashboards/kubernetes-logs/loki-kubernetes-logs.json
rm -f "$loki_tmp"
