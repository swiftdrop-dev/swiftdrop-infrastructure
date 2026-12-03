{{- define "swiftdrop.labels" -}}
app.kubernetes.io/part-of: swiftdrop
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end }}

{{/* Environment variable prefix for a service in the bootstrap Jobs: parcel-service -> PARCEL_SERVICE */}}
{{- define "swiftdrop.envName" -}}
{{- . | upper | replace "-" "_" -}}
{{- end }}

{{/* Enabled services, merged with serviceDefaults, as a dict name -> values. */}}
{{- define "swiftdrop.enabledServices" -}}
{{- $out := dict -}}
{{- range $name, $values := .Values.services -}}
{{- $svc := mergeOverwrite (deepCopy $.Values.serviceDefaults) $values -}}
{{- if $svc.enabled -}}
{{- $_ := set $out $name $svc -}}
{{- end -}}
{{- end -}}
{{- toJson $out -}}
{{- end }}

{{/* Pod security settings shared by the bootstrap Jobs and optional workloads. */}}
{{- define "swiftdrop.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}
