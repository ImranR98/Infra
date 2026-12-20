{{/*
Derived host paths. platform.paths.mainParent is the required root; runtime state lives
outside the repo at INFRA_STATE_DIR (default <HOME_DIR>/infra_state). Set a
value only when the tree differs. Shared across the srv0 chart.
*/}}
{{- define "path.main" -}}
{{- .Values.platform.paths.mainParent -}}/Main
{{- end -}}

{{- define "path.media" -}}
{{- if .Values.platform.paths.media -}}{{ .Values.platform.paths.media }}{{- else -}}{{ include "path.main" . }}/Media{{- end -}}
{{- end -}}

{{- define "path.backups" -}}
{{- include "path.main" . -}}/Backups
{{- end -}}

{{- define "path.documents" -}}
{{- include "path.main" . -}}/Documents
{{- end -}}

{{- define "path.devicesync" -}}
{{- .Values.platform.paths.mainParent -}}/deviceSync
{{- end -}}

{{- define "path.filePipelines" -}}
{{- .Values.platform.paths.mainParent -}}/.file-pipelines
{{- end -}}

{{- define "path.syncthingData" -}}
{{- .Values.platform.paths.mainParent -}}/.local/share/syncthing-data
{{- end -}}


{{- define "path.d4taConfig" -}}
{{- if .Values.platform.paths.d4ta.config -}}{{ .Values.platform.paths.d4ta.config }}{{- else -}}{{ include "path.main" . }}/Code/Apps/D4TA/config{{- end -}}
{{- end -}}

{{- define "path.d4taLedger" -}}
{{- if .Values.platform.paths.d4ta.ledger -}}{{ .Values.platform.paths.d4ta.ledger }}{{- else -}}{{ include "path.main" . }}/Documents/Balance{{- end -}}
{{- end -}}

{{- define "path.d4taWatxtData" -}}
{{- if .Values.platform.paths.d4ta.watxt -}}{{ .Values.platform.paths.d4ta.watxt }}{{- else -}}{{ include "path.main" . }}/Backups/WhatsApp TXT{{- end -}}
{{- end -}}

{{- define "path.infraRoot" -}}
{{- if .Values.platform.paths.infraRoot -}}{{ .Values.platform.paths.infraRoot }}{{- else -}}{{ include "path.main" . }}/Infra{{- end -}}
{{- end -}}

{{- define "path.home" -}}
{{- if .Values.platform.paths.home -}}{{ .Values.platform.paths.home }}{{- else -}}{{ .Values.platform.paths.mainParent }}{{- end -}}
{{- end -}}

{{- define "path.infraState" -}}
{{- if .Values.platform.paths.infraState -}}{{ .Values.platform.paths.infraState }}{{- else -}}{{ include "path.home" . }}/infra_state{{- end -}}
{{- end -}}

{{- define "path.journal" -}}
{{- if .Values.platform.paths.journal -}}{{ .Values.platform.paths.journal }}{{- else -}}/var/log/journal{{- end -}}
{{- end -}}
