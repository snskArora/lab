{{- define "exposed-site.selector" -}}
app.kubernetes.io/name: exposed-site
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "exposed-site.labels" -}}
{{ include "exposed-site.selector" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}
