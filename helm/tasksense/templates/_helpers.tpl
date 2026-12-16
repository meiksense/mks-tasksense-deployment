{{/*
Shared naming, labels, images, security contexts and the environment — one
definition for the API, the workers and the hook Jobs, so they cannot drift
apart. A Job that migrates with a different DATABASE_URL than the pods use is a
very quiet kind of wrong.
*/}}

{{- define "tasksense.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "tasksense.fullname" -}}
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

{{/*
<fullname>-<suffix>, with the base shortened so the whole name fits: Job names
become a pod label (63 characters at most) and a CronJob adds 11 characters to
its name for every Job (52 at most). Call with (dict "root" $ "suffix" "migrate" "max" 63).
*/}}
{{- define "tasksense.suffixedName" -}}
{{- $max := int (.max | default 63) -}}
{{- $base := include "tasksense.fullname" .root | trunc (int (sub $max (add1 (len .suffix)))) | trimSuffix "-" -}}
{{- printf "%s-%s" $base .suffix -}}
{{- end -}}

{{- define "tasksense.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* The version actually deployed (image.tag wins over appVersion). */}}
{{- define "tasksense.appVersion" -}}
{{- .Values.image.tag | default .Chart.AppVersion | toString -}}
{{- end -}}

{{/*
Metadata labels. Call with (dict "root" $ "component" "api").
*/}}
{{- define "tasksense.labels" -}}
helm.sh/chart: {{ include "tasksense.chart" .root }}
app.kubernetes.io/name: {{ include "tasksense.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/version: {{ include "tasksense.appVersion" .root | trunc 63 | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: tasksense
{{- with .component }}
app.kubernetes.io/component: {{ . }}
{{- end }}
{{- with .root.Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/*
The API Deployment's selector. It is immutable on a Deployment and the previous
version's chart 1.0 shipped exactly these two labels, so they stay as they are
— changing them would make `helm upgrade` from it fail with "field is
immutable".
*/}}
{{- define "tasksense.selectorLabels" -}}
app.kubernetes.io/name: {{ include "tasksense.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* API pod labels: the selector plus component/part-of. The Service selects on component=api too. */}}
{{- define "tasksense.apiPodLabels" -}}
{{ include "tasksense.selectorLabels" . }}
app.kubernetes.io/component: api
app.kubernetes.io/part-of: tasksense
{{- end -}}

{{/*
Every other pod (worker, migration, backups, helm test) gets a DIFFERENT
app.kubernetes.io/name, so it can never match the API's two-label selector:
otherwise the Service would send user traffic to a migration pod, and
`kubectl logs deploy/tasksense` could print the worker's log.
Call with (dict "root" $ "component" "worker").
*/}}
{{- define "tasksense.componentSelectorLabels" -}}
app.kubernetes.io/name: {{ printf "%s-%s" (include "tasksense.name" .root) .component | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
{{- end -}}

{{- define "tasksense.componentPodLabels" -}}
{{ include "tasksense.componentSelectorLabels" . }}
app.kubernetes.io/component: {{ .component }}
app.kubernetes.io/part-of: tasksense
{{- end -}}

{{/* ── Names ─────────────────────────────────────────────────────────────── */}}

{{- define "tasksense.configMapName" -}}
{{- printf "%s-env" (include "tasksense.fullname" .) -}}
{{- end -}}

{{- define "tasksense.secretName" -}}
{{- default (printf "%s-secrets" (include "tasksense.fullname" .)) .Values.existingSecret -}}
{{- end -}}

{{/*
Hook-time copies. Helm creates pre-install/pre-upgrade hooks BEFORE the
release's ordinary resources, so a hook Job that referenced the release's own
ConfigMap, Secret, certificate ConfigMap, pull secret or ServiceAccount would
wait forever for an object that does not exist yet (on a first install). The
hook Jobs therefore use short-lived copies (templates/hook-resources.yaml),
deleted once the hooks finish. Anything the operator supplies (existingSecret,
certs.existing*, a pre-created ServiceAccount) already exists and is used as is.
*/}}
{{- define "tasksense.hookName" -}}
{{- include "tasksense.suffixedName" (dict "root" . "suffix" "hook") -}}
{{- end -}}

{{- define "tasksense.hookSecretName" -}}
{{- if .Values.existingSecret -}}
{{- .Values.existingSecret -}}
{{- else -}}
{{- include "tasksense.suffixedName" (dict "root" . "suffix" "hook-secrets") -}}
{{- end -}}
{{- end -}}

{{- define "tasksense.hookConfigMapName" -}}
{{- include "tasksense.suffixedName" (dict "root" . "suffix" "hook-env") -}}
{{- end -}}

{{- define "tasksense.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "tasksense.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "tasksense.hookServiceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- include "tasksense.hookName" . -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* (dict "root" $ "hook" true) */}}
{{- define "tasksense.registrySecretName" -}}
{{- if .hook -}}
{{- include "tasksense.suffixedName" (dict "root" .root "suffix" "hook-registry") -}}
{{- else -}}
{{- include "tasksense.suffixedName" (dict "root" .root "suffix" "registry") -}}
{{- end -}}
{{- end -}}

{{- define "tasksense.dataClaimName" -}}
{{- .Values.persistence.existingClaim | default (printf "%s-data" (include "tasksense.fullname" .)) -}}
{{- end -}}

{{- define "tasksense.backupClaimName" -}}
{{- .Values.backup.persistence.existingClaim | default (printf "%s-backups" (include "tasksense.fullname" .)) -}}
{{- end -}}

{{/* ── Images ────────────────────────────────────────────────────────────── */}}

{{/*
Image reference with the air-gap registry override.
Call with (dict "root" $ "image" .Values.image "default" "<tag>").
With global.imageRegistry set, the source registry HOST is replaced and the
repository path kept (registry.meiksense.com/tasksense/mks-tasksense -> <reg>/tasksense/mks-tasksense);
plain Docker Hub names gain library/ (postgres -> <reg>/library/postgres). This is the
rule scripts/helm-airgap-load.sh retags with — change both or neither.
*/}}
{{- define "tasksense.imageRef" -}}
{{- $reg := trimSuffix "/" (toString (.root.Values.global.imageRegistry | default "")) -}}
{{- $repo := .image.repository -}}
{{- if $reg -}}
{{- if contains "/" $repo -}}
{{- if regexMatch "^[^/]+[.:][^/]+/" $repo -}}
{{- $repo = printf "%s/%s" $reg (regexReplaceAll "^[^/]+/" $repo "") -}}
{{- else -}}
{{- $repo = printf "%s/%s" $reg $repo -}}
{{- end -}}
{{- else -}}
{{- $repo = printf "%s/library/%s" $reg $repo -}}
{{- end -}}
{{- end -}}
{{- if .image.digest -}}
{{- printf "%s@%s" $repo .image.digest -}}
{{- else -}}
{{- printf "%s:%s" $repo (toString (.image.tag | default .default)) -}}
{{- end -}}
{{- end -}}

{{- define "tasksense.image" -}}
{{- include "tasksense.imageRef" (dict "root" . "image" .Values.image "default" .Chart.AppVersion) -}}
{{- end -}}

{{/* pg_dump for the nightly and pre-upgrade dumps. */}}
{{- define "tasksense.backupImage" -}}
{{- include "tasksense.imageRef" (dict "root" . "image" .Values.backup.image "default" "17-alpine") -}}
{{- end -}}

{{/* mongodump for the previous version's backup before an upgrade from it. */}}
{{- define "tasksense.v1MongoImage" -}}
{{- include "tasksense.imageRef" (dict "root" . "image" (.Values.upgrade.mongoImage | default dict) "default" "7") -}}
{{- end -}}

{{/*
imagePullSecrets block. (dict "root" $ "hook" bool) — hook pods use the hook
copy of the chart-rendered registry secret.
*/}}
{{- define "tasksense.imagePullSecrets" -}}
{{- $names := list -}}
{{- range .root.Values.imagePullSecrets -}}
{{- if kindIs "string" . -}}
{{- $names = append $names . -}}
{{- else if and (kindIs "map" .) .name -}}
{{- $names = append $names .name -}}
{{- end -}}
{{- end -}}
{{- if .root.Values.imageCredentials.create -}}
{{- $names = append $names (include "tasksense.registrySecretName" (dict "root" .root "hook" .hook)) -}}
{{- end -}}
{{- if $names }}
imagePullSecrets:
{{- range uniq $names }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "tasksense.dockerconfigjson" -}}
{{- $c := .Values.imageCredentials -}}
{{- $auth := printf "%s:%s" $c.username $c.password | b64enc -}}
{{- dict "auths" (dict $c.registry (dict "username" $c.username "password" $c.password "auth" $auth)) | toJson -}}
{{- end -}}

{{/* ── Security posture ──────────────────────────────────────────────────── */}}

{{/*
OpenShift detection: the route.openshift.io API is present on the target
cluster (helm install/upgrade sees the real API groups; bare `helm template`
does not, unless --api-versions route.openshift.io/v1). openshift.enabled
forces it either way. Returns "true" or "".
*/}}
{{- define "tasksense.isOpenShift" -}}
{{- $forced := toString .Values.openshift.enabled -}}
{{- if eq $forced "true" -}}
true
{{- else if eq $forced "false" -}}
{{- else if .Capabilities.APIVersions.Has "route.openshift.io/v1" -}}
true
{{- end -}}
{{- end -}}

{{/*
Pod security context — two postures from one helper.
  OpenShift:  nothing pinned. restricted-v2 assigns a uid, gid 0 and an fsGroup
              from the namespace's range; a pod that names its own is rejected.
  Kubernetes: the kubelet cannot prove runAsNonRoot without a numeric uid, so
              the image's uid is pinned, with an fsGroup that makes the volume
              writable.
Call with (dict "root" $ "overrides" <map> "uid" 1001 "gid" nil "fsGroup" 1001).
*/}}
{{- define "tasksense.podSecurityContext" -}}
{{- $o := .overrides | default dict -}}
securityContext:
  runAsNonRoot: true
  seccompProfile:
    type: RuntimeDefault
  fsGroupChangePolicy: OnRootMismatch
  {{- if not (include "tasksense.isOpenShift" .root) }}
  runAsUser: {{ hasKey $o "runAsUser" | ternary (get $o "runAsUser") .uid }}
  {{- $gid := hasKey $o "runAsGroup" | ternary (get $o "runAsGroup") .gid }}
  {{- if not (kindIs "invalid" $gid) }}
  runAsGroup: {{ $gid }}
  {{- end }}
  fsGroup: {{ hasKey $o "fsGroup" | ternary (get $o "fsGroup") .fsGroup }}
  {{- else if hasKey $o "fsGroup" }}
  fsGroup: {{ get $o "fsGroup" }}
  {{- end }}
{{- end -}}

{{- define "tasksense.appPodSecurityContext" -}}
{{- include "tasksense.podSecurityContext" (dict "root" . "overrides" .Values.podSecurityContext "uid" 1001 "gid" nil "fsGroup" 1001) -}}
{{- end -}}

{{/* The postgres image's alpine user is uid/gid 70. */}}
{{- define "tasksense.backupPodSecurityContext" -}}
{{- include "tasksense.podSecurityContext" (dict "root" . "overrides" .Values.backup.podSecurityContext "uid" 70 "gid" 70 "fsGroup" 70) -}}
{{- end -}}

{{/* The mongo image's mongodb user (the previous version's backup pods). */}}
{{- define "tasksense.v1MongoPodSecurityContext" -}}
{{- include "tasksense.podSecurityContext" (dict "root" . "overrides" .Values.backup.podSecurityContext "uid" 999 "gid" 999 "fsGroup" 999) -}}
{{- end -}}

{{- define "tasksense.containerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  runAsNonRoot: true
  privileged: false
  capabilities:
    drop:
      - ALL
{{- end -}}

{{/* ── Value coercion ────────────────────────────────────────────────────── */}}

{{/*
A value as an environment string. Helm reads every number in a values FILE as
float64 and would render 1000000 as "1e+06"; whole numbers are printed as
integers instead. YAML 1.1 also reads an unquoted on/off as a boolean, so
booleans pass through as "true"/"false" here and onOff below maps them back.
*/}}
{{- define "tasksense.str" -}}
{{- if kindIs "float64" . -}}
{{- if eq (floor .) . -}}{{- int64 . -}}{{- else -}}{{- . -}}{{- end -}}
{{- else if kindIs "invalid" . -}}
{{- else -}}
{{- toString . -}}
{{- end -}}
{{- end -}}

{{- define "tasksense.onOff" -}}
{{- if kindIs "bool" . -}}{{- ternary "on" "off" . -}}{{- else -}}{{- toString . | lower -}}{{- end -}}
{{- end -}}

{{/*
API_DOCS_ENABLED, "true" or "false": config.apiDocsEnabled, else — values
written for an earlier chart — config.swaggerEnabled, its name in the previous version;
neither: false. values.yaml leaves apiDocsEnabled unset (null) so an old key
is still seen and the new one wins when both are set.
*/}}
{{- define "tasksense.apiDocsEnabled" -}}
{{- $c := .Values.config -}}
{{- $on := $c.apiDocsEnabled -}}
{{- if and (kindIs "invalid" $on) (hasKey $c "swaggerEnabled") -}}{{- $on = $c.swaggerEnabled -}}{{- end -}}
{{- ternary "true" "false" (eq (toString $on) "true") -}}
{{- end -}}

{{/* A list, or a comma-separated string, as a CSV string. */}}
{{- define "tasksense.csv" -}}
{{- if kindIs "slice" . -}}
{{- join "," . -}}
{{- else -}}
{{- toString (. | default "") -}}
{{- end -}}
{{- end -}}

{{/* Kubernetes quantity (50Gi, 512Mi, 2G, 1073741824) -> bytes. */}}
{{- define "tasksense.toBytes" -}}
{{- $q := toString . -}}
{{- if hasSuffix "Ti" $q -}}{{- mulf (trimSuffix "Ti" $q | float64) 1099511627776 | int64 -}}
{{- else if hasSuffix "Gi" $q -}}{{- mulf (trimSuffix "Gi" $q | float64) 1073741824 | int64 -}}
{{- else if hasSuffix "Mi" $q -}}{{- mulf (trimSuffix "Mi" $q | float64) 1048576 | int64 -}}
{{- else if hasSuffix "Ki" $q -}}{{- mulf (trimSuffix "Ki" $q | float64) 1024 | int64 -}}
{{- else if hasSuffix "T" $q -}}{{- mulf (trimSuffix "T" $q | float64) 1000000000000 | int64 -}}
{{- else if hasSuffix "G" $q -}}{{- mulf (trimSuffix "G" $q | float64) 1000000000 | int64 -}}
{{- else if hasSuffix "M" $q -}}{{- mulf (trimSuffix "M" $q | float64) 1000000 | int64 -}}
{{- else if hasSuffix "k" $q -}}{{- mulf (trimSuffix "k" $q | float64) 1000 | int64 -}}
{{- else -}}{{- $q | float64 | int64 -}}
{{- end -}}
{{- end -}}

{{/* nginx size (21g, 25m, 512k, 0 = unlimited) -> bytes. */}}
{{- define "tasksense.nginxBytes" -}}
{{- $q := lower (toString .) -}}
{{- if hasSuffix "g" $q -}}{{- mulf (trimSuffix "g" $q | float64) 1073741824 | int64 -}}
{{- else if hasSuffix "m" $q -}}{{- mulf (trimSuffix "m" $q | float64) 1048576 | int64 -}}
{{- else if hasSuffix "k" $q -}}{{- mulf (trimSuffix "k" $q | float64) 1024 | int64 -}}
{{- else -}}{{- $q | float64 | int64 -}}
{{- end -}}
{{- end -}}

{{/* The origin (scheme://host[:port]) and the host of appUrl. */}}
{{- define "tasksense.appOrigin" -}}
{{- regexFind "^[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]+" (toString .Values.appUrl) -}}
{{- end -}}

{{- define "tasksense.appHost" -}}
{{- $o := include "tasksense.appOrigin" . -}}
{{- regexReplaceAll ":[0-9]+$" (regexReplaceAll "^[^:]+://" $o "") "" -}}
{{- end -}}

{{/* ── Topology ──────────────────────────────────────────────────────────── */}}

{{/*
Redis is configured: one of its connection settings is set. Kept from the
previous version; TaskSense does not use Redis (the values still render into REDIS_* and
the NetworkPolicy's egress rule). "true" or "".
*/}}
{{- define "tasksense.redisConfigured" -}}
{{- $r := .Values.redis | default dict -}}
{{- if or $r.url (and $r.existingSecret $r.existingSecretKey) (include "tasksense.csv" $r.sentinels) (include "tasksense.csv" $r.clusterNodes) -}}true{{- end -}}
{{- end -}}

{{/* More than one API process at a time, by count or by HPA. "true" or "". */}}
{{- define "tasksense.multiApi" -}}
{{- $as := .Values.autoscaling | default dict -}}
{{- if or (gt (int (.Values.replicaCount | default 0)) 1) (and (kindIs "map" $as) (eq (toString (index $as "enabled")) "true")) -}}true{{- end -}}
{{- end -}}

{{- define "tasksense.autoscaling" -}}
{{- $as := .Values.autoscaling | default dict -}}
{{- if and (kindIs "map" $as) (eq (toString (index $as "enabled")) "true") -}}true{{- end -}}
{{- end -}}

{{/*
The API Deployment's strategy, resolved: Recreate or RollingUpdate.
strategy.type names it; empty or "auto" (the default) picks RollingUpdate
wherever a new API pod can serve beside the old one for the length of a
rollout, and Recreate everywhere else. Two TaskSense processes share all their
state through PostgreSQL, so that needs only a persistent volume both can
mount: ReadWriteMany, or ReadWriteOnce with the new pod on the volume's node
(tasksense.dataNodeAffinityTerm).
*/}}
{{- define "tasksense.strategyType" -}}
{{- $raw := dig "type" "" (.Values.strategy | default dict) -}}
{{- $type := "" -}}
{{- if $raw -}}{{- $type = toString $raw -}}{{- end -}}
{{- if and $type (ne $type "auto") -}}
{{- $type -}}
{{- else if and (eq (toString .Values.persistence.enabled) "true") (has (toString .Values.persistence.accessMode) (list "ReadWriteMany" "ReadWriteOnce")) -}}
RollingUpdate
{{- else -}}
Recreate
{{- end -}}
{{- end -}}

{{- define "tasksense.rollingUpdate" -}}
{{- if eq (include "tasksense.strategyType" .) "RollingUpdate" -}}true{{- end -}}
{{- end -}}

{{/*
The required pod-affinity term that keeps the API on the node that holds a
ReadWriteOnce data volume, or "" when the volume is not ReadWriteOnce.

Such a volume attaches to one node, and every pod mounting it must run there.
Two moments put the API pod somewhere else without this term: the new pod of
a rolling update, which starts while the old one still holds the volume, and
the new pod of a Recreate, which starts while the sync and automation workers
still hold it. Either then waits on "Multi-Attach error" and the API never
comes up. The term names the pods of this release that mount the volume, by
release and component (the workers carry a name label of their own). On a
fresh install none run yet, and a pod matching its own term is scheduled
anyway, so the first one goes wherever the scheduler puts it.
*/}}
{{- define "tasksense.dataNodeAffinityTerm" -}}
{{- if and (eq (toString .Values.persistence.enabled) "true") (eq (toString .Values.persistence.accessMode) "ReadWriteOnce") -}}
labelSelector:
  matchLabels:
    app.kubernetes.io/instance: {{ .Release.Name }}
    app.kubernetes.io/part-of: tasksense
  matchExpressions:
    - key: app.kubernetes.io/component
      operator: In
      values: [api, sync, automation]
topologyKey: kubernetes.io/hostname
{{- end -}}
{{- end -}}

{{/*
The preStop drain: whenever a stopping API pod has a peer that keeps serving —
more than one pod, or a rolling update. "true" or "".
*/}}
{{- define "tasksense.preStop" -}}
{{- if and (or (include "tasksense.multiApi" .) (include "tasksense.rollingUpdate" .)) (gt (int (.Values.preStopSleepSeconds | default 0)) 0) -}}true{{- end -}}
{{- end -}}

{{/* For NOTES: what Redis is, in one line. */}}
{{- define "tasksense.redisSummary" -}}
{{- $r := .Values.redis | default dict -}}
{{- $out := "" -}}
{{- if $r.url -}}
{{- $out = "REDIS_URL (chart Secret)" -}}
{{- else if and $r.existingSecret $r.existingSecretKey -}}
{{- $out = printf "REDIS_URL from Secret %s" $r.existingSecret -}}
{{- else if include "tasksense.csv" $r.sentinels -}}
{{- $out = printf "sentinels %s, master %s" (include "tasksense.csv" $r.sentinels) (toString $r.sentinelName) -}}
{{- else if include "tasksense.csv" $r.clusterNodes -}}
{{- $out = printf "cluster %s" (include "tasksense.csv" $r.clusterNodes) -}}
{{- end -}}
{{- if $out -}}
{{- if eq (toString $r.tls) "true" }}{{ $out = printf "%s, TLS" $out }}{{ end -}}
{{- printf "%s — configured, not used by TaskSense" $out -}}
{{- else -}}
off (not used by TaskSense)
{{- end -}}
{{- end -}}

{{/* ── Environment ───────────────────────────────────────────────────────── */}}

{{/*
The non-secret configuration, as a map rendered into the ConfigMap and its
hook copy. Sorted by toYaml, so the checksum only moves when a value does.
A setting the application treats as "unset" when empty (TRUST_PROXY, every
REDIS_*) is left out rather than rendered empty.
*/}}
{{- define "tasksense.configData" -}}
{{- $c := .Values.config -}}
{{- $db := $c.database | default dict -}}
{{- $d := dict -}}
{{- $_ := set $d "DEPLOYMENT_MODE" "onprem" -}}
{{- $_ := set $d "APP_ENV" "production" -}}
{{- $_ := set $d "PORT" "3000" -}}
{{- $_ := set $d "LOG_FORMAT" (toString .Values.logging.format) -}}
{{- $_ := set $d "LOG_LEVEL" (toString .Values.logging.level) -}}
{{- $_ := set $d "STORAGE_LOCAL_ROOT" "/app/data/uploads" -}}
{{- $_ := set $d "BACKUP_DIR" "/app/data/backups" -}}
{{- if .Values.appUrl -}}
{{- $_ := set $d "APP_URL" (trimSuffix "/" (toString .Values.appUrl)) -}}
{{- $origins := list (include "tasksense.appOrigin" .) -}}
{{- $extra := include "tasksense.csv" $c.corsAllowedOrigins -}}
{{- if $extra -}}{{- $origins = append $origins $extra -}}{{- end -}}
{{- $_ := set $d "CORS_ALLOWED_ORIGINS" (join "," $origins) -}}
{{- end -}}
{{- with .Values.firstAdminEmail -}}
{{- $_ := set $d "FIRST_ADMIN_EMAIL" (toString .) -}}
{{- end -}}
{{- $_ := set $d "DB_MAX_CONNS" (include "tasksense.str" ($db.maxConns | default 20)) -}}
{{- $_ := set $d "DB_MIN_CONNS" (include "tasksense.str" (hasKey $db "minConns" | ternary $db.minConns 2)) -}}
{{- $_ := set $d "DB_STATEMENT_TIMEOUT" (include "tasksense.str" ($db.statementTimeout | default "30s")) -}}
{{- $_ := set $d "DB_CONNECT_TIMEOUT" (include "tasksense.str" ($db.connectTimeout | default "30s")) -}}
{{- $_ := set $d "SESSION_TTL_HOURS" (include "tasksense.str" $c.sessionTtlHours) -}}
{{- $_ := set $d "API_DOCS_ENABLED" (include "tasksense.apiDocsEnabled" .) -}}
{{- $_ := set $d "OWNER_EMAILS" (include "tasksense.csv" $c.ownerEmails) -}}
{{- $_ := set $d "AGENT_DISPATCHER" (include "tasksense.onOff" $c.agentDispatcher) -}}
{{- $_ := set $d "EGRESS_ALLOWLIST" (include "tasksense.csv" $c.egressAllowlist) -}}
{{- with include "tasksense.str" $c.trustProxy }}{{ $_ := set $d "TRUST_PROXY" . }}{{ end -}}
{{- with .Values.redis -}}
{{- with include "tasksense.csv" .sentinels }}{{ $_ := set $d "REDIS_SENTINELS" . }}{{ end -}}
{{- with .sentinelName }}{{ $_ := set $d "REDIS_SENTINEL_NAME" (toString .) }}{{ end -}}
{{- with include "tasksense.csv" .clusterNodes }}{{ $_ := set $d "REDIS_CLUSTER_NODES" . }}{{ end -}}
{{- with .username }}{{ $_ := set $d "REDIS_USERNAME" (toString .) }}{{ end -}}
{{- if eq (toString .tls) "true" }}{{ $_ := set $d "REDIS_TLS" "true" }}{{ end -}}
{{- with .keyPrefix }}{{ $_ := set $d "REDIS_KEY_PREFIX" (toString .) }}{{ end -}}
{{- end -}}
{{- $_ := set $d "STORAGE_MAX_FILE_MB" (include "tasksense.str" $c.storageMaxFileMb) -}}
{{- $_ := set $d "STORAGE_MAX_VIDEO_FILE_MB" (include "tasksense.str" $c.storageMaxVideoFileMb) -}}
{{- $_ := set $d "STATE_TASK_LIMIT" (include "tasksense.str" $c.stateTaskLimit) -}}
{{- $_ := set $d "REPORTS_MAX_TASKS" (include "tasksense.str" $c.reportsMaxTasks) -}}
{{- $_ := set $d "AUTOMATION_PROCESSING_MINUTES_PER_12H" (include "tasksense.str" $c.automationProcessingMinutesPer12h) -}}
{{- $_ := set $d "METRICS_ENABLED" (ternary "true" "false" (eq (toString .Values.metrics.enabled) "true")) -}}
{{- with $c.oidc -}}
{{- with .issuer }}{{ $_ := set $d "OIDC_ISSUER" (toString .) }}{{ end -}}
{{- with .clientId }}{{ $_ := set $d "OIDC_CLIENT_ID" (toString .) }}{{ end -}}
{{- with .redirectUri }}{{ $_ := set $d "OIDC_REDIRECT_URI" (toString .) }}{{ end -}}
{{- with .label }}{{ $_ := set $d "OIDC_LABEL" (toString .) }}{{ end -}}
{{- end -}}
{{- if and $c.smtp $c.smtp.host -}}
{{- $_ := set $d "SMTP_HOST" (toString $c.smtp.host) -}}
{{- $_ := set $d "SMTP_PORT" (include "tasksense.str" ($c.smtp.port | default 587)) -}}
{{- $_ := set $d "SMTP_SECURE" (ternary "true" "false" (eq (toString $c.smtp.secure) "true")) -}}
{{- if eq (toString $c.smtp.ignoreTls) "true" }}{{ $_ := set $d "SMTP_IGNORE_TLS" "true" }}{{ end -}}
{{- if eq (toString $c.smtp.tlsRejectUnauthorized) "false" }}{{ $_ := set $d "SMTP_TLS_REJECT_UNAUTHORIZED" "false" }}{{ end -}}
{{- with $c.smtp.user }}{{ $_ := set $d "SMTP_USER" (toString .) }}{{ end -}}
{{- end -}}
{{- with $c.emailFrom }}{{ $_ := set $d "EMAIL_FROM" (toString .) }}{{ end -}}
{{- if include "tasksense.fromV1" . -}}
{{- $_ := set $d "MONGODB_DB" (toString (.Values.upgrade.mongodbDatabase | default "tasksense")) -}}
{{- end -}}
{{- range $k, $v := .Values.extraEnv -}}
{{- $_ := set $d $k (include "tasksense.str" $v) -}}
{{- end -}}
{{- toYaml $d -}}
{{- end -}}

{{/* The chart-managed secret values (only without existingSecret). */}}
{{- define "tasksense.secretData" -}}
{{- $c := .Values.config -}}
{{- $d := dict "DATABASE_URL" (toString .Values.databaseUrl) "STORAGE_SECRET" (toString .Values.storageSecret) -}}
{{- /* The previous version's database, for the upgrade's mongodump and import: upgrade.mongodbUri, or its own mongodbUri left in its values file. */ -}}
{{- $v1uri := or .Values.upgrade.mongodbUri .Values.mongodbUri -}}
{{- if and (include "tasksense.fromV1" .) $v1uri }}{{ $_ := set $d "MONGODB_URI" (toString $v1uri) }}{{ end -}}
{{- with .Values.licenseKey }}{{ $_ := set $d "LICENSE_KEY" (toString .) }}{{ end -}}
{{- if and .Values.metrics.enabled .Values.metrics.token }}{{ $_ := set $d "METRICS_TOKEN" (toString .Values.metrics.token) }}{{ end -}}
{{- if and $c.oidc $c.oidc.clientSecret }}{{ $_ := set $d "OIDC_CLIENT_SECRET" (toString $c.oidc.clientSecret) }}{{ end -}}
{{- if and $c.smtp $c.smtp.pass }}{{ $_ := set $d "SMTP_PASS" (toString $c.smtp.pass) }}{{ end -}}
{{- with .Values.redis -}}
{{- with .url }}{{ $_ := set $d "REDIS_URL" (toString .) }}{{ end -}}
{{- with .password }}{{ $_ := set $d "REDIS_PASSWORD" (toString .) }}{{ end -}}
{{- with .sentinelPassword }}{{ $_ := set $d "REDIS_SENTINEL_PASSWORD" (toString .) }}{{ end -}}
{{- end -}}
{{- toYaml $d -}}
{{- end -}}

{{/*
Per-process environment. These are explicit `env` entries on purpose: an
explicit entry wins over every envFrom source, so neither a Secret nor an
extraEnvFrom can switch task execution on or change a process's role.
Call with (dict "root" $ "role" "api|worker|sync|automation|migrate|import" "heapMb" <n>).
*/}}
{{- define "tasksense.processEnv" -}}
{{- $root := .root -}}
- name: TMPDIR
  # Upload staging. On the data volume: shared by the API and the workers, and
  # large — /tmp itself stays a small emptyDir.
  value: /app/data/tmp
- name: AGENT_EXECUTOR
  value: "off"
- name: MIGRATE_ON_START
  # The migration Job applies them; with it off, every process migrates at
  # boot (the migrator's advisory lock keeps it to one at a time).
  value: {{ ternary "false" "true" (eq (toString $root.Values.migrations.enabled) "true") | quote }}
{{- if .heapMb }}
- name: GOMEMLIMIT
  value: {{ printf "%dMiB" (int .heapMb) | quote }}
{{- end }}
{{- if eq .role "api" }}
- name: WORKER_ROLE
  value: {{ ternary "api" "all" (eq (toString $root.Values.worker.enabled) "true") | quote }}
- name: JIRA_SYNC_RUNNER
  value: {{ ternary "external" "inline" (eq (toString $root.Values.jiraSync.enabled) "true") | quote }}
{{- else if eq .role "worker" }}
- name: WORKER_ROLE
  value: worker
- name: AUTOMATION_WORKER_PORT
  value: {{ int $root.Values.worker.port | quote }}
{{- else if eq .role "sync" }}
- name: WORKER_ROLE
  value: sync
- name: SYNC_WORKER_PORT
  value: {{ int $root.Values.jiraSync.port | quote }}
{{- else if eq .role "assistant" }}
- name: WORKER_ROLE
  value: assistant
{{- else if eq .role "automation" }}
- name: WORKER_ROLE
  value: automation
- name: AUTOMATION_WORKER_PORT
  value: {{ int $root.Values.automationWorker.port | quote }}
{{- end }}
{{- /* Every process agrees on where the rules run: with the automation worker
       on, the others leave the automation queue to it. */}}
{{- $aw := $root.Values.automationWorker | default dict }}
- name: AUTOMATION_RUNNER
  value: {{ ternary "external" "inline" (eq (toString $aw.enabled) "true") | quote }}
{{- /* Redis from a Secret the operator manages, as the previous version
       rendered it. TaskSense does not use it; kept so that version's values
       file renders unchanged. */}}
{{- $redis := $root.Values.redis | default dict }}
{{- if $redis.existingSecret }}
{{- if $redis.existingSecretKey }}
- name: REDIS_URL
  valueFrom:
    secretKeyRef:
      name: {{ $redis.existingSecret }}
      key: {{ $redis.existingSecretKey }}
{{- end }}
{{- if $redis.existingSecretPasswordKey }}
- name: REDIS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ $redis.existingSecret }}
      key: {{ $redis.existingSecretPasswordKey }}
{{- end }}
{{- end }}
{{- if include "tasksense.hasCerts" $root }}
- name: SSL_CERT_DIR
  # Every certificate under /certs is trusted in addition to the system roots.
  value: /certs
{{- end }}
{{- end -}}

{{/* envFrom: (dict "root" $ "hook" bool). Secret first, ConfigMap after it, extras last. */}}
{{- define "tasksense.envFrom" -}}
envFrom:
  - secretRef:
      name: {{ ternary (include "tasksense.hookSecretName" .root) (include "tasksense.secretName" .root) (eq (toString .hook) "true") }}
  - configMapRef:
      name: {{ ternary (include "tasksense.hookConfigMapName" .root) (include "tasksense.configMapName" .root) (eq (toString .hook) "true") }}
{{- with .root.Values.extraEnvFrom }}
{{ toYaml . | indent 2 }}
{{- end }}
{{- end -}}

{{/* Restarts the pods when configuration rendered by the chart changes. */}}
{{- define "tasksense.configChecksum" -}}
{{- $parts := list (include "tasksense.configData" .) (toYaml .Values.certs) -}}
{{- if not .Values.existingSecret -}}
{{- $parts = append $parts (include "tasksense.secretData" .) -}}
{{- end -}}
{{- join "\n---\n" $parts | sha256sum -}}
{{- end -}}

{{/* ── Volumes ───────────────────────────────────────────────────────────── */}}

{{- define "tasksense.hasCerts" -}}
{{- if or .Values.certs.existingConfigMap .Values.certs.existingSecret .Values.certs.files -}}true{{- end -}}
{{- end -}}

{{/* One projected /certs volume. (dict "root" $ "hook" bool) */}}
{{- define "tasksense.certsVolume" -}}
{{- $root := .root -}}
{{- if include "tasksense.hasCerts" $root }}
- name: certs
  projected:
    defaultMode: 0444
    sources:
      {{- if $root.Values.certs.files }}
      - configMap:
          name: {{ include "tasksense.suffixedName" (dict "root" $root "suffix" (ternary "hook-certs" "certs" (eq (toString .hook) "true"))) }}
      {{- end }}
      {{- with $root.Values.certs.existingConfigMap }}
      - configMap:
          name: {{ . }}
      {{- end }}
      {{- with $root.Values.certs.existingSecret }}
      - secret:
          name: {{ . }}
      {{- end }}
{{- end }}
{{- end -}}

{{- define "tasksense.certsMount" -}}
{{- if include "tasksense.hasCerts" . }}
- name: certs
  mountPath: /certs
  readOnly: true
{{- end }}
{{- end -}}

{{/*
The data volume for the API and the worker: the claim, or an emptyDir when
persistence is off (trials only — files go with the pod).
*/}}
{{- define "tasksense.dataVolume" -}}
- name: data
{{- if .Values.persistence.enabled }}
  persistentVolumeClaim:
    claimName: {{ include "tasksense.dataClaimName" . }}
{{- else }}
  emptyDir:
    sizeLimit: {{ .Values.persistence.size }}
{{- end }}
{{- end -}}

{{/*
The dump script shared by the nightly CronJob and the pre-upgrade Job:
pg_dump in its custom format (compressed; pg_restore restores it object by
object). POSIX sh — the postgres:*-alpine image has busybox. DATABASE_URL
carries the password, so it is split here: the password goes to PGPASSWORD
(the environment), the URL without credentials to pg_dump — never the
password on a command line, where `ps` on the node would show it.
*/}}
{{- define "tasksense.dumpScript" -}}
set -eu
umask 077
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="${BACKUP_PREFIX}-${STAMP}"
OUT="/backups/${NAME}.dump"
PART="${OUT}.partial"
trap 'rm -f "${PART}"' EXIT

u="${DATABASE_URL}"; unset DATABASE_URL
scheme="${u%%://*}"; rest="${u#*://}"; cred=""
case "${rest%%/*}" in *@*) cred="${rest%%@*}"; rest="${rest#*@}" ;; esac
dec() { printf '%s' "$1" | awk 'function hv(c) { return index("0123456789abcdef", tolower(c)) - 1 }
  { s = $0; out = ""
    while ((i = index(s, "%")) > 0 && i + 2 <= length(s)) {
      a = hv(substr(s, i + 1, 1)); b = hv(substr(s, i + 2, 1))
      if (a < 0 || b < 0) { out = out substr(s, 1, i); s = substr(s, i + 1); continue }
      out = out substr(s, 1, i - 1) sprintf("%c", a * 16 + b); s = substr(s, i + 3)
    }
    printf "%s", out s }'; }
if [ -n "${cred}" ]; then
  PGUSER="$(dec "${cred%%:*}")"; export PGUSER
  case "${cred}" in *:*) PGPASSWORD="$(dec "${cred#*:}")"; export PGPASSWORD ;; esac
fi
URL="${scheme}://${rest}"
DB="${rest#*/}"; DB="${DB%%\?*}"

echo "dumping database ${DB} -> ${OUT}"
pg_dump --format=custom --compress=6 --no-owner --no-privileges --dbname="${URL}" --file="${PART}"

# A dump that is implausibly small is worse than no dump: it looks like a
# backup until the day it is needed. An empty database's dump is a few KB.
SIZE="$(wc -c < "${PART}" | tr -d ' ')"
if [ "${SIZE}" -lt 8192 ]; then
  echo "dump is only ${SIZE} bytes — refusing to keep it" >&2
  exit 1
fi
mv "${PART}" "${OUT}"
printf '{"file":"%s","kind":"%s","engine":"postgresql","format":"pg_dump custom","database":"%s","bytes":%s,"createdAt":"%s","release":"%s","revision":"%s","chartVersion":"%s","appVersion":"%s"}\n' \
  "${NAME}.dump" "${BACKUP_KIND}" "${DB}" "${SIZE}" "${STAMP}" \
  "${RELEASE_NAME}" "${RELEASE_REVISION}" "${CHART_VERSION}" "${APP_VERSION}" > "/backups/${NAME}.dump.json"
echo "wrote ${OUT} (${SIZE} bytes)"

# Retention: the nightly and pre-upgrade dumps alike. The previous version's
# mongodumps on the same claim are left alone — they are what a rollback to it
# restores.
find /backups -maxdepth 1 -type f \( -name 'pgdump-*.dump' -o -name 'pgdump-*.dump.json' -o -name 'pre-upgrade-*.dump' -o -name 'pre-upgrade-*.dump.json' \) \
  -mtime +"${RETENTION_DAYS}" -print -exec rm -f {} \;
{{- end -}}

{{/* Env for the dump containers. (dict "root" $ "hook" bool "kind" "nightly|pre-upgrade" "prefix" "...") */}}
{{- define "tasksense.dumpEnv" -}}
{{- $root := .root -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ ternary (include "tasksense.hookSecretName" $root) (include "tasksense.secretName" $root) (eq (toString .hook) "true") }}
      key: DATABASE_URL
- name: BACKUP_KIND
  value: {{ .kind | quote }}
- name: BACKUP_PREFIX
  value: {{ .prefix | quote }}
- name: RETENTION_DAYS
  value: {{ include "tasksense.str" $root.Values.backup.retentionDays | quote }}
- name: RELEASE_NAME
  value: {{ $root.Release.Name | quote }}
- name: RELEASE_REVISION
  value: {{ $root.Release.Revision | quote }}
- name: CHART_VERSION
  value: {{ $root.Chart.Version | quote }}
- name: APP_VERSION
  value: {{ include "tasksense.appVersion" $root | quote }}
{{- end -}}

{{/*
Whether the pre-upgrade dump runs. It needs the backups claim, which is an
ordinary release resource: it exists on an upgrade only if backup.enabled was
already on in the previous revision. On the upgrade that first turns backups
on, the claim does not exist yet when pre-upgrade hooks run, and a Job
mounting it would sit Pending until the upgrade timed out — so it is skipped
(NOTES says so). Offline rendering (helm template, no cluster) cannot look, so
it renders the Job for review.
*/}}
{{- define "tasksense.preUpgradeBackup" -}}
{{- if and .Values.backup.enabled .Values.migrations.enabled .Values.migrations.backupBeforeUpgrade -}}
{{- $claim := lookup "v1" "PersistentVolumeClaim" .Release.Namespace (include "tasksense.backupClaimName" .) -}}
{{- $api := lookup "apps/v1" "Deployment" .Release.Namespace (include "tasksense.fullname" .) -}}
{{- if or $claim (not $api) -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/* ── Upgrade from the previous version (Node.js + MongoDB) ──────────────── */}}

{{/* upgrade.fromV1 is on. "true" or "". */}}
{{- define "tasksense.fromV1" -}}
{{- $u := .Values.upgrade | default dict -}}
{{- if eq (toString (index $u "fromV1")) "true" -}}true{{- end -}}
{{- end -}}

{{/*
The previous version's mongodump before the upgrade: the script its chart ran,
unchanged in what it writes (pre-v2-mongodump-<stamp>.archive.gz on the backups
claim), so its documented restore applies to it. No retention: it is the way
back.
*/}}
{{- define "tasksense.v1DumpScript" -}}
set -euo pipefail
umask 077
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="pre-v2-mongodump-${STAMP}"
OUT="/backups/${NAME}.archive.gz"
PART="${OUT}.partial"
trap 'rm -f "${PART}" /work/mongodump.yaml' EXIT

uri="${MONGODB_URI}"
scheme="${uri%%://*}"
rest="${uri#*://}"
hosts="${rest%%/*}"
path=""; query=""
if [ "${rest}" != "${hosts}" ]; then
  after="${rest#*/}"
  path="${after%%\?*}"
  case "${after}" in *\?*) query="${after#*\?}" ;; esac
fi
if [ -n "${path}" ] && [ "${path}" != "${MONGODB_DB}" ]; then
  case "&${query}&" in
    *"&authSource="*) ;;
    *) query="${query:+${query}&}authSource=${path}" ;;
  esac
  uri="${scheme}://${hosts}/${query:+?${query}}"
fi
q="'"
printf "uri: '%s'\n" "${uri//${q}/${q}${q}}" > /work/mongodump.yaml

echo "dumping the previous version's database ${MONGODB_DB} -> ${OUT}"
mongodump --config=/work/mongodump.yaml --db="${MONGODB_DB}" --archive="${PART}" --gzip
SIZE="$(wc -c < "${PART}" | tr -d ' ')"
if [ "${SIZE}" -lt 1024 ]; then
  echo "dump is only ${SIZE} bytes — refusing to keep it" >&2
  exit 1
fi
mv "${PART}" "${OUT}"
printf '{"file":"%s","kind":"pre-v2","database":"%s","bytes":%s,"createdAt":"%s","release":"%s","revision":"%s","fromVersion":"%s","toVersion":"%s"}\n' \
  "${NAME}.archive.gz" "${MONGODB_DB}" "${SIZE}" "${STAMP}" "${RELEASE_NAME}" "${RELEASE_REVISION}" "${FROM_VERSION}" "${APP_VERSION}" > "/backups/${NAME}.json"
echo "wrote ${OUT} (${SIZE} bytes)"
{{- end -}}

{{/*
What the live cluster says about this release before the upgrade: the API
Deployment's version label and how many of its pods are ready. Empty offline
(helm template), where nothing can be looked up.
*/}}
{{- define "tasksense.previousVersion" -}}
{{- $api := lookup "apps/v1" "Deployment" .Release.Namespace (include "tasksense.fullname" .) -}}
{{- if $api -}}{{- dig "metadata" "labels" "app.kubernetes.io/version" "" $api -}}{{- end -}}
{{- end -}}

{{- define "tasksense.previousReadyPods" -}}
{{- $api := lookup "apps/v1" "Deployment" .Release.Namespace (include "tasksense.fullname" .) -}}
{{- if $api -}}{{- dig "status" "readyReplicas" 0 $api | int -}}{{- else -}}0{{- end -}}
{{- end -}}

{{/*
The data store of the release this upgrade replaces: "mongodb" for the previous
version of TaskSense (Node.js + MongoDB), "postgresql" for TaskSense 1.1.0 and
later, "" for a first install, offline (helm template), or when nothing tells.

Both lines number their releases — and their charts — 1.1.x, so the version
label cannot say which one runs; the previous version's 1.1.6 is a higher
number than this chart's 1.1.0. The release's ConfigMap (<fullname>-env, the
same name in both charts) can: this chart always writes DB_MAX_CONNS, the
PostgreSQL pool, into it; the previous version's chart always wrote MONGODB_DB
and never DB_MAX_CONNS. A release of the previous version from before that
ConfigMap (its chart 1.0) runs a version below 1.1.0, which only the previous
version had.
*/}}
{{- define "tasksense.previousStore" -}}
{{- $cm := lookup "v1" "ConfigMap" .Release.Namespace (include "tasksense.configMapName" .) -}}
{{- $data := dig "data" dict $cm -}}
{{- if hasKey $data "DB_MAX_CONNS" -}}postgresql
{{- else if hasKey $data "MONGODB_DB" -}}mongodb
{{- else if regexMatch "^v?(0|1\\.0)\\." (include "tasksense.previousVersion" .) -}}mongodb
{{- end -}}
{{- end -}}

{{/* The import Job's environment: the process env plus DATABASE_URL by name — the import's target, which it reads from the environment (never from its args). */}}
{{- define "tasksense.v1ImportEnv" -}}
{{ include "tasksense.processEnv" (dict "root" . "role" "import" "heapMb" 0) }}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ include "tasksense.hookSecretName" . }}
      key: DATABASE_URL
{{- end -}}

{{/* (dict "root" $ "reports" "/backups"|"/reports") */}}
{{- define "tasksense.v1ImportMounts" -}}
- name: scratch
  mountPath: /app/data/tmp
- name: tmp
  mountPath: /tmp
{{- if eq .reports "/backups" }}
- name: backups
  mountPath: /backups
{{- else }}
- name: reports
  mountPath: /reports
{{- end }}
{{- include "tasksense.certsMount" .root }}
{{- with .root.Values.extraVolumeMounts }}
{{ toYaml . }}
{{- end }}
{{- end -}}
