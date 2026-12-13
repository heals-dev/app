{{/* Names. */}}
{{- define "heals.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "heals.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "heals.healer.name" -}}{{ include "heals.fullname" . | trunc 56 | trimSuffix "-" }}-healer{{- end -}}
{{- define "heals.k8s.name" -}}{{ include "heals.fullname" . | trunc 59 | trimSuffix "-" }}-k8s{{- end -}}

{{/* Labels. */}}
{{- define "heals.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "heals.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "heals.healer.selector" -}}
app.kubernetes.io/name: {{ include "heals.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: healer
{{- end -}}

{{- define "heals.k8s.selector" -}}
app.kubernetes.io/name: {{ include "heals.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: heal-k8s
{{- end -}}

{{/* An image reference: repository@digest when a digest is set, else repository:tag (default v<appVersion>). */}}
{{- define "heals.image" -}}
{{- $img := index .root.Values.images .key -}}
{{- if $img.digest -}}
{{- if not (hasPrefix "sha256:" $img.digest) -}}{{- fail (printf "images.%s.digest must start with sha256:" .key) -}}{{- end -}}
{{- printf "%s@%s" $img.repository $img.digest -}}
{{- else -}}
{{- printf "%s:%s" $img.repository (default (printf "v%s" .root.Chart.AppVersion) $img.tag) -}}
{{- end -}}
{{- end -}}

{{/* The healer Service's in-cluster DNS names (they must be in its certificate). */}}
{{- define "heals.healer.dnsNames" -}}
{{- $svc := include "heals.healer.name" . -}}
- {{ $svc }}
- {{ $svc }}.{{ .Release.Namespace }}
- {{ $svc }}.{{ .Release.Namespace }}.svc
- {{ $svc }}.{{ .Release.Namespace }}.svc.cluster.local
{{- end -}}

{{/* The patient namespaces, sorted and without repeats. */}}
{{- define "heals.patientNamespaces" -}}
{{- $all := list -}}
{{- range $patient, $nss := .Values.healK8s.patients -}}
{{- range $ns := $nss -}}{{- $all = append $all $ns -}}{{- end -}}
{{- end -}}
{{- $all | uniq | sortAlpha | toJson -}}
{{- end -}}

{{/* heal-k8s --patients: "checkout=shop;payments=pay,billing". */}}
{{- define "heals.patientsArg" -}}
{{- $entries := list -}}
{{- range $patient, $nss := .Values.healK8s.patients -}}
{{- $entries = append $entries (printf "%s=%s" $patient (join "," $nss)) -}}
{{- end -}}
{{- join ";" $entries -}}
{{- end -}}
