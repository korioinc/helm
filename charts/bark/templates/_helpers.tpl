{{- define "bark.port" -}}8080{{- end -}}

{{- define "bark.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "bark.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else if contains (include "bark.name" .) .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "bark.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "bark.selectorLabels" -}}
app.kubernetes.io/name: {{ include "bark.name" . | quote }}
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "bark.labels" -}}
{{ include "bark.selectorLabels" . }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | quote }}
{{- $version := .Values.image.tag }}
{{- if and (not $version) (not .Values.image.digest) }}
{{- $version = .Chart.AppVersion }}
{{- end }}
{{- if $version }}
app.kubernetes.io/version: {{ $version | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
{{- end -}}

{{- define "bark.image" -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository (default .Chart.AppVersion .Values.image.tag) -}}
{{- end -}}
{{- end -}}

{{- define "bark.urlPrefix" -}}
{{- $prefix := "" -}}
{{- if .Values.env -}}
{{- $prefix = index .Values.env "BARK_SERVER_URL_PREFIX" | default "" | toString -}}
{{- end -}}
{{- $prefix = trim $prefix | trimAll "/" -}}
{{- if $prefix -}}
/{{ $prefix }}
{{- end -}}
{{- end -}}

{{- define "bark.healthzPath" -}}
{{- printf "%s/healthz" (include "bark.urlPrefix" .) -}}
{{- end -}}
