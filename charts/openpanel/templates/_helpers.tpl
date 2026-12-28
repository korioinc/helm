{{- define "openpanel.dashboardUrl" -}}
{{- trimSuffix "/" (trim (toString (.Values.dashboardUrl | default ""))) -}}
{{- end -}}

{{- define "openpanel.apiUrl" -}}
{{- $raw := trimSuffix "/" (trim (toString (.Values.apiUrl | default ""))) -}}
{{- if $raw }}{{ $raw }}{{ else }}{{ printf "%s/api" (include "openpanel.dashboardUrl" .) }}{{ end -}}
{{- end -}}

{{- define "openpanel.clusterDomain" -}}
{{- trimSuffix "." (default "cluster.local" (trim (toString (.Values.clusterDomain | default "")))) -}}
{{- end -}}

{{- define "openpanel.chDb" -}}
{{- default "openpanel" (trim (toString (.Values.clickhouse.database | default ""))) -}}
{{- end -}}

{{- define "openpanel.eventsTopic" -}}
{{- default "events" (trim (toString (.Values.kafka.eventsTopic | default ""))) -}}
{{- end -}}

{{- define "openpanel.dlqTopic" -}}
{{- default (printf "%s-dlq" (include "openpanel.eventsTopic" .)) (trim (toString (.Values.kafka.eventsDlqTopic | default ""))) -}}
{{- end -}}

{{- define "openpanel.topicResName" -}}
{{- . | lower | replace "_" "-" | replace "." "-" -}}
{{- end -}}

{{- define "openpanel.secretName" -}}
{{- default (printf "%s-runtime" .Release.Name) (trim (toString (.Values.auth.existingSecret | default ""))) -}}
{{- end -}}

{{- define "openpanel.chStateSecretName" -}}
{{- default (printf "%s-clickhouse-state" .Release.Name) (trim (toString (.Values.clickhouse.existingStateSecret | default ""))) -}}
{{- end -}}

{{- define "openpanel.pvcName" -}}
{{- $cfg := index (.root.Values.persistence | default dict) .name | default dict -}}
{{- default (printf "%s-%s-%s" .root.Release.Namespace .root.Release.Name .name) (trim (toString ($cfg.existingClaim | default ""))) -}}
{{- end -}}

{{- define "openpanel.exportersEnabled" -}}
{{- $v := dig "exporters" "enabled" nil (.Values.metrics | default dict) -}}
{{- if kindIs "bool" $v }}{{ $v }}{{ else }}{{ dig "serviceMonitor" "enabled" false (.Values.metrics | default dict) }}{{ end -}}
{{- end -}}

{{- define "openpanel.validate" -}}
{{- if not (hasKey . "_validated") -}}
{{- $_ := set . "_validated" true -}}
{{- $dash := include "openpanel.dashboardUrl" . -}}
{{- if or (empty $dash) (not (regexMatch `^https?://[^\s/]+$` $dash)) -}}
{{- fail "dashboardUrl is required and must be an HTTP(S) origin (e.g. https://openpanel-admin.example.com)" -}}
{{- end -}}
{{- $api := include "openpanel.apiUrl" . -}}
{{- if not (regexMatch `^https?://[^\s/]+(/[^\s]*)?$` $api) -}}
{{- fail "apiUrl must be an HTTP(S) URL (e.g. https://openpanel-admin.example.com/api)" -}}
{{- end -}}
{{- $ing := .Values.ingress | default dict -}}
{{- $ingApi := $ing.api | default dict -}}
{{- $ingDash := $ing.dashboard | default dict -}}
{{- $apiHost := trim (toString ($ingApi.host | default "")) -}}
{{- $dashHost := default (regexReplaceAll `:[0-9]+$` (urlParse $dash).host "") (trim (toString ($ingDash.host | default ""))) -}}
{{- if and ($ingApi.enabled | default false) (empty $apiHost) -}}
{{- fail "ingress.api.host is required when ingress.api.enabled is true" -}}
{{- end -}}
{{- if and ($ingApi.enabled | default false) ($ingDash.enabled | default false) (eq $apiHost $dashHost) -}}
{{- fail "ingress.api.host and ingress.dashboard.host must be distinct" -}}
{{- end -}}
{{- range $p := ((index .Values "caddy-proxy").publicApiPaths | default list) -}}
{{- if not (hasPrefix "/" (toString $p)) -}}
{{- fail (printf "caddy-proxy.publicApiPaths entries must start with '/': %s" (toString $p)) -}}
{{- end -}}
{{- end -}}
{{- if or (not (regexMatch `^[a-z]([-a-z0-9]*[a-z0-9])?$` .Release.Name)) (gt (len .Release.Name) 31) -}}
{{- fail "Release name must be a lowercase DNS label starting with a letter and at most 31 characters" -}}
{{- end -}}
{{- if not (regexMatch `^[A-Za-z_][A-Za-z0-9_]*$` (include "openpanel.chDb" .)) -}}
{{- fail "clickhouse.database must match ^[A-Za-z_][A-Za-z0-9_]*$" -}}
{{- end -}}
{{- $clustered := ternary true .Values.clickhouse.clustered (kindIs "invalid" .Values.clickhouse.clustered) -}}
{{- if and (not $clustered) (or (gt (int (.Values.clickhouse.shards | default 1)) 1) (gt (int (.Values.clickhouse.replicas | default 1)) 1)) -}}
{{- fail "clickhouse.clustered=false requires shards=1 and replicas=1" -}}
{{- end -}}
{{- if and (not .Values.postgres.enabled) (empty (trim (toString (.Values.postgres.external.host | default "")))) -}}
{{- fail "postgres.enabled=false requires postgres.external.host" -}}
{{- end -}}
{{- if and (not .Values.redis.enabled) (empty (trim (toString (.Values.redis.external.urlSecretKey | default "")))) (empty (trim (toString (.Values.redis.external.host | default "")))) -}}
{{- fail "redis.enabled=false requires redis.external.host or redis.external.urlSecretKey" -}}
{{- end -}}
{{- $rf := int (.Values.kafka.replicationFactor | default 1) -}}
{{- $minIsr := int (.Values.kafka.minInSyncReplicas | default 1) -}}
{{- $brokers := int (.Values.kafka.brokers.replicas | default 1) -}}
{{- if gt $rf $brokers }}{{- fail "kafka.replicationFactor cannot exceed kafka.brokers.replicas" -}}{{- end -}}
{{- if gt $minIsr $rf }}{{- fail "kafka.minInSyncReplicas cannot exceed kafka.replicationFactor" -}}{{- end -}}
{{- if eq (include "openpanel.topicResName" (include "openpanel.eventsTopic" .)) (include "openpanel.topicResName" (include "openpanel.dlqTopic" .)) -}}
{{- fail "kafka.eventsTopic and kafka.eventsDlqTopic must map to distinct resource names" -}}
{{- end -}}
{{- $allowedCodecs := list "gzip" "producer" "uncompressed" -}}
{{- $cfgList := list (.Values.kafka.config | default dict) (.Values.kafka.topicConfig | default dict) -}}
{{- range $tCfg := (.Values.kafka.topicConfigs | default dict) -}}
{{- $cfgList = append $cfgList ($tCfg | default dict) -}}
{{- end -}}
{{- range $cfg := $cfgList -}}
{{- if hasKey $cfg "compression.type" -}}
{{- $codec := lower (trim (toString (index $cfg "compression.type"))) -}}
{{- if not (has $codec $allowedCodecs) -}}
{{- fail (printf "kafka compression.type '%s' is unsupported by OpenPanel's kafkajs client; use gzip, producer, or uncompressed" $codec) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "openpanel.labels" -}}
app.kubernetes.io/name: openpanel
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service | quote }}
{{- end -}}

{{- define "openpanel.selectorLabels" -}}
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end -}}

{{- define "openpanel.image" -}}
{{- $img := index .root.Values.images .key -}}
{{- $digest := trim (toString ($img.digest | default "")) -}}
{{- if $digest -}}
{{ printf "%s@%s" $img.repository $digest }}
{{- else -}}
{{ printf "%s:%s" $img.repository (toString $img.tag) }}
{{- end -}}
{{- end -}}

{{- define "openpanel.operatorImage" -}}
{{- $digest := trim (toString (.digest | default "")) -}}
repository: {{ .repository | quote }}
{{- if $digest }}
tag: {{ printf "%s@%s" (toString .tag) $digest | quote }}
{{- else }}
tag: {{ toString .tag | quote }}
{{- end }}
{{- end -}}

{{- define "openpanel.memBytes" -}}
{{- $raw := trim (toString (. | default "")) -}}
{{- if regexMatch `^[0-9]+$` $raw -}}
{{ $raw }}
{{- else if regexMatch `^[0-9]+(Ki|Mi|Gi|Ti|K|M|G|T)$` $raw -}}
{{- $num := int64 (regexReplaceAll `(Ki|Mi|Gi|Ti|K|M|G|T)$` $raw "") -}}
{{- $unit := regexFind `(Ki|Mi|Gi|Ti|K|M|G|T)$` $raw -}}
{{- $mult := dict "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "K" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 -}}
{{ mul $num (int64 (index $mult $unit)) }}
{{- else -}}
0
{{- end -}}
{{- end -}}

{{- define "openpanel.clickhouseMemory" -}}
{{- $s := .Values.clickhouse.settings | default dict -}}
{{- $res := .Values.clickhouse.resources | default dict -}}
{{- $limRaw := dig "limits" "memory" "" $res | default (dig "requests" "memory" "" $res) -}}
{{- $limitBytes := int64 (include "openpanel.memBytes" $limRaw) -}}
{{- $ratio := float64 ($s.maxServerMemoryUsageToRamRatio | default 0.8) -}}
{{- $usable := mulf (float64 $limitBytes) $ratio -}}
{{- $maxQuery := ternary (int64 (printf "%.0f" (mulf $usable 0.75))) (int64 10000000000) (gt $limitBytes 0) -}}
{{- $ext := ternary (int64 (printf "%.0f" (mulf $usable 0.375))) (int64 0) (gt $limitBytes 0) -}}
{{- $markCap := max (int64 1) (int64 (printf "%.0f" (mulf $usable 0.25))) -}}
{{- $markRaw := int64 (printf "%.0f" (mulf (float64 $limitBytes) 0.125)) -}}
{{- $markCache := ternary (min $markCap (max (int64 268435456) (min (int64 10737418240) $markRaw))) (int64 1073741824) (gt $limitBytes 0) -}}
{{- if not (kindIs "invalid" $s.maxMemoryUsage) }}{{- $maxQuery = int64 $s.maxMemoryUsage -}}{{- end -}}
{{- if not (kindIs "invalid" $s.markCacheSize) }}{{- $markCache = int64 $s.markCacheSize -}}{{- end -}}
{{- $extGroup := ternary (int64 $s.maxBytesBeforeExternalGroupBy) $ext (not (kindIs "invalid" $s.maxBytesBeforeExternalGroupBy)) -}}
{{- $extSort := ternary (int64 $s.maxBytesBeforeExternalSort) $ext (not (kindIs "invalid" $s.maxBytesBeforeExternalSort)) -}}
{{- dict "ratio" (printf "%g" $ratio) "maxQuery" (printf "%d" $maxQuery) "markCache" (printf "%d" $markCache) "uncompressedCache" (printf "%d" (int64 ($s.uncompressedCacheSize | default 0))) "extGroup" (printf "%d" $extGroup) "extSort" (printf "%d" $extSort) | toJson -}}
{{- end -}}

{{- define "openpanel.chPodHost" -}}
{{- printf "%s-clickhouse-%d-%d-0.%s-clickhouse-headless.%s.svc.%s" .root.Release.Name (int .shard) (int .replica) .root.Release.Name .root.Release.Namespace (include "openpanel.clusterDomain" .root) -}}
{{- end -}}

{{- define "openpanel.chHosts" -}}
{{- $hosts := list -}}
{{- range $sh := until (int (.Values.clickhouse.shards | default 1)) -}}
{{- range $rp := until (int ($.Values.clickhouse.replicas | default 1)) -}}
{{- $hosts = append $hosts (printf "http://%s:8123" (include "openpanel.chPodHost" (dict "root" $ "shard" $sh "replica" $rp))) -}}
{{- end -}}
{{- end -}}
{{- join "," $hosts -}}
{{- end -}}

{{- define "openpanel.redisUrl" -}}
{{- if .Values.redis.enabled -}}
redis://redis:6379
{{- else -}}
{{- $r := .Values.redis.external -}}
{{ printf "%s://%s:%d" (ternary "rediss" "redis" ($r.tls | default false)) $r.host (int ($r.port | default 6379)) }}
{{- end -}}
{{- end -}}

{{- define "openpanel.workload" -}}
{{- $w := index (.root.Values.workloads | default dict) .name | default dict -}}
{{- toJson $w -}}
{{- end -}}

{{- define "openpanel.podScheduling" -}}
{{- $w := .workload | default dict -}}
{{- $ns := merge (deepCopy ($w.nodeSelector | default dict)) (.root.Values.nodeSelector | default dict) -}}
{{- $tols := $w.tolerations | default .root.Values.tolerations | default list -}}
{{- $prio := default (.root.Values.priorityClassName | default "") ($w.priorityClassName | default "") -}}
{{- with .root.Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $ns }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $tols }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $w.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $prio }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- end -}}

{{- define "openpanel.migrationJobName" -}}
{{- $inputs := dict
  "api" (include "openpanel.image" (dict "root" . "key" "api"))
  "pg" (include "openpanel.image" (dict "root" . "key" "postgres"))
  "ch" (include "openpanel.image" (dict "root" . "key" "clickhouse"))
  "chClustered" (ternary true .Values.clickhouse.clustered (kindIs "invalid" .Values.clickhouse.clustered))
  "chDb" (include "openpanel.chDb" .)
  "chShards" (int (.Values.clickhouse.shards | default 1))
  "chReplicas" (int (.Values.clickhouse.replicas | default 1))
  "pgEnabled" .Values.postgres.enabled
  "pgHost" (.Values.postgres.external.host | default "")
  "kafka" (list (include "openpanel.eventsTopic" .) (include "openpanel.dlqTopic" .) (int (.Values.kafka.eventsTopicPartitions | default 24)))
  "script" (.Files.Get "files/bootstrap.mjs" | sha256sum)
  "nonce" (toString (.Values.migration.retryNonce | default "")) -}}
{{- printf "%s-migrate-%s" .Release.Name ($inputs | toJson | sha256sum | trunc 8) -}}
{{- end -}}

{{- define "openpanel.waitMigrationInit" -}}
- name: wait-for-migration
  image: {{ include "openpanel.image" (dict "root" .root "key" .imageKey) | quote }}
  imagePullPolicy: {{ .root.Values.imagePullPolicy }}
  command: [{{ .runtime | quote }}, /opt/openpanel/bootstrap.mjs, wait-migration]
  env:
    - name: OPENPANEL_JOB
      value: {{ include "openpanel.migrationJobName" .root | quote }}
    - name: OPENPANEL_TIMEOUT
      value: {{ toString (int (.root.Values.migration.timeoutSeconds | default 3600)) | quote }}
  volumeMounts:
    - name: openpanel-scripts
      mountPath: /opt/openpanel
      readOnly: true
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities: {drop: [ALL]}
{{- end -}}

{{- define "openpanel.appEnv" -}}
{{- $root := .root -}}
{{- $sec := include "openpanel.secretName" $root -}}
{{- $pgSec := default $sec (trim (toString ($root.Values.postgres.external.existingSecret | default ""))) -}}
{{- $pgUrlKey := default "DATABASE_URL" (trim (toString ($root.Values.postgres.external.databaseUrlSecretKey | default ""))) -}}
{{- $pgDirectKey := default "DATABASE_URL_DIRECT" (trim (toString ($root.Values.postgres.external.databaseDirectUrlSecretKey | default ""))) -}}
{{- $redisSec := default $sec (trim (toString ($root.Values.redis.external.existingSecret | default ""))) -}}
{{- $redisUrlKey := trim (toString ($root.Values.redis.external.urlSecretKey | default "")) -}}
{{- $op := $root.Values.openpanel | default dict -}}
- {name: NODE_ENV, value: production}
- {name: SELF_HOSTED, value: "true"}
- {name: AUTOMATIC_MIGRATIONS, value: "false"}
- {name: API_PORT, value: "3000"}
- {name: ROLE, value: {{ .role | quote }}}
- {name: CLICKHOUSE_CLUSTER, value: {{ ternary "true" "false" (ternary true $root.Values.clickhouse.clustered (kindIs "invalid" $root.Values.clickhouse.clustered)) | quote }}}
- {name: DASHBOARD_URL, value: {{ include "openpanel.dashboardUrl" $root | quote }}}
- {name: API_URL, value: {{ include "openpanel.apiUrl" $root | quote }}}
- {name: KAFKA_BROKERS, value: "kafka:9092"}
- {name: KAFKA_EVENTS_TOPIC, value: {{ include "openpanel.eventsTopic" $root | quote }}}
- {name: KAFKA_EVENTS_DLQ_TOPIC, value: {{ include "openpanel.dlqTopic" $root | quote }}}
- {name: ALLOW_REGISTRATION, value: {{ ternary "true" "false" ($op.allowRegistration | default false) | quote }}}
- {name: ALLOW_INVITATION, value: {{ ternary "true" "false" (ternary true $op.allowInvitation (kindIs "invalid" $op.allowInvitation)) | quote }}}
{{- with (trim (toString ($op.trustedIpHeaderOrder | default ""))) }}
- {name: TRUSTED_IP_HEADER_ORDER, value: {{ . | quote }}}
{{- end }}
{{- if $op.disablePing }}
- {name: DISABLE_PING, value: "true"}
{{- end }}
{{- if $op.disableFaviconFetch }}
- {name: DISABLE_FAVICON_FETCH, value: "true"}
{{- end }}
{{- with (trim (toString ($op.emailSender | default ""))) }}
- {name: EMAIL_SENDER, value: {{ . | quote }}}
{{- end }}
{{- if and (not $root.Values.redis.enabled) $redisUrlKey }}
- name: REDIS_URL
  valueFrom: {secretKeyRef: {name: {{ $redisSec | quote }}, key: {{ $redisUrlKey | quote }}}}
{{- else }}
- {name: REDIS_URL, value: {{ include "openpanel.redisUrl" $root | quote }}}
{{- end }}
- name: DATABASE_URL
  valueFrom: {secretKeyRef: {name: {{ $pgSec | quote }}, key: {{ $pgUrlKey | quote }}}}
- name: DATABASE_URL_DIRECT
  valueFrom: {secretKeyRef: {name: {{ $pgSec | quote }}, key: {{ $pgDirectKey | quote }}}}
{{- range $k := list "CLICKHOUSE_URL" "COOKIE_SECRET" "AUTH_SECRET" "ENCRYPTION_KEY" }}
- name: {{ $k }}
  valueFrom: {secretKeyRef: {name: {{ $sec | quote }}, key: {{ $k | quote }}}}
{{- end }}
{{- range $k, $v := (.extraEnv | default dict) }}
- {name: {{ $k }}, value: {{ toString $v | quote }}}
{{- end }}
{{- $mergedEnv := merge (deepCopy ((.workload | default dict).env | default dict)) ($op.env | default dict) }}
{{- range $k := keys $mergedEnv | sortAlpha }}
{{- $v := index $mergedEnv $k }}
{{- if not (kindIs "invalid" $v) }}
- {name: {{ $k }}, value: {{ toString $v | quote }}}
{{- end }}
{{- end }}
{{- $mergedSec := merge (deepCopy ((.workload | default dict).secretEnv | default dict)) ($op.secretEnv | default dict) }}
{{- range $k := keys $mergedSec | sortAlpha }}
{{- $v := index $mergedSec $k }}
{{- if $v }}
- name: {{ $k }}
  valueFrom: {secretKeyRef: {name: {{ $sec | quote }}, key: {{ toString $v | quote }}}}
{{- end }}
{{- end }}
{{- end -}}

{{- define "openpanel.hpaAndPdb" -}}
{{- $w := .workload | default dict -}}
{{- $as := $w.autoscaling | default dict -}}
{{- $replicas := int ($w.replicas | default 1) -}}
{{- if ($as.enabled | default false) }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ printf "%s-%s" .root.Release.Name .component | quote }}
  labels:
    {{- include "openpanel.labels" (dict "root" .root "component" .component) | nindent 4 }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ printf "%s-%s" .root.Release.Name .component | quote }}
  minReplicas: {{ int ($as.minReplicas | default (max 1 $replicas)) }}
  maxReplicas: {{ int ($as.maxReplicas | default 5) }}
  metrics:
    {{- if $as.targetCPUUtilizationPercentage }}
    - type: Resource
      resource:
        name: cpu
        target: {type: Utilization, averageUtilization: {{ int $as.targetCPUUtilizationPercentage }}}
    {{- end }}
    {{- if $as.targetMemoryUtilizationPercentage }}
    - type: Resource
      resource:
        name: memory
        target: {type: Utilization, averageUtilization: {{ int $as.targetMemoryUtilizationPercentage }}}
    {{- end }}
{{- end }}
{{- if or (gt $replicas 1) (and ($as.enabled | default false) (gt (int ($as.minReplicas | default 1)) 1)) }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ printf "%s-%s" .root.Release.Name .component | quote }}
  labels:
    {{- include "openpanel.labels" (dict "root" .root "component" .component) | nindent 4 }}
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  selector:
    matchLabels:
      {{- include "openpanel.selectorLabels" (dict "root" .root "component" .component) | nindent 6 }}
{{- end }}
{{- end -}}

{{- define "openpanel.kafkaPod" -}}
{{- $scope := .scope | default dict -}}
{{- $ns := merge (deepCopy ($scope.nodeSelector | default dict)) (.root.Values.nodeSelector | default dict) -}}
{{- $tols := $scope.tolerations | default .root.Values.tolerations | default list -}}
{{- with .root.Values.imagePullSecrets }}
imagePullSecrets: {{ . | toJson }}
{{- end }}
{{- with $tols }}
tolerations: {{ . | toJson }}
{{- end }}
enableServiceLinks: false
securityContext:
  seccompProfile: {type: RuntimeDefault}
  {{- if .pool }}
  fsGroup: 0
  {{- end }}
{{- $aff := dict }}
{{- if .pool }}
{{- $_ := set $aff "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "weight" 100 "podAffinityTerm" (dict "topologyKey" "kubernetes.io/hostname" "labelSelector" (dict "matchLabels" (dict "strimzi.io/cluster" .root.Release.Name "strimzi.io/pool-name" .pool)))))) }}
{{- end }}
{{- if $ns }}
{{- $exprs := list }}
{{- range $k := keys $ns | sortAlpha }}
{{- $exprs = append $exprs (dict "key" $k "operator" "In" "values" (list (index $ns $k))) }}
{{- end }}
{{- $_ := set $aff "nodeAffinity" (dict "requiredDuringSchedulingIgnoredDuringExecution" (dict "nodeSelectorTerms" (list (dict "matchExpressions" $exprs)))) }}
{{- end }}
{{- with $aff }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}
