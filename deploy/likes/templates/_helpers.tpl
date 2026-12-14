{{- define "likes.fullname" -}}
{{- default .Release.Name .Values.fullnameOverride | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{- define "likes.labels" -}}
app.kubernetes.io/name: likes
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: likes
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | quote }}
{{- end -}}

{{- define "likes.selectorLabels" -}}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .name }}
{{- end -}}

{{- define "likes.name" -}}
{{ include "likes.fullname" .root }}-{{ .name }}
{{- end -}}
