{{/*
Shared helpers. Every template here takes a context dict:
  root  the umbrella chart's root context ($)
  name  the service name (key in .Values.services)
  svc   the service's values
*/}}

{{- define "service.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/part-of: swiftdrop
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" }}
{{- end }}

{{- define "service.selectorLabels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/part-of: swiftdrop
{{- end }}

{{- define "service.image" -}}
{{- $tag := .svc.image.tag | default .root.Values.global.imageTag -}}
{{- if not $tag -}}
{{- fail "Set global.imageTag (the git SHA CI pushed) or services.<name>.image.tag" -}}
{{- end -}}
{{- printf "%s/%s:%s" (required "global.registry is required (scripts/render-values.sh)" .root.Values.global.registry) (.svc.image.repository | default .name) $tag -}}
{{- end }}

{{/* JDBC URL to the service's own database, verifying the Aurora certificate and host name. */}}
{{- define "service.jdbcUrl" -}}
{{- $db := .root.Values.global.database -}}
{{- printf "jdbc:postgresql://%s:%v/%s?sslmode=verify-full&sslrootcert=%s/%s" (required "global.database.host is required" $db.host) $db.port .svc.database.name $db.caMountPath $db.caFileName -}}
{{- end }}

{{/* Secret name in Secrets Manager: <prefix>/<path> */}}
{{- define "service.awsSecret" -}}
{{- printf "%s/%s" .root.Values.global.secretsPrefix .path -}}
{{- end }}
