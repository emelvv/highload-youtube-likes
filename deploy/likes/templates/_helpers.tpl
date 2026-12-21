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

{{/* Arguments: route name, method, video suffix or literal path, deadline, FQDN. */}}
{{- define "likes.httpRoute" -}}
{{- $path := index . 2 -}}
- name: {{ index . 0 }}
  match:
    - method:
        exact: {{ index . 1 }}
      uri:
        {{- if hasPrefix "/" $path }}
        exact: {{ $path | quote }}
        {{- else }}
        regex: '^/v1/videos/[A-Za-z0-9_-]{11}/{{ $path }}$'
        {{- end }}
  timeout: {{ index . 3 }}
  retries:
    attempts: 0
  route:
    - destination:
        host: {{ index . 4 }}
        port: {number: 8080}
{{- end -}}
