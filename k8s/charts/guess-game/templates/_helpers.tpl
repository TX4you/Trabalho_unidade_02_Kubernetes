{{/*
Nome base do chart.
*/}}
{{- define "guess-game.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Nome completo padrao dos recursos do release.
*/}}
{{- define "guess-game.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Identificador do chart para label helm.sh/chart.
*/}}
{{- define "guess-game.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Labels comuns da aplicacao.
*/}}
{{- define "guess-game.labels" -}}
helm.sh/chart: {{ include "guess-game.chart" . }}
app.kubernetes.io/name: {{ include "guess-game.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: {{ include "guess-game.name" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Labels de selecao por componente.
Uso: include "guess-game.componentSelectorLabels" (dict "root" . "component" "backend")
*/}}
{{- define "guess-game.componentSelectorLabels" -}}
app.kubernetes.io/name: {{ include "guess-game.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Labels completos por componente.
Uso: include "guess-game.componentLabels" (dict "root" . "component" "backend")
*/}}
{{- define "guess-game.componentLabels" -}}
{{ include "guess-game.labels" .root }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Nomes padronizados dos recursos por componente.
*/}}
{{- define "guess-game.configMapName" -}}
{{- printf "%s-config" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "guess-game.secretName" -}}
{{- if .Values.postgres.auth.existingSecret }}
{{- .Values.postgres.auth.existingSecret }}
{{- else }}
{{- printf "%s-postgres-secret" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "guess-game.postgresFullname" -}}
{{- printf "%s-postgres" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "guess-game.postgresHeadlessName" -}}
{{- printf "%s-postgres-headless" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "guess-game.backendFullname" -}}
{{- printf "%s-backend" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "guess-game.frontendFullname" -}}
{{- printf "%s-frontend" (include "guess-game.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
FQDNs dos Services internos respeitando namespace do release e dominio do cluster.
*/}}
{{- define "guess-game.postgresHostFqdn" -}}
{{- printf "%s.%s.svc.%s" (include "guess-game.postgresFullname" .) .Release.Namespace .Values.global.clusterDomain }}
{{- end }}

{{- define "guess-game.backendHostFqdn" -}}
{{- printf "%s.%s.svc.%s" (include "guess-game.backendFullname" .) .Release.Namespace .Values.global.clusterDomain }}
{{- end }}

{{/*
Resolucao e validacao de imagens Docker Hub.
Impede instalacao caso o namespace Docker Hub esteja vazio ou com placeholder nao substituido.
*/}}
{{- define "guess-game.image" -}}
{{- $global := .root.Values.global.image -}}
{{- $registry := default $global.registry .image.registry -}}
{{- $namespace := default $global.namespace .image.namespace -}}
{{- if or (empty $namespace) (eq $namespace "CHANGE_ME_DOCKERHUB_USER") (contains "<" $namespace) (contains ">" $namespace) -}}
{{- fail "ERRO: Defina global.image.namespace com o seu usuario real do Docker Hub antes de instalar o chart (ex.: --set global.image.namespace=seu_usuario_dockerhub)." -}}
{{- end -}}
{{- $tag := default $global.tag .image.tag -}}
{{- if empty $tag -}}
{{- fail "ERRO: Tag da imagem nao definida. Configure global.image.tag ou a tag especifica do componente." -}}
{{- end -}}
{{- if $registry -}}
{{- printf "%s/%s/%s:%s" $registry $namespace .image.repository $tag -}}
{{- else -}}
{{- printf "%s/%s:%s" $namespace .image.repository $tag -}}
{{- end -}}
{{- end }}

{{/*
Politica de pull de imagem com fallback para global.image.pullPolicy.
*/}}
{{- define "guess-game.imagePullPolicy" -}}
{{- default .root.Values.global.image.pullPolicy .image.pullPolicy -}}
{{- end }}

