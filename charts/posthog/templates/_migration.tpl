{{/* Pure deterministic migration Job identity: zero live lookup, decoupled from
     Kafka topic scaling, ClickHouse server tuning, web-only overrides, and mutable Job metadata (jobAnnotations).
     Hashes the full Job.spec so helm upgrade never hits K8s 422 field-is-immutable.
     Active migration Jobs intentionally omit ttlSecondsAfterFinished so wait-for-migration never hits 404 on future scale-ups or GitOps loops. */}}
{{- define "posthog.migration" -}}
{{- if not (hasKey . "_posthogMigration") -}}
{{- $spec := include "posthog.migrationSpec" . | fromYaml -}}
{{- $mounted := include "posthog.mountedAssets" (dict "root" . "spec" $spec.template.spec) | fromJson -}}
{{- $hash := dict "spec" $spec "assets" $mounted "retryNonce" (ternary "" .Values.migration.retryNonce (kindIs "invalid" .Values.migration.retryNonce)) | toJson | sha256sum -}}
{{- $name := include "posthog.name" (dict "root" . "component" (printf "migrate-%s" (substr 0 8 $hash))) -}}
{{- $_ := set . "_posthogMigration" (dict "name" $name "hash" $hash "spec" $spec) -}}
{{- end -}}
{{- index . "_posthogMigration" | toJson -}}
{{- end -}}

{{/* Shared Pod spec header for migration Job, rustfs-lifecycle Job, and etcd-defrag CronJob. */}}
{{- define "posthog.jobPodSpecHeader" -}}
{{- $root := .root -}}
{{- $pod := .pod -}}
restartPolicy: Never
automountServiceAccountToken: false
serviceAccountName: {{ .account | quote }}
enableServiceLinks: false
{{- with .terminationGracePeriodSeconds }}
terminationGracePeriodSeconds: {{ int . }}
{{- end }}
{{- with $pod.priorityClassName }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- with $pod.runtimeClassName }}
runtimeClassName: {{ . | quote }}
{{- end }}
{{- with $pod.dnsPolicy }}
dnsPolicy: {{ . | quote }}
{{- end }}
{{- with $pod.dnsConfig }}
dnsConfig: {{ . | toJson }}
{{- end }}
nodeSelector: {{ $pod.nodeSelector }}
{{- with $pod.tolerations }}
tolerations: {{ . | toJson }}
{{- end }}
{{- with $root.Values.imagePullSecrets }}
imagePullSecrets: {{ . | toJson }}
{{- end }}
{{- if $pod.podSecCtx }}
securityContext: {{ $pod.podSecCtx | toJson }}
{{- end }}
{{- end -}}

{{- define "posthog.migrationJobName" -}}
{{- if not (hasKey . "_posthogMigration") }}{{- $_ := include "posthog.migration" . -}}{{- end -}}
{{- (index . "_posthogMigration").name -}}
{{- end -}}

{{- define "posthog.migrationSpec" -}}
{{- $bootstrap := include "posthog.moduleMaps" (dict "root" . "file" "bootstrap.yaml") | fromJson -}}
{{- $django := include "posthog.djangoDefaults" (dict "root" . "profile" "migration") | fromJson -}}
{{- $migTimeout := int (.Values.migration.timeoutSeconds | default 4800) -}}
{{- $migBackoff := int (ternary 3 .Values.migration.backoffLimit (kindIs "invalid" .Values.migration.backoffLimit)) -}}
{{- $migrationAccount := default (include "posthog.name" (dict "root" . "component" "migration")) (trim (toString (.Values.migration.serviceAccountName | default ""))) -}}
{{- $primary := include "posthog.clickhouseHost" (dict "root" . "shard" 0 "replica" 0) -}}
{{- $personhogPartitions := (dig "personhog_updates" 1 (.Values.kafka.topicPartitions | default dict)) | default 1 -}}
{{- $pod := include "posthog.scopedJobPod" (dict "root" . "scope" .Values.migration "component" "migration") | fromJson -}}
{{- $migEnvFrom := .Values.migration.envFrom | default list -}}
{{- $migDjangoEnvFrom := concat (ternary (dig "envFrom" list (.Values.warehouse | default dict) | default list) list .Values.features.dataWarehouse.enabled) $migEnvFrom -}}
{{- $migExtraMounts := .Values.migration.extraVolumeMounts | default list -}}
{{- $pgCa := include "posthog.postgresCa" . | fromJson -}}
{{- $pgMigMounts := ternary (concat (list $pgCa.mount) $migExtraMounts) $migExtraMounts $pgCa.enabled -}}
{{- $migResources := include "posthog.cleanResources" (dict "resources" .Values.migration.resources) | fromJson -}}
{{- $nobodySec := include "posthog.initSecurityContext" (dict "root" . "base" (dict "runAsNonRoot" true "runAsUser" 65534 "runAsGroup" 65534) "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides) -}}
{{- $djangoMigSec := include "posthog.initSecurityContext" (dict "root" . "base" (dict "runAsNonRoot" true "runAsUser" 10001 "runAsGroup" 10001) "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides) -}}
{{- $bootCtx := dict "root" . "bootstrap" $bootstrap "overrides" .Values.migration "envFrom" $migEnvFrom "extraVolumeMounts" $migExtraMounts "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides -}}
{{- $pgBootCtx := merge (dict "extraVolumeMounts" $pgMigMounts) (omit $bootCtx "extraVolumeMounts") -}}
{{- $pgPatches := include "posthog.postgresPatches" (dict "root" .) | fromJsonArray -}}
backoffLimit: {{ $migBackoff }}
activeDeadlineSeconds: {{ $migTimeout }}
template:
  metadata:
    labels:
      {{- toYaml $pod.podLabels | nindent 6 }}
    {{- with $pod.podAnnotations }}
    annotations:
      {{- toYaml . | nindent 6 }}
    {{- end }}
  spec:
    {{- include "posthog.jobPodSpecHeader" (dict "root" . "account" $migrationAccount "pod" $pod "terminationGracePeriodSeconds" 120) | nindent 4 }}
    initContainers:
      - name: wait-for-prior-migration
        image: {{ include "posthog.image" (dict "root" . "key" "posthog") | quote }}
        imagePullPolicy: {{ .Values.imagePullPolicy }}
        command: [python, /opt/posthog/wait-for-prior-migration.py]
        args:
          - {{ printf "https://kubernetes.default.svc.%s" (include "posthog.clusterDomain" .) | quote }}
          - {{ .Release.Namespace | quote }}
          - {{ .Release.Name | quote }}
          - {{ $migTimeout | quote }}
        env:
          - name: CURRENT_JOB_NAME
            valueFrom:
              fieldRef: {fieldPath: "metadata.labels['batch.kubernetes.io/job-name']"}
        resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
        securityContext: {{ $nobodySec }}
        volumeMounts:
          - {name: assets, mountPath: /opt/posthog/wait-for-prior-migration.py, subPath: server--wait-for-prior-migration.py, readOnly: true}
          - {name: assets, mountPath: /opt/posthog/resource_status.py, subPath: server--resource_status.py, readOnly: true}
          - {name: operator-api, mountPath: /var/run/posthog-operator, readOnly: true}
      {{- range (.Values.migration.extraInitContainers | default list) }}
      - {{ . | toJson }}
      {{- end }}
      {{- $kafkaExtra := dict "KUBE_API_URL" (printf "https://kubernetes.default.svc.%s" (include "posthog.clusterDomain" .)) "RELEASE_NAMESPACE" .Release.Namespace "RELEASE_NAME" .Release.Name "INIT_TIMEOUT_SECONDS" (toString $migTimeout) "TOPICS_FILE" "/opt/posthog/topics.txt" -}}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "wait-for-kafka" "extraEnv" $kafkaExtra) $bootCtx) | nindent 6 }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "personhog-etcd-init" "extraEnv" (dict "PERSONHOG_PARTITIONS" (toString (int $personhogPartitions)) "INIT_TIMEOUT_SECONDS" (toString $migTimeout))) $bootCtx) | nindent 6 }}
      {{- if .Values.rustfs.enabled }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "rustfs-init" "extraEnv" (dict "INIT_TIMEOUT_SECONDS" (toString $migTimeout) "RUSTFS_SKIP_LIFECYCLE" "true" "RUSTFS_LIFECYCLE_JSON" "")) $bootCtx) | nindent 6 }}
      {{- end }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "clickhouse-operator-ready") $bootCtx) | nindent 6 }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "clickhouse-init") $bootCtx) | nindent 6 }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "wait-for-postgres") $pgBootCtx) | nindent 6 }}
      - name: migrate-cyclotron
        image: {{ include "posthog.image" (dict "root" . "key" "sqlx-migrate") | quote }}
        imagePullPolicy: {{ .Values.imagePullPolicy }}
        args: [cyclotron-node]
        {{- $cycWorkload := dict "secretEnv" (dict "CYCLOTRON_NODE_DATABASE_URL" "CYCLOTRON_NODE_DATABASE_URL") -}}
        {{- $cycEnv := include "posthog.env" (dict "root" . "workload" $cycWorkload "overrides" .Values.migration "bootstrap" true) -}}
        {{- with $cycEnv }}
        env:
          {{- . | nindent 10 }}
        {{- end }}
        {{- with $migEnvFrom }}
        envFrom: {{ . | toJson }}
        {{- end }}
        resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
        securityContext: {{ $nobodySec }}
        {{- with $pgMigMounts }}
        volumeMounts:
          {{- range . }}
          - {{ . | toJson }}
          {{- end }}
        {{- end }}
      - name: migrate-behavioral-cohorts
        image: {{ include "posthog.image" (dict "root" . "key" "sqlx-migrate") | quote }}
        imagePullPolicy: {{ .Values.imagePullPolicy }}
        command: [sqlx, migrate, run, --source, /migrations/behavioral_cohorts_migrations]
        {{- $bcWorkload := dict "secretEnv" (dict "DATABASE_URL" "DATABASE_URL") -}}
        {{- $bcEnv := include "posthog.env" (dict "root" . "workload" $bcWorkload "overrides" .Values.migration "bootstrap" true) -}}
        {{- with $bcEnv }}
        env:
          {{- . | nindent 10 }}
        {{- end }}
        {{- with $migEnvFrom }}
        envFrom: {{ . | toJson }}
        {{- end }}
        resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
        securityContext: {{ $nobodySec }}
        {{- with $pgMigMounts }}
        volumeMounts:
          {{- range . }}
          - {{ . | toJson }}
          {{- end }}
        {{- end }}
      {{- $djangoEnv := deepCopy ($django.env | default dict) -}}
      {{- $_ := set $djangoEnv "CLICKHOUSE_HOST" $primary -}}
      {{- $_ := set $djangoEnv "CLICKHOUSE_MIGRATIONS_HOST" $primary -}}
      {{- $_ := set $djangoEnv "CLICKHOUSE_LOGS_CLUSTER_HOST" $primary -}}
      {{- $_ := set $django "env" $djangoEnv -}}
      {{- $multiNodeClickHouse := gt (mul (int (.Values.clickhouse.shards | default 1)) (int (.Values.clickhouse.replicas | default 1))) 1 -}}
      {{- $syncSchema := ternary true .Values.clickhouse.syncReplicatedSchema (kindIs "invalid" .Values.clickhouse.syncReplicatedSchema) -}}
      {{- $chStep := list "migrate-clickhouse" "python" "manage.py" "migrate_clickhouse" -}}
      {{- if $multiNodeClickHouse -}}
      {{- $chStep = list "migrate-clickhouse" "python" "/opt/posthog/migrate-clickhouse.py" -}}
      {{- if $syncSchema -}}
      {{- $chStep = append $chStep "--sync-replicated-schema" -}}
      {{- end -}}
      {{- else if $syncSchema -}}
      {{- $chStep = list "migrate-clickhouse" "./bin/migrate" "--scope=clickhouse" -}}
      {{- end -}}
      {{- $steps := list (list "migrate-postgres" "./bin/migrate" "--scope=postgres") $chStep (list "migrate-persons-async" "./bin/migrate" "--scope=persons" "--scope=async") -}}
      {{- $migDjangoEnv := include "posthog.env" (dict "root" $ "workload" $django "overrides" $.Values.migration "bootstrap" true) -}}
      {{- range $step := $steps }}
      - name: {{ first $step }}
        image: {{ include "posthog.image" (dict "root" $ "key" "posthog") | quote }}
        imagePullPolicy: {{ $.Values.imagePullPolicy }}
        command: {{ rest $step | toJson }}
        {{- with $migDjangoEnv }}
        env:
          {{- . | nindent 10 }}
        {{- end }}
        {{- with $migDjangoEnvFrom }}
        envFrom: {{ . | toJson }}
        {{- end }}
        {{- with $migResources }}
        resources: {{ . | toJson }}
        {{- end }}
        securityContext: {{ $djangoMigSec }}
        {{- if or (and (eq (first $step) "migrate-clickhouse") $multiNodeClickHouse) $pgMigMounts }}
        volumeMounts:
          {{- if and (eq (first $step) "migrate-clickhouse") $multiNodeClickHouse }}
          - {name: assets, mountPath: /opt/posthog/migrate-clickhouse.py, subPath: clickhouse--migrate.py, readOnly: true}
          {{- end }}
          {{- range $pgMigMounts }}
          - {{ . | toJson }}
          {{- end }}
        {{- end }}
      {{- if and (eq (first $step) "migrate-postgres") (gt (len $pgPatches) 0) }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "postgres-patches" "extraConfigFiles" $pgPatches) $pgBootCtx) | nindent 6 }}
      {{- end }}
      {{- end }}
    containers:
      - name: complete
        image: {{ include "posthog.image" (dict "root" . "key" "posthog") | quote }}
        imagePullPolicy: {{ .Values.imagePullPolicy }}
        command: [python, -c, "print('PostHog migration completed')"]
        resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
        securityContext: {{ $nobodySec }}
      {{- range (.Values.migration.extraContainers | default list) }}
      - {{ . | toJson }}
      {{- end }}
    volumes:
      - name: assets
        configMap: {name: {{ .Release.Name }}-assets, defaultMode: 0444}
      - name: operator-api
        projected:
          defaultMode: 0444
          sources:
            - serviceAccountToken: {path: token, expirationSeconds: 3600}
            - configMap:
                name: kube-root-ca.crt
                items: [{key: ca.crt, path: ca.crt}]
      {{- if $pgCa.enabled }}
      - {{ $pgCa.volume | toJson }}
      {{- end }}
      {{- range (.Values.migration.extraVolumes | default list) }}
      - {{ . | toJson }}
      {{- end }}
{{- end -}}

{{/* Resolve 2-tier (global -> job scope) pod metadata, security, and scheduling for Jobs/CronJobs. */}}
{{- define "posthog.scopedJobPod" -}}
{{- $root := .root -}}
{{- $scope := .scope | default dict -}}
{{- $podSecOv := $scope.podSecurityContext | default dict -}}
{{- $podSecCtx := include "posthog.podSecurityContext" (dict "root" $root "override" $podSecOv) | fromJson -}}
{{- $podAnn := include "posthog.mergeDict" (dict "base" ($root.Values.podAnnotations | default dict) "override" ($scope.podAnnotations | default dict)) | fromJson -}}
{{- $podLabels := include "posthog.mergeDict" (dict "base" ($scope.podLabels | default dict) "override" (dict "app.kubernetes.io/name" "posthog" "app.kubernetes.io/instance" $root.Release.Name "app.kubernetes.io/component" .component "posthog.com/release" $root.Release.Name)) | fromJson -}}
{{- $prio := default (trim (toString ($root.Values.priorityClassName | default ""))) (trim (toString ($scope.priorityClassName | default ""))) -}}
{{- $dnsCfg := include "posthog.compactDict" ($scope.dnsConfig | default dict) | fromJson -}}
{{- dict
  "podSecCtx" $podSecCtx
  "podSecOverrides" $podSecOv
  "podAnnotations" $podAnn
  "podLabels" $podLabels
  "nodeSelector" (include "posthog.nodeSelector" (dict "root" $root "scope" $scope))
  "tolerations" (include "posthog.tolerations" (dict "root" $root "scope" $scope) | fromJsonArray)
  "priorityClassName" $prio
  "runtimeClassName" (trim (toString ($scope.runtimeClassName | default "")))
  "dnsPolicy" (trim (toString ($scope.dnsPolicy | default "")))
  "dnsConfig" $dnsCfg | toJson -}}
{{- end -}}

{{/* Standalone hashed Job reconciling RustFS bucket lifecycle rules without triggering DB migrations or app restarts. */}}
{{- define "posthog.rustfsLifecycleJob" -}}
{{- $lc := .Values.rustfs.lifecycle | default dict -}}
{{- $spec := include "posthog.rustfsLifecycleSpec" . | fromYaml -}}
{{- $mounted := include "posthog.mountedAssets" (dict "root" . "spec" $spec.template.spec) | fromJson -}}
{{- $hash := dict "spec" $spec "assets" $mounted "retryNonce" (ternary "" $lc.retryNonce (kindIs "invalid" $lc.retryNonce)) | toJson | sha256sum -}}
{{- $name := include "posthog.name" (dict "root" . "component" (printf "rustfs-lifecycle-%s" (substr 0 8 $hash))) -}}
{{- dict "name" $name "hash" $hash "spec" $spec | toJson -}}
{{- end -}}

{{- define "posthog.rustfsLifecycleSpec" -}}
{{- $bootstrap := include "posthog.moduleMaps" (dict "root" . "file" "bootstrap.yaml") | fromJson -}}
{{- $defaultAccount := include "posthog.name" (dict "root" . "component" "default") -}}
{{- $lc := .Values.rustfs.lifecycle | default dict -}}
{{- $pod := include "posthog.scopedJobPod" (dict "root" . "scope" $lc "component" "rustfs-lifecycle") | fromJson -}}
{{- $expDays := include "posthog.compactDict" $lc.expirationDays | fromJson -}}
{{- $lcPolicy := dict "abortIncompleteMultipartUploadDays" $lc.abortIncompleteMultipartUploadDays "dataWarehouseExtractExpirationDays" $lc.dataWarehouseExtractExpirationDays "expirationDays" $expDays -}}
{{- $lcExtra := dict "INIT_TIMEOUT_SECONDS" "300" "RUSTFS_LIFECYCLE_JSON" ($lcPolicy | toJson) -}}
{{/* Fixed activeDeadlineSeconds decoupled from migration.timeoutSeconds (backoffLimit=3 x 300s INIT_TIMEOUT_SECONDS + pull/backoff margin) so migration timeout changes never mutate completed lifecycle Jobs. */}}
backoffLimit: 3
activeDeadlineSeconds: 1500
template:
  metadata:
    labels:
      {{- toYaml $pod.podLabels | nindent 6 }}
    {{- with $pod.podAnnotations }}
    annotations:
      {{- toYaml . | nindent 6 }}
    {{- end }}
  spec:
    {{- include "posthog.jobPodSpecHeader" (dict "root" . "account" $defaultAccount "pod" $pod) | nindent 4 }}
    containers:
      {{- include "posthog.bootstrapContainer" (dict "root" . "name" "rustfs-init" "bootstrap" $bootstrap "extraEnv" $lcExtra "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides) | nindent 6 }}
    volumes:
      - name: assets
        configMap: {name: {{ .Release.Name }}-assets, defaultMode: 0444}
{{- end -}}

{{- define "posthog.temporalSchedulesJob" -}}
{{- $ts := dig "schedules" dict (.Values.temporal | default dict) | default dict -}}
{{- $spec := include "posthog.temporalSchedulesSpec" . | fromYaml -}}
{{- $mounted := include "posthog.mountedAssets" (dict "root" . "spec" $spec.template.spec) | fromJson -}}
{{- $hash := dict "spec" $spec "assets" $mounted "retryNonce" (ternary "" $ts.retryNonce (kindIs "invalid" $ts.retryNonce)) | toJson | sha256sum -}}
{{- $name := include "posthog.name" (dict "root" . "component" (printf "temporal-schedules-%s" (substr 0 8 $hash))) -}}
{{- dict "name" $name "hash" $hash "spec" $spec | toJson -}}
{{- end -}}

{{- define "posthog.temporalSchedulesSpec" -}}
{{- $bootstrap := include "posthog.moduleMaps" (dict "root" . "file" "bootstrap.yaml") | fromJson -}}
{{- $defaultAccount := include "posthog.name" (dict "root" . "component" "default") -}}
{{- $mig := .Values.migration | default dict -}}
{{- $ts := dig "schedules" dict (.Values.temporal | default dict) | default dict -}}
{{- $tsAccount := default (default $defaultAccount (trim (toString ($mig.serviceAccountName | default "")))) (trim (toString ($ts.serviceAccountName | default ""))) -}}
{{- $mode := default "self-hosted" (trim (toString ($ts.mode | default ""))) -}}
{{- $pod := include "posthog.scopedJobPod" (dict "root" . "scope" $ts "component" "temporal-schedules") | fromJson -}}
{{- $djangoSec := include "posthog.initSecurityContext" (dict "root" . "base" (dict "runAsNonRoot" true "runAsUser" 10001 "runAsGroup" 10001) "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides) -}}
{{- $ovEnv := dict -}}
{{- $ovSec := dict -}}
{{- range $k, $v := ($mig.env | default dict) -}}{{- $_ := set $ovEnv $k $v -}}{{- end -}}
{{- range $k, $v := ($mig.secretEnv | default dict) -}}{{- $_ := set $ovSec $k $v -}}{{- if not (kindIs "invalid" $v) }}{{- $_ := unset $ovEnv $k -}}{{- end -}}{{- end -}}
{{- $tsEnvOv := $ts.env | default dict -}}
{{- range $k, $v := $tsEnvOv -}}{{- $_ := set $ovEnv $k $v -}}{{- $_ := unset $ovSec $k -}}{{- end -}}
{{- range $k, $v := ($ts.secretEnv | default dict) -}}{{- $_ := set $ovSec $k $v -}}{{- if or (not (kindIs "invalid" $v)) (not (and (hasKey $tsEnvOv $k) (not (kindIs "invalid" (index $tsEnvOv $k))))) }}{{- $_ := unset $ovEnv $k -}}{{- end -}}{{- end -}}
{{- range $k := list "TEMPORAL_SCHEDULES_MODE" "TEMPORAL_SEARCH_ATTRIBUTES_STRICT" "FEATURE_DATA_WAREHOUSE" "FEATURE_LOGS_METRICS_TRACES" "FEATURE_SESSION_REPLAY" "FEATURE_ERROR_TRACKING" -}}
{{- $_ := unset $ovEnv $k -}}
{{- $_ := unset $ovSec $k -}}
{{- end -}}
{{- $tsOverrides := dict "env" $ovEnv "secretEnv" $ovSec -}}
{{- $tsEnvFrom := ternary ($ts.envFrom | default list) ($mig.envFrom | default list) (and (hasKey $ts "envFrom") (not (kindIs "invalid" (index $ts "envFrom")))) -}}
{{- $tsExtraVols := ternary ($ts.extraVolumes | default list) ($mig.extraVolumes | default list) (and (hasKey $ts "extraVolumes") (not (kindIs "invalid" (index $ts "extraVolumes")))) -}}
{{- $tsExtraMounts := ternary ($ts.extraVolumeMounts | default list) ($mig.extraVolumeMounts | default list) (and (hasKey $ts "extraVolumeMounts") (not (kindIs "invalid" (index $ts "extraVolumeMounts")))) -}}
{{- $pgCa := include "posthog.postgresCa" . | fromJson -}}
{{- $pgTsMounts := ternary (concat (list $pgCa.mount) $tsExtraMounts) $tsExtraMounts $pgCa.enabled -}}
{{- $tsExtraInits := ternary ($ts.extraInitContainers | default list) ($mig.extraInitContainers | default list) (and (hasKey $ts "extraInitContainers") (not (kindIs "invalid" (index $ts "extraInitContainers")))) -}}
{{- $tsExtraContainers := $ts.extraContainers | default list -}}
{{- $bootCtx := dict "root" . "bootstrap" $bootstrap "overrides" $tsOverrides "envFrom" $tsEnvFrom "extraVolumeMounts" $pgTsMounts "podSecCtx" $pod.podSecCtx "podSecOverrides" $pod.podSecOverrides -}}
{{- $django := include "posthog.djangoDefaults" (dict "root" . "profile" "common") | fromJson -}}
{{- $tsEnv := deepCopy ($django.env | default dict) -}}
{{- $_ := set $tsEnv "DISABLE_SECURE_SSL_REDIRECT" "true" -}}
{{- $_ := set $tsEnv "INIT_TIMEOUT_SECONDS" "300" -}}
{{- $_ := set $tsEnv "POSTHOG_SKIP_MIGRATION_CHECKS" "1" -}}
{{- $_ := set $tsEnv "TEMPORAL_SCHEDULES_MODE" $mode -}}
{{- $_ := set $tsEnv "TEMPORAL_SEARCH_ATTRIBUTES_STRICT" (toString .Values.temporal.enabled) -}}
{{- $_ := set $tsEnv "FEATURE_DATA_WAREHOUSE" (toString .Values.features.dataWarehouse.enabled) -}}
{{- $_ := set $tsEnv "FEATURE_LOGS_METRICS_TRACES" (toString .Values.features.logsMetricsTraces.enabled) -}}
{{- $_ := set $tsEnv "FEATURE_SESSION_REPLAY" (toString .Values.features.sessionReplay.enabled) -}}
{{- $_ := set $tsEnv "FEATURE_ERROR_TRACKING" (toString .Values.features.errorTracking.enabled) -}}
{{- $_ := set $django "env" $tsEnv -}}
{{- $_ := set $django "skipWarehouse" true -}}
{{- $renderedEnv := include "posthog.env" (dict "root" . "workload" $django "overrides" $tsOverrides "bootstrap" true) -}}
backoffLimit: 4
activeDeadlineSeconds: 1500
template:
  metadata:
    labels:
      {{- toYaml $pod.podLabels | nindent 6 }}
    {{- with $pod.podAnnotations }}
    annotations:
      {{- toYaml . | nindent 6 }}
    {{- end }}
  spec:
    {{- include "posthog.jobPodSpecHeader" (dict "root" . "account" $tsAccount "pod" $pod) | nindent 4 }}
    initContainers:
      {{- range $tsExtraInits }}
      - {{ . | toJson }}
      {{- end }}
      {{- include "posthog.bootstrapContainer" (merge (dict "name" "wait-for-postgres") $bootCtx) | nindent 6 }}
    containers:
      - name: reconcile-schedules
        image: {{ include "posthog.image" (dict "root" . "key" "posthog") | quote }}
        imagePullPolicy: {{ .Values.imagePullPolicy }}
        command: [python, /opt/posthog/reconcile-schedules.py]
        {{- with $renderedEnv }}
        env:
          {{- . | nindent 10 }}
        {{- end }}
        {{- with $tsEnvFrom }}
        envFrom: {{ . | toJson }}
        {{- end }}
        resources: {requests: {cpu: 100m, memory: 512Mi}, limits: {memory: 1536Mi}}
        securityContext: {{ $djangoSec }}
        volumeMounts:
          - {name: assets, mountPath: /opt/posthog/reconcile-schedules.py, subPath: temporal--reconcile-schedules.py, readOnly: true}
          {{- range $pgTsMounts }}
          - {{ . | toJson }}
          {{- end }}
      {{- range $tsExtraContainers }}
      - {{ . | toJson }}
      {{- end }}
    volumes:
      - name: assets
        configMap: {name: {{ .Release.Name }}-assets, defaultMode: 0444}
      {{- if $pgCa.enabled }}
      - {{ $pgCa.volume | toJson }}
      {{- end }}
      {{- range $tsExtraVols }}
      - {{ . | toJson }}
      {{- end }}
{{- end -}}

{{/* Only the waiting initContainer receives the read-only Job credential. */}}
{{- define "posthog.migrationWaitContainer" -}}
{{- $root := .root | default . -}}
- name: wait-for-migration
  image: {{ include "posthog.image" (dict "root" $root "key" "posthog") | quote }}
  imagePullPolicy: {{ $root.Values.imagePullPolicy }}
  command: [python, /opt/posthog/wait-for-migration.py]
  args:
    - {{ printf "https://kubernetes.default.svc.%s" (include "posthog.clusterDomain" $root) | quote }}
    - {{ $root.Release.Namespace | quote }}
    - {{ include "posthog.migrationJobName" $root | quote }}
    - {{ add (int ($root.Values.migration.timeoutSeconds | default 4800)) 60 | quote }}
  resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
  securityContext: {{ include "posthog.initSecurityContext" (dict "root" $root "base" (dict "runAsNonRoot" true "runAsUser" 65534 "runAsGroup" 65534) "podSecCtx" (.podSecCtx | default dict) "podSecOverrides" (.podSecOverrides | default dict)) }}
  volumeMounts:
    - {name: assets, mountPath: /opt/posthog/wait-for-migration.py, subPath: server--wait-for-migration.py, readOnly: true}
    - {name: assets, mountPath: /opt/posthog/resource_status.py, subPath: server--resource_status.py, readOnly: true}
    - {name: migration-api, mountPath: /var/run/posthog-migration, readOnly: true}
{{- end -}}
