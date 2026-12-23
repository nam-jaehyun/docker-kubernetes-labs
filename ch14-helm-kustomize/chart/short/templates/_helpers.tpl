{{/* 모든 객체에 붙는 공통 Label. selector(app: ...)에는 쓰지 않는다 */}}
{{- define "short.labels" -}}
app.kubernetes.io/part-of: short
app.kubernetes.io/instance: {{ .Release.Name }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
