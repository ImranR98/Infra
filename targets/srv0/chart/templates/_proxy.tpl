{{/*
Shared egress-proxy settings for srv0.

The proxy lives in base and is an explicit HTTP(S) forward proxy. In enforce
mode, labelled apps lose direct internet egress and use the strict (:3128) or
broad (:3129) listener according to their ConfigMap. The NO_PROXY list covers
cluster and LAN names/ranges so app-to-app and ingress traffic stays direct;
public home-domain hosts are intentionally reached through the proxy. It also
lists the public-exposure hub IP (10.99.0.1) and platform.hosts.bigpc exactly: Node's
EnvHttpProxyAgent does not treat CIDR entries as host bypasses, and D4TA FL0W
reaches the archive agents on 10.99.0.1:8788 and platform.hosts.bigpc:8788.
*/}}
{{- define "infra.proxyUrl" -}}
http://egress-proxy.base.svc.cluster.local:3128
{{- end -}}

{{- define "infra.proxyBroadUrl" -}}
http://egress-proxy.base.svc.cluster.local:3129
{{- end -}}

{{- define "infra.noProxy" -}}
localhost,127.0.0.1,::1,10.0.0.0/8,10.99.0.1,{{ .Values.platform.hosts.bigpc }},172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10,.svc,.cluster.local,nextcloud,nextcloud-postgresql,mosquitto,frigate,jellyfin,radarr,sonarr,prowlarr,qbittorrent,seerr,open-webui,open-webui-redis,open-webui-pipelines,llama-cpp,linkwarden,linkwarden-postgresql,linkwarden-meilisearch,immich-server,immich-machine-learning,immich-postgresql,immich-valkey,authelia,ntfy,grafana,prometheus,loki,headlamp,filebrowser,navidrome,opodsync,freshrss,fmd,fmd-stats,flaresolverr,syncthing,yamtrack,d4ta-home,d4ta-flow,d4ta-tags,d4ta-watxt,d4ta-dscpln,d4ta-blocker,logtfy,renovate,crowdsec-service,crowdsec-agent-service,crowdsec-appsec-service,cert-manager-webhook,egress-proxy
{{- end -}}

{{- define "infra.proxyEnv" -}}
- name: HTTP_PROXY
  value: {{ include "infra.proxyUrl" . | quote }}
- name: HTTPS_PROXY
  value: {{ include "infra.proxyUrl" . | quote }}
- name: http_proxy
  value: {{ include "infra.proxyUrl" . | quote }}
- name: https_proxy
  value: {{ include "infra.proxyUrl" . | quote }}
- name: NO_PROXY
  value: {{ include "infra.noProxy" . | quote }}
- name: no_proxy
  value: {{ include "infra.noProxy" . | quote }}
{{- end -}}

{{/* Map form for charts (Immich) whose env values are a YAML mapping. */}}
{{- define "infra.proxyEnvMap" -}}
HTTP_PROXY: {{ include "infra.proxyUrl" . | quote }}
HTTPS_PROXY: {{ include "infra.proxyUrl" . | quote }}
http_proxy: {{ include "infra.proxyUrl" . | quote }}
https_proxy: {{ include "infra.proxyUrl" . | quote }}
NO_PROXY: {{ include "infra.noProxy" . | quote }}
no_proxy: {{ include "infra.noProxy" . | quote }}
{{- end -}}

{{- define "infra.proxyEnvBroad" -}}
- name: HTTP_PROXY
  value: {{ include "infra.proxyBroadUrl" . | quote }}
- name: HTTPS_PROXY
  value: {{ include "infra.proxyBroadUrl" . | quote }}
- name: http_proxy
  value: {{ include "infra.proxyBroadUrl" . | quote }}
- name: https_proxy
  value: {{ include "infra.proxyBroadUrl" . | quote }}
- name: NO_PROXY
  value: {{ include "infra.noProxy" . | quote }}
- name: no_proxy
  value: {{ include "infra.noProxy" . | quote }}
{{- end -}}

{{- define "infra.proxyEnvMapBroad" -}}
HTTP_PROXY: {{ include "infra.proxyBroadUrl" . | quote }}
HTTPS_PROXY: {{ include "infra.proxyBroadUrl" . | quote }}
http_proxy: {{ include "infra.proxyBroadUrl" . | quote }}
https_proxy: {{ include "infra.proxyBroadUrl" . | quote }}
NO_PROXY: {{ include "infra.noProxy" . | quote }}
no_proxy: {{ include "infra.noProxy" . | quote }}
{{- end -}}

{{- define "infra.proxyEnvFrom" -}}
envFrom:
  - configMapRef:
      name: egress-proxy-env
{{- end -}}

{{- define "infra.proxyEnvFromBroad" -}}
envFrom:
  - configMapRef:
      name: egress-proxy-broad-env
{{- end -}}
