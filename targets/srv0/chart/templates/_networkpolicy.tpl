{{/*
Shared NetworkPolicy helpers. These emit only the repeated baseline policies;
namespace-specific exceptions stay explicit in each namespace's egress file.
Callers pass already-resolved namespaces/values so helpers work in both charts.
*/}}

{{- define "infra.networkPolicy.egressPodSelector" -}}
{{- if .exclusions }}
  podSelector:
    matchExpressions:
{{- range .exclusions }}
      - key: app
        operator: NotIn
        values:
          - {{ . }}
{{- end }}
{{- if .enforceProxy }}
      - key: egress-proxy
        operator: NotIn
        values:
          - "true"
      - key: app.kubernetes.io/name
        operator: NotIn
        values:
          - home-assistant
{{- end }}
{{- else }}
  podSelector: {}
{{- end }}
{{- end }}

{{- define "infra.networkPolicy.denyEgress" -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-egress
  namespace: {{ .ns }}
spec:
  podSelector: {}
  policyTypes:
    - Egress
{{- end }}

{{- define "infra.networkPolicy.dnsEgress" -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-egress
  namespace: {{ .ns }}
spec:
{{ include "infra.networkPolicy.egressPodSelector" (dict "exclusions" .exclusions) }}
  policyTypes:
    - Egress
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
{{- end }}

{{- define "infra.networkPolicy.internetEgress" -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-internet-egress
  namespace: {{ .ns }}
spec:
{{ include "infra.networkPolicy.egressPodSelector" (dict "exclusions" .exclusions "enforceProxy" .enforceProxy) }}
  policyTypes:
    - Egress
  egress:
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
              - 10.0.0.0/8
              - 172.16.0.0/12
              - 192.168.0.0/16
              - 169.254.0.0/16
              - 100.64.0.0/10
      ports:
{{- range .ports }}
        - protocol: TCP
          port: {{ . }}
{{- end }}
{{- end }}

{{- define "infra.networkPolicy.apiserverEgress" -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-apiserver-egress
  namespace: {{ .ns }}
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress:
    - to:
        - ipBlock:
            cidr: 10.43.0.1/32
      ports:
        - protocol: TCP
          port: 443
        - protocol: TCP
          port: 6443
    - to:
        - ipBlock:
            cidr: {{ .lanCidr }}
      ports:
        - protocol: TCP
          port: 6443
{{- end }}

{{- define "infra.networkPolicy.ingressBaseline" -}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-all-ingress
  namespace: {{ .ns }}
spec:
  podSelector: {}
  policyTypes:
    - Ingress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-traefik-ingress
  namespace: {{ .ns }}
spec:
  podSelector: {}
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: edge
          podSelector:
            matchLabels:
              app.kubernetes.io/name: traefik
  policyTypes:
    - Ingress
{{- end }}
