{{/*
Shared PersistentVolumeClaim helpers.

`infra.pvc` is the internal helper used by `infra.staticNfsPvPvc` to render
the claim half of a pair. `backup: true` adds the `auto-backup` label;
`exclude` adds `backup.infra/exclude`; `keep` adds
`helm.sh/resource-policy: keep`.

`infra.staticNfsPvPvc` renders a paired Retain PV/PVC against an existing NFS
export. The caller passes the chart root as `root` so Helm ownership metadata
is attached to the PV. The NFS export inventory lives in
`files/nfs-exports.yaml`. Ordinary dynamic PVCs are written as plain YAML.
*/}}
{{- define "infra.pvc" -}}
{{- $labels := dict -}}
{{- if .backup }}{{- $_ := set $labels "auto-backup" "true" }}{{- end -}}
{{- $annotations := dict -}}
{{- if .exclude }}{{- $_ := set $annotations "backup.infra/exclude" .exclude }}{{- end -}}
{{- if .keep }}{{- $_ := set $annotations "helm.sh/resource-policy" "keep" }}{{- end -}}
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ .name }}
  namespace: {{ .ns }}
{{- if $labels }}
  labels:
{{ toYaml $labels | indent 4 }}
{{- end }}
{{- if $annotations }}
  annotations:
{{ toYaml $annotations | indent 4 }}
{{- end }}
spec:
  accessModes:
    - {{ .accessMode | default "ReadWriteOnce" }}
  resources:
    requests:
      storage: {{ .size | default "5Gi" }}
  storageClassName: {{ .storageClass | default "local-apps" }}
{{- if .volumeName }}
  volumeName: {{ .volumeName }}
{{- end }}
{{- end -}}

{{- define "infra.staticNfsPvPvc" -}}
{{- $size := .size | default "5Gi" -}}
{{- $shareName := trimPrefix "/" .share -}}
{{- $handle := .volumeHandle | default (printf "nfs-server.base.svc.cluster.local#%s#%s#retain" $shareName .pv) -}}
apiVersion: v1
kind: PersistentVolume
metadata:
  name: {{ .pv }}
  labels:
    app.kubernetes.io/managed-by: Helm
  annotations:
    meta.helm.sh/release-name: {{ .root.Release.Name }}
    meta.helm.sh/release-namespace: {{ .root.Release.Namespace }}
spec:
  capacity:
    storage: {{ $size }}
  accessModes:
    - ReadWriteMany
  persistentVolumeReclaimPolicy: Retain
  storageClassName: nfs-apps
  mountOptions:
    - nfsvers=4.2
    - hard
    - noatime
    - nconnect=4
  csi:
    driver: nfs.csi.k8s.io
    volumeHandle: {{ $handle }}
    volumeAttributes:
      server: nfs-server.base.svc.cluster.local
      share: {{ .share }}
      onDelete: retain
  claimRef:
    apiVersion: v1
    kind: PersistentVolumeClaim
    name: {{ .pvc }}
    namespace: {{ .ns }}
---
{{ include "infra.pvc" (dict "name" .pvc "ns" .ns "size" $size "accessMode" "ReadWriteMany" "storageClass" "nfs-apps" "volumeName" .pv "backup" .backup "exclude" .exclude "keep" .keep) }}
{{- end -}}
