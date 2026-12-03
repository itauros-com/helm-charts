{{/*
Workload name. Defaults to the release name: the chart is shared, so its own
name says nothing about the workload.
*/}}
{{- define "microservice.name" -}}
{{- default .Release.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Fully qualified name. <release>-<name>, collapsed to <release> when the
release name already contains the name, unless overridden.
*/}}
{{- define "microservice.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := include "microservice.name" . -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "microservice.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Standard labels (k8s recommended). The version label tracks the image tag,
not the chart: the chart version is the same for every workload.
*/}}
{{- define "microservice.labels" -}}
helm.sh/chart: {{ include "microservice.chart" . }}
{{ include "microservice.selectorLabels" . }}
{{- with .Values.image.tag }}
app.kubernetes.io/version: {{ . | trunc 63 | trimSuffix "-" | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.partOf }}
app.kubernetes.io/part-of: {{ . }}
{{- end }}
{{- with .Values.component }}
app.kubernetes.io/component: {{ . }}
{{- end }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "microservice.selectorLabels" -}}
app.kubernetes.io/name: {{ include "microservice.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Service account name to use.
*/}}
{{- define "microservice.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "microservice.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/*
Image reference: repository[:tag][@digest]. There is no appVersion to fall
back to, so at least one of tag/digest is required.
*/}}
{{- define "microservice.image" -}}
{{- $repo := required "image.repository is required" .Values.image.repository -}}
{{- if not (or .Values.image.tag .Values.image.digest) -}}
{{- fail "image.tag or image.digest is required" -}}
{{- end -}}
{{- $repo -}}
{{- with .Values.image.tag }}:{{ . }}{{ end -}}
{{- with .Values.image.digest }}@{{ . }}{{ end -}}
{{- end -}}

{{/*
Container `env` and `envFrom` blocks, built from env, extraEnv and
extraEnvFrom. Empty when none is set.

Stable: meant for containers declared in extraObjects (migration Jobs,
CronJobs) so they get exactly the configuration of the main container:
  {{- include "microservice.containerEnv" . | nindent <container indent> }}
*/}}
{{- define "microservice.containerEnv" -}}
{{- include "microservice.containerEnv.blocks" . | trim -}}
{{- end -}}

{{- define "microservice.containerEnv.blocks" }}
{{- if or .Values.env .Values.extraEnv }}
env:
  {{- /* Plain non-sensitive env, sorted for determinism */}}
  {{- range $k, $v := .Values.env }}
  - name: {{ $k }}
    value: {{ $v | quote }}
  {{- end }}
  {{- with .Values.extraEnv }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- end }}
{{- with .Values.extraEnvFrom }}
envFrom:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/*
Probe body. Takes a probe values block; `spec` is used verbatim when set
(exec, grpc, tcpSocket), otherwise an httpGet probe is built from `path`.
Timing fields are emitted only when present, so 0 is preserved.
*/}}
{{- define "microservice.probe" -}}
{{- if .spec -}}
{{ toYaml .spec }}
{{- else -}}
httpGet:
  path: {{ required "probe path is required when spec is not set" .path }}
  port: {{ .port | default "http" }}
{{- range $f := list "initialDelaySeconds" "periodSeconds" "timeoutSeconds" "successThreshold" "failureThreshold" }}
{{- if hasKey $ $f }}
{{ $f }}: {{ index $ $f }}
{{- end }}
{{- end }}
{{- end -}}
{{- end -}}

{{/*
Fail early on combinations that would render broken manifests.
*/}}
{{- define "microservice.validate" -}}
{{- if and (not .Values.service.enabled) .Values.httpRoute.enabled -}}
{{- fail "httpRoute.enabled requires service.enabled" -}}
{{- end -}}
{{- if and (not .Values.service.enabled) .Values.serviceMonitor.enabled -}}
{{- fail "serviceMonitor.enabled requires service.enabled" -}}
{{- end -}}
{{- if eq .Values.kind "StatefulSet" -}}
{{- if .Values.strategy -}}
{{- fail "strategy is for Deployments: use statefulSet.updateStrategy" -}}
{{- end -}}
{{- /* A pod's controller-revision-hash label is <name>-<10 chars>, at most 63. */ -}}
{{- if gt (len (include "microservice.fullname" .)) 52 -}}
{{- fail "kind StatefulSet requires a fullname of at most 52 characters" -}}
{{- end -}}
{{- if and .Values.statefulSet.readyService (not .Values.containerPort) -}}
{{- fail "statefulSet.readyService requires containerPort" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
"true" when the workload sets its replicas: not when the chart's HPA scales it,
nor when replicaCount is null (an autoscaler from outside the chart, such as
KEDA's ScaledObject, owns them, and a sync would otherwise reset them).
*/}}
{{- define "microservice.replicas" -}}
{{- if and (not .Values.autoscaling.enabled) (not (kindIs "invalid" .Values.replicaCount)) -}}
true
{{- end -}}
{{- end }}

{{/*
Headless Services of a StatefulSet: <fullname>-pods governs it (one DNS record
per pod, ready or not), <fullname>-ready lists the ready pods only.
*/}}
{{- define "microservice.podsServiceName" -}}
{{- printf "%s-pods" (include "microservice.fullname" .) -}}
{{- end -}}

{{- define "microservice.readyServiceName" -}}
{{- printf "%s-ready" (include "microservice.fullname" .) -}}
{{- end -}}

{{/*
Pod template, shared by the Deployment and the StatefulSet.
*/}}
{{- define "microservice.podTemplate" -}}
metadata:
  labels:
    {{- include "microservice.selectorLabels" . | nindent 4 }}
    {{- with .Values.component }}
    app.kubernetes.io/component: {{ . }}
    {{- end }}
    {{- with .Values.podLabels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  {{- with .Values.podAnnotations }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  serviceAccountName: {{ include "microservice.serviceAccountName" . }}
  automountServiceAccountToken: {{ .Values.serviceAccount.automount }}
  {{- with .Values.imagePullSecrets }}
  imagePullSecrets:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  securityContext:
    {{- toYaml .Values.podSecurityContext | nindent 4 }}
  {{- with .Values.terminationGracePeriodSeconds }}
  terminationGracePeriodSeconds: {{ . }}
  {{- end }}
  {{- with .Values.initContainers }}
  initContainers:
    {{- tpl (toYaml .) $ | nindent 4 }}
  {{- end }}
  containers:
    - name: {{ include "microservice.name" . }}
      image: {{ include "microservice.image" . | quote }}
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      {{- with .Values.command }}
      command:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.args }}
      args:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- if or .Values.containerPort .Values.extraPorts }}
      ports:
        {{- with .Values.containerPort }}
        - name: http
          containerPort: {{ . }}
          protocol: TCP
        {{- end }}
        {{- with .Values.extraPorts }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      {{- end }}
      {{- with include "microservice.containerEnv" . }}
      {{- . | nindent 6 }}
      {{- end }}
      {{- with .Values.probes.startup }}
      {{- if .enabled }}
      startupProbe:
        {{- include "microservice.probe" . | nindent 8 }}
      {{- end }}
      {{- end }}
      {{- with .Values.probes.liveness }}
      {{- if .enabled }}
      livenessProbe:
        {{- include "microservice.probe" . | nindent 8 }}
      {{- end }}
      {{- end }}
      {{- with .Values.probes.readiness }}
      {{- if .enabled }}
      readinessProbe:
        {{- include "microservice.probe" . | nindent 8 }}
      {{- end }}
      {{- end }}
      {{- with .Values.lifecycle }}
      lifecycle:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      resources:
        {{- toYaml .Values.resources | nindent 8 }}
      securityContext:
        {{- toYaml .Values.securityContext | nindent 8 }}
      {{- with .Values.volumeMounts }}
      volumeMounts:
        {{- toYaml . | nindent 8 }}
      {{- end }}
    {{- with .Values.extraContainers }}
    {{- tpl (toYaml .) $ | nindent 4 }}
    {{- end }}
  {{- with .Values.volumes }}
  volumes:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.nodeSelector }}
  nodeSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.affinity }}
  affinity:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.topologySpreadConstraints }}
  topologySpreadConstraints:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
