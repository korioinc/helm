{{/* Expand chart connection and object-storage placeholders cleanly across bundled and external stores (memoized per render). */}}
{{- define "posthog.expandValue" -}}
{{- if not (contains "@" .value) -}}
{{- .value -}}
{{- else -}}
{{- $root := .root -}}
{{- $pyRedis := .pythonRedis | default false -}}
{{- $cacheKey := printf "_posthogExpand:%v" $pyRedis -}}
{{- if not (hasKey $root $cacheKey) -}}
{{- $pgExt := $root.Values.postgres.external | default dict -}}
{{- $pgHost := include "posthog.bareHost" (ternary "postgres-db" ($pgExt.host | default "") $root.Values.postgres.enabled) -}}
{{- $pgPort := ternary "5432" (include "posthog.intDefault" (dict "value" $pgExt.port "default" 5432)) $root.Values.postgres.enabled -}}
{{- $pgUser := ternary "posthog" (default "posthog" (trim (toString ($pgExt.user | default "")))) $root.Values.postgres.enabled -}}
{{- $pgTls := and (not $root.Values.postgres.enabled) (dig "tls" false $pgExt) -}}
{{- $pgTlsDisableVerify := and $pgTls (dig "tlsDisableHostVerification" false $pgExt) -}}
{{- $pgSqlHostVerify := and $pgTls (not $pgTlsDisableVerify) -}}
{{- $pgTlsServerName := ternary (default $pgHost (trim (toString (dig "tlsServerName" "" $pgExt)))) "" $pgTls -}}
{{- $pgCa := include "posthog.postgresCa" $root | fromJson -}}
{{- $pgTlsCaFile := ternary (default (ternary $pgCa.filePath "" $pgCa.enabled) (trim (toString (dig "tlsCaFile" "" $pgExt)))) "" $pgTls -}}
{{- $redisExt := $root.Values.redis.external | default dict -}}
{{- $redisHost := include "posthog.bareHost" (ternary "redis" ($redisExt.host | default "") $root.Values.redis.enabled) -}}
{{- $redisIsIpv6 := and (not $root.Values.redis.enabled) (contains ":" $redisHost) -}}
{{- $redisUrlHost := include "posthog.urlHost" $redisHost -}}
{{- $redisPort := ternary "6379" (include "posthog.intDefault" (dict "value" $redisExt.port "default" 6379)) $root.Values.redis.enabled -}}
{{- $redisTls := ternary "false" (toString ($redisExt.tls | default false)) $root.Values.redis.enabled -}}
{{- $redisScheme := ternary "rediss" "redis" (and (not $root.Values.redis.enabled) ($redisExt.tls | default false)) -}}
{{- $redisUrl := printf "%s://%s:%s/" $redisScheme $redisUrlHost $redisPort -}}
{{- if eq $redisScheme "rediss" -}}
{{- if $pyRedis -}}
{{- $redisUrl = printf "rediss://%s:%s/0?ssl_cert_reqs=%s" $redisUrlHost $redisPort (default "required" (trim (toString ($redisExt.sslCertReqs | default "")))) -}}
{{- else -}}
{{- $redisUrl = printf "rediss://%s:%s/0" $redisUrlHost $redisPort -}}
{{- end -}}
{{- end -}}
{{- $redisIoredisHost := ternary "redis" (ternary $redisUrl $redisHost (or ($redisExt.tls | default false) $redisIsIpv6)) $root.Values.redis.enabled -}}
{{- $valkeyExt := $root.Values.valkey.external | default dict -}}
{{- $valkeyBareHost := include "posthog.bareHost" (ternary "valkey" ($valkeyExt.host | default "") $root.Values.valkey.enabled) -}}
{{- $valkeyIsIpv6 := and (not $root.Values.valkey.enabled) (contains ":" $valkeyBareHost) -}}
{{- $valkeyPort := ternary "6379" (include "posthog.intDefault" (dict "value" $valkeyExt.port "default" 6379)) $root.Values.valkey.enabled -}}
{{- $valkeyTlsBool := and (not $root.Values.valkey.enabled) ($valkeyExt.tls | default false) -}}
{{- $valkeyTls := toString $valkeyTlsBool -}}
{{- $valkeyScheme := ternary "rediss" "redis" $valkeyTlsBool -}}
{{- $valkeyHost := ternary (printf "%s://%s:%s/" $valkeyScheme (include "posthog.urlHost" $valkeyBareHost) $valkeyPort) (include "posthog.urlHost" $valkeyBareHost) $valkeyIsIpv6 -}}
{{- $etcdTrimmed := list -}}
{{- range ((($root.Values.etcd.external | default dict).endpoints) | default list) -}}{{- $etcdTrimmed = append $etcdTrimmed (trim (toString .)) -}}{{- end -}}
{{- $etcdEndpoints := ternary "http://etcd:2379" (join "," $etcdTrimmed) $root.Values.etcd.enabled -}}
{{- $tempExt := $root.Values.temporal.external | default dict -}}
{{- $temporalHost := include "posthog.urlHost" (ternary "temporal" ($tempExt.host | default "") $root.Values.temporal.enabled) -}}
{{- $temporalPort := ternary "7233" (include "posthog.intDefault" (dict "value" $tempExt.port "default" 7233)) $root.Values.temporal.enabled -}}
{{- $temporalNamespace := ternary "default" (default "default" (trim (toString ($tempExt.namespace | default "")))) $root.Values.temporal.enabled -}}
{{- $temporalInsecure := ternary "true" (toString (not ($tempExt.tls | default false))) $root.Values.temporal.enabled -}}
{{- $temporalRetention := default "72h" (trim (toString ($root.Values.temporal.defaultNamespaceRetention | default ""))) -}}
{{- $siteUrl := include "posthog.siteUrl" $root -}}
{{- $livestreamHost := ternary (printf "%s/livestream" $siteUrl) "" $root.Values.features.livestream.enabled -}}
{{- $rustfsConsole := toString (dig "console" "enabled" true $root.Values.rustfs) -}}
{{- $rfExt := $root.Values.rustfs.external | default dict -}}
{{- $rfEp := trim (toString ($rfExt.endpoint | default "")) -}}
{{- $rfPubEp := trim (toString ($rfExt.publicEndpoint | default "")) -}}
{{- $s3Endpoint := ternary "http://rustfs-storage:19000" $rfEp $root.Values.rustfs.enabled -}}
{{- $s3EndpointTrimmed := trimSuffix "/" $s3Endpoint -}}
{{- $s3Host := lower (include "posthog.urlHostNoPort" ((urlParse $s3EndpointTrimmed).host | default "")) -}}
{{- $s3WorkloadIdentity := and (not $root.Values.rustfs.enabled) ($rfExt.useWorkloadIdentity | default false) -}}
{{- $s3AwsStdRe := `^s3(?:[.-][a-z]{2,4}(?:-[a-z]+)+-[0-9]+)?\.amazonaws\.com(?:\.cn)?$` -}}
{{- $s3AwsVirtualHosted := and (not $root.Values.rustfs.enabled) (not ($rfExt.forcePathStyle | default false)) (regexMatch $s3AwsStdRe $s3Host) -}}
{{- /* Upstream frame_materialize.py hardcodes .amazonaws.com when NOTEBOOKS_FRAME_STORE_S3_ENDPOINT is empty, so preserve endpoint on AWS China (.amazonaws.com.cn). */ -}}
{{- $s3AwsIrVirtualHosted := and $s3WorkloadIdentity $s3AwsVirtualHosted (not (hasSuffix ".amazonaws.com.cn" $s3Host)) -}}
{{- $notebooksFrameS3Endpoint := ternary "" $s3EndpointTrimmed $s3AwsIrVirtualHosted -}}
{{- $keyedChS3StagingEndpoint := ternary "" $s3EndpointTrimmed $s3WorkloadIdentity -}}
{{- $s3PublicEndpoint := ternary $siteUrl (default $rfEp $rfPubEp) $root.Values.rustfs.enabled -}}
{{- $s3PublicEndpointTrimmed := trimSuffix "/" $s3PublicEndpoint -}}
{{- $s3PubHost := lower (include "posthog.urlHostNoPort" ((urlParse $s3PublicEndpointTrimmed).host | default "")) -}}
{{- $s3PubAwsVirtualHosted := and (not $root.Values.rustfs.enabled) (not ($rfExt.forcePathStyle | default false)) (regexMatch $s3AwsStdRe $s3PubHost) -}}
{{- $s3PathStyleEndpoint := ternary "" $s3EndpointTrimmed $s3AwsVirtualHosted -}}
{{- $s3PathStylePublicEndpoint := ternary "" $s3PublicEndpointTrimmed $s3PubAwsVirtualHosted -}}
{{- $s3Region := ternary "us-east-1" (default "us-east-1" (trim (toString ($rfExt.region | default "")))) $root.Values.rustfs.enabled -}}
{{- $s3PathStyle := ternary "true" (toString ($rfExt.forcePathStyle | default false)) $root.Values.rustfs.enabled -}}
{{- $rfAccessKey := trim (toString ($root.Values.rustfs.accessKey | default "")) -}}
{{- $s3AccessKey := ternary $rfAccessKey (trim (toString ($rfExt.accessKey | default ""))) $root.Values.rustfs.enabled -}}
{{- $s3ExtBuckets := $rfExt.buckets | default dict -}}
{{- $s3BucketGeneral := ternary "posthog" (default "posthog" (trim (toString ($s3ExtBuckets.general | default "")))) $root.Values.rustfs.enabled -}}
{{- $s3BucketAi := ternary "ai-blobs" (default "ai-blobs" (trim (toString ($s3ExtBuckets.aiBlobs | default "")))) $root.Values.rustfs.enabled -}}
{{- $s3BucketReplay := ternary "posthog-replay" (default "posthog-replay" (trim (toString ($s3ExtBuckets.replay | default "")))) $root.Values.rustfs.enabled -}}
{{- $_ := set $root $cacheKey (dict
  "@SITE_URL@" $siteUrl
  "@LIVESTREAM_HOST@" $livestreamHost
  "@CYMBAL_BASE_URL@" (printf "http://cymbal.%s.svc.%s:3302" $root.Release.Namespace (include "posthog.clusterDomain" $root))
  "@RUSTFS_ACCESS_KEY@" $rfAccessKey
  "@RUSTFS_CONSOLE_ENABLE@" $rustfsConsole
  "@PG_HOST@" $pgHost
  "@PG_PORT@" $pgPort
  "@PG_USER@" $pgUser
  "@PG_TLS_ENABLED@" (toString $pgTls)
  "@PG_TLS_DISABLE_HOST_VERIFICATION@" (toString $pgTlsDisableVerify)
  "@PG_SQL_HOST_VERIFICATION@" (toString $pgSqlHostVerify)
  "@PG_TLS_SERVER_NAME@" $pgTlsServerName
  "@PG_TLS_CA_FILE@" $pgTlsCaFile
  "@REDIS_HOST@" $redisHost
  "@REDIS_URL_HOST@" $redisUrlHost
  "@REDIS_IOREDIS_HOST@" $redisIoredisHost
  "@REDIS_PORT@" $redisPort
  "@REDIS_TLS@" $redisTls
  "@REDIS_URL@" $redisUrl
  "@VALKEY_HOST@" $valkeyHost
  "@VALKEY_PORT@" $valkeyPort
  "@VALKEY_TLS@" $valkeyTls
  "@ETCD_ENDPOINTS@" $etcdEndpoints
  "@TEMPORAL_HOST@" $temporalHost
  "@TEMPORAL_PORT@" $temporalPort
  "@TEMPORAL_NAMESPACE@" $temporalNamespace
  "@TEMPORAL_INSECURE@" $temporalInsecure
  "@TEMPORAL_NAMESPACE_RETENTION@" $temporalRetention
  "@OBJECT_STORAGE_ENDPOINT@" $s3Endpoint
  "@BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT@" $s3EndpointTrimmed
  "@NOTEBOOKS_FRAME_STORE_S3_ENDPOINT@" $notebooksFrameS3Endpoint
  "@CLICKHOUSE_KEYED_S3_STAGING_ENDPOINT@" $keyedChS3StagingEndpoint
  "@OBJECT_STORAGE_PUBLIC_ENDPOINT@" $s3PublicEndpoint
  "@S3_PATH_STYLE_ENDPOINT@" $s3PathStyleEndpoint
  "@S3_PATH_STYLE_PUBLIC_ENDPOINT@" $s3PathStylePublicEndpoint
  "@OBJECT_STORAGE_REGION@" $s3Region
  "@OBJECT_STORAGE_FORCE_PATH_STYLE@" $s3PathStyle
  "@OBJECT_STORAGE_ACCESS_KEY@" $s3AccessKey
  "@OBJECT_STORAGE_BUCKET@" $s3BucketGeneral
  "@AI_BLOB_S3_BUCKET@" $s3BucketAi
  "@REPLAY_S3_BUCKET@" $s3BucketReplay) -}}
{{- end -}}
{{- $tokens := index $root $cacheKey -}}
{{- if hasKey $tokens .value -}}
{{- index $tokens .value | default "" -}}
{{- else -}}
{{- .value -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Resolve one configuration layer. A Secret reference wins over a literal at the same layer. */}}
{{- define "posthog.envLayer" -}}
{{- $entries := dict -}}
{{- $pgSecretName := $.secret -}}
{{- $pgHasSecret := true -}}
{{- $pgKeyMap := dict -}}
{{- $redisUrlSecretKey := "" -}}
{{- $redisSecretName := $.secret -}}
{{- $rustfsSecretName := $.secret -}}
{{- $rustfsSecretKey := "OBJECT_STORAGE_SECRET_ACCESS_KEY" -}}
{{- $rustfsAccessKeySecretKey := "" -}}
{{- if and $.expand (not $.expand.Values.postgres.enabled) -}}
{{- $pgExt := $.expand.Values.postgres.external | default dict -}}
{{- $authSec := trim (toString (dig "existingSecret" "" ($.expand.Values.auth | default dict) | default "")) -}}
{{- $pgExtSec := trim (toString ($pgExt.existingSecret | default "")) -}}
{{- $pgHasSecret = or (not (empty $authSec)) (not (empty $pgExtSec)) -}}
{{- $pgSecretName = default $.secret $pgExtSec -}}
{{- $pgKeyMap = dict
  "DATABASE_URL" (default "DATABASE_URL" (trim (toString ($pgExt.databaseUrlSecretKey | default ""))))
  "CYCLOTRON_NODE_DATABASE_URL" (default "CYCLOTRON_NODE_DATABASE_URL" (trim (toString ($pgExt.cyclotronDatabaseUrlSecretKey | default ""))))
  "POSTGRES_PASSWORD" (default "POSTGRES_PASSWORD" (trim (toString ($pgExt.passwordSecretKey | default "")))) -}}
{{- end -}}
{{- if and $.expand (not $.expand.Values.redis.enabled) -}}
{{- $redisExt := $.expand.Values.redis.external | default dict -}}
{{- $redisUrlSecretKey = trim (toString ($redisExt.urlSecretKey | default "")) -}}
{{- if $.pythonRedis -}}
{{- $redisUrlSecretKey = default $redisUrlSecretKey (trim (toString ($redisExt.pythonUrlSecretKey | default ""))) -}}
{{- end -}}
{{- $redisSecretName = default $.secret (trim (toString ($redisExt.existingSecret | default ""))) -}}
{{- end -}}
{{- $rustfsWorkloadIdentity := false -}}
{{- $authExistingSecret := false -}}
{{- $optionalAuthSecretKeys := list "CDP_LIQUID_VALIDATE_JWT_SECRET" "CDP_SEALED_STATE_KEYS" "CONVERSATIONS_TICKETS_JWT_SECRET" "CUSTOMER_ANALYTICS_ACCOUNTS_JWT_SECRET" "LIVESTREAM_AUTHORIZATION_SIGNING_KEYS" "TASKS_CREATE_JWT_SECRET" "WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET" "WORKFLOW_CLASSIFY_JWT_SECRET" "WORKFLOW_MESSAGE_OPT_OUT_JWT_SECRET" "WORKFLOW_SCOUT_RUN_JWT_SECRET" "WORKFLOW_SLACK_DM_TEAM_MEMBER_JWT_SECRET" "WORKFLOW_VISION_REQUEST_JWT_SECRET" "WORKFLOWS_CANCEL_JWT_SECRET" "WORKFLOWS_RESCHEDULE_JWT_SECRET" "WORKFLOWS_STEP_RESUME_JWT_SECRET" "WORKFLOWS_TRANSACTIONAL_EMAIL_JWT_SECRET" -}}
{{- if $.expand -}}
{{- $authExistingSecret = not (empty (trim (toString (dig "existingSecret" "" ($.expand.Values.auth | default dict) | default "")))) -}}
{{- end -}}
{{- if and $.expand (not $.expand.Values.rustfs.enabled) -}}
{{- $rfExt := $.expand.Values.rustfs.external | default dict -}}
{{- $rustfsWorkloadIdentity = $rfExt.useWorkloadIdentity | default false -}}
{{- $rustfsSecretName = default $.secret (trim (toString ($rfExt.existingSecret | default ""))) -}}
{{- $rustfsSecretKey = default "OBJECT_STORAGE_SECRET_ACCESS_KEY" (trim (toString ($rfExt.secretKeyKey | default ""))) -}}
{{- $rustfsAccessKeySecretKey = trim (toString ($rfExt.accessKeySecretKey | default "")) -}}
{{- end -}}
{{- range $name, $raw := .settings.env -}}
{{- if kindIs "invalid" $raw }}{{ continue }}{{ end -}}
{{- $value := include "posthog.scalarString" $raw -}}
{{- if and $.expand $.baseLayer $rustfsWorkloadIdentity (eq $value "@OBJECT_STORAGE_ACCESS_KEY@") -}}
{{- if and (eq ($.settings.image | default "") "node") (eq $name "SESSION_RECORDING_V2_S3_ACCESS_KEY_ID") -}}
{{- /* posthog-node session replay defaults key ID to 'any' even in production, overriding IAM/IRSA unless set to "". */ -}}
{{- $_ := set $entries $name (dict "value" "") -}}
{{- end -}}
{{- continue -}}
{{- end -}}
{{- if and $.expand (or (eq $value "@REDIS_URL@") (eq $value "@REDIS_IOREDIS_HOST@")) $redisUrlSecretKey -}}
{{- $_ := set $entries $name (dict "valueFrom" (dict "secretKeyRef" (dict "name" $redisSecretName "key" $redisUrlSecretKey))) -}}
{{- else if and $.expand $.baseLayer (not $.expand.Values.rustfs.enabled) (eq $value "@OBJECT_STORAGE_ACCESS_KEY@") $rustfsAccessKeySecretKey -}}
{{- $_ := set $entries $name (dict "valueFrom" (dict "secretKeyRef" (dict "name" $rustfsSecretName "key" $rustfsAccessKeySecretKey))) -}}
{{- else -}}
{{- with $.expand -}}
{{- $value = include "posthog.expandValue" (dict "root" . "value" $value "pythonRedis" ($.pythonRedis | default false)) -}}
{{- end -}}
{{- $_ := set $entries $name (dict "value" $value) -}}
{{- end -}}
{{- end -}}
{{- $pgOverrideEnvKeys := list "DATABASE_URL" "PERSONS_DB_READER_URL" "PERSONS_DB_WRITER_URL" "BEHAVIORAL_COHORTS_DATABASE_URL" "BEHAVIORAL_COHORTS_READ_DATABASE_URL" "PERSONS_DATABASE_URL" "CYCLOTRON_NODE_DATABASE_URL" "READ_DATABASE_URL" "WRITE_DATABASE_URL" "PERSONS_READ_DATABASE_URL" "PERSONS_WRITE_DATABASE_URL" "PRIMARY_DATABASE_URL" "FALLBACK_DATABASE_URL" "PGPASSWORD" "POSTGRES_PWD" -}}
{{- range $name, $key := .settings.secretEnv -}}
{{- if kindIs "invalid" $key }}{{ continue }}{{ end -}}
{{- if and $.expand $.baseLayer $rustfsWorkloadIdentity (eq $key "OBJECT_STORAGE_SECRET_ACCESS_KEY") -}}
{{- if and (eq ($.settings.image | default "") "node") (eq $name "SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY") -}}
{{- $_ := set $entries $name (dict "value" "") -}}
{{- end -}}
{{- continue -}}
{{- end -}}
{{- $secName := $.secret -}}
{{- $secKey := trim (toString $key) -}}
{{- if empty $secKey }}{{ continue }}{{ end -}}
{{- if and $.expand $.baseLayer (not $.expand.Values.rustfs.enabled) (eq $key "OBJECT_STORAGE_SECRET_ACCESS_KEY") -}}
{{- $secName = $rustfsSecretName -}}
{{- $secKey = $rustfsSecretKey -}}
{{- else if and $.expand $.baseLayer (not $.expand.Values.postgres.enabled) (hasKey $pgKeyMap $key) -}}
{{- if not $pgHasSecret }}{{ continue }}{{ end -}}
{{- $secName = $pgSecretName -}}
{{- $secKey = index $pgKeyMap $key -}}
{{- else if and (not $.baseLayer) (not (empty ($.pgExtSecret | default ""))) (has $name $pgOverrideEnvKeys) -}}
{{- $secName = $.pgExtSecret -}}
{{- end -}}
{{- $keyRef := dict "name" $secName "key" $secKey -}}
{{- if and $.baseLayer $authExistingSecret (eq $secName $.secret) (has $secKey $optionalAuthSecretKeys) -}}
{{- $_ := set $keyRef "optional" true -}}
{{- end -}}
{{- $_ := set $entries $name (dict "valueFrom" (dict "secretKeyRef" $keyRef)) -}}
{{- end -}}
{{- $entries | toJson -}}
{{- end -}}

{{/* Return map of env/secretEnv keys explicitly set to null at this layer and not set by the sibling map. */}}
{{- define "posthog.envNullKeys" -}}
{{- $out := dict -}}
{{- range $m := list (.settings.env | default dict) (.settings.secretEnv | default dict) -}}
{{- range $k, $v := $m -}}
{{- if and (kindIs "invalid" $v) (not (hasKey $.resolved $k)) }}{{- $_ := set $out $k true -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- define "posthog.warehouseEnv" -}}
{{- $wh := .Values.warehouse | default dict -}}
{{- include "posthog.envLayer" (dict "settings" $wh "secret" (default (include "posthog.secret" .) (trim (toString ($wh.existingSecret | default ""))))) -}}
{{- end -}}

{{/* Kubelet expands $(NAME) only against earlier entries. Emit referenced entries first. */}}
{{- define "posthog.orderedEnvEntry" -}}
{{- $name := .name -}}
{{- if not (hasKey .emitted $name) -}}
{{- if hasKey .visiting $name }}{{ fail (printf "Cyclic environment reference at %s" $name) }}{{ end -}}
{{- $_ := set .visiting $name true -}}
{{- $entry := index .entries $name -}}
{{- range $ref := regexFindAll `\$\$|\$\([^)]*\)` ($entry.value | default "") -1 -}}
{{- $dep := trimSuffix ")" (trimPrefix "$(" $ref) -}}
{{- if and (ne $ref "$$") (ne $dep $name) (hasKey $.entries $dep) -}}
{{- include "posthog.orderedEnvEntry" (dict "name" $dep "entries" $.entries "emitted" $.emitted "visiting" $.visiting) -}}
{{- end -}}
{{- end -}}
{{- $_ := unset .visiting $name -}}
{{- $_ := set .emitted $name true -}}
{{ printf "- %s\n" (merge (dict "name" $name) $entry | toJson) }}
{{- end -}}
{{- end -}}

{{- define "posthog.renderEnv" -}}
{{- $emitted := dict -}}
{{- $visiting := dict -}}
{{- range $name := keys .entries | sortAlpha -}}
{{- include "posthog.orderedEnvEntry" (dict "name" $name "entries" $.entries "emitted" $emitted "visiting" $visiting) -}}
{{- end -}}
{{- end -}}

{{- define "posthog.env" -}}
{{- $root := .root -}}
{{- $secret := include "posthog.secret" $root -}}
{{- $isPython := not (empty .workload.django) -}}
{{- $entries := include "posthog.envLayer" (dict "settings" .workload "expand" $root "secret" $secret "baseLayer" true "pythonRedis" $isPython) | fromJson -}}
{{- if not $root.Values.features.browserless.enabled -}}
{{- range $k := list "BROWSERLESS_CDP_URL" "HEATMAP_BROWSERLESS_URL" "HEATMAP_BROWSERLESS_SCREENSHOT_COOKIES_ENABLED" "BROWSERLESS_TOKEN" "HEATMAP_BROWSERLESS_TOKEN" -}}
{{- $_ := unset $entries $k -}}
{{- end -}}
{{- end -}}
{{- if not $root.Values.features.sessionReplay.enabled -}}
{{- range $k := list "CAPTURE_REPLAY_INTERNAL_URL" "RECORDING_API_URL" "RECORDING_API_JWT_SECRET" -}}
{{- $_ := unset $entries $k -}}
{{- end -}}
{{- if not .bootstrap -}}
{{- range $k := list "SESSION_RECORDING_V2_METADATA_SWITCHOVER" "SESSION_RECORDING_V2_S3_ACCESS_KEY_ID" "SESSION_RECORDING_V2_S3_BUCKET" "SESSION_RECORDING_V2_S3_ENDPOINT" "SESSION_RECORDING_V2_S3_REGION" "SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY" -}}
{{- $_ := unset $entries $k -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $root.Values.features.aiEvents.enabled -}}
{{- range $k := list "AI_BLOB_OFFLOAD_TEAMS" "AI_BLOB_S3_BUCKET" "AI_BLOB_S3_ENDPOINT" "AI_BLOB_S3_PREFIX" "AI_BLOB_S3_REGION" "AI_BLOB_S3_ACCESS_KEY_ID" "AI_BLOB_S3_SECRET_ACCESS_KEY" "CAPTURE_AI_INTERNAL_URL" -}}
{{- $_ := unset $entries $k -}}
{{- end -}}
{{- end -}}
{{- if not $root.Values.features.logsMetricsTraces.enabled -}}
{{- $_ := unset $entries "METRICS_RECORDING_RULES_INGEST_URL" -}}
{{- end -}}
{{- if not $root.Values.features.livestream.enabled -}}
{{- $_ := unset $entries "LIVESTREAM_AUTHORIZATION_SIGNING_KEYS" -}}
{{- end -}}
{{- $redisExt := not $root.Values.redis.enabled -}}
{{- $redisExtCfg := $root.Values.redis.external | default dict -}}
{{- $redisExtHost := include "posthog.bareHost" ($redisExtCfg.host | default "") -}}
{{- $redisExtTls := and $redisExt ($redisExtCfg.tls | default false) -}}
{{- $redisExtUrlSec := and $redisExt (not (empty (trim (toString ($redisExtCfg.urlSecretKey | default ""))))) -}}
{{- $redisExtPyUrlSec := and $redisExt (not (empty (trim (toString ($redisExtCfg.pythonUrlSecretKey | default ""))))) -}}
{{- $redisExtIpv6 := and $redisExt (contains ":" $redisExtHost) -}}
{{- $redisNodeUrlFallback := or $redisExtTls $redisExtUrlSec $redisExtIpv6 -}}
{{- $redisDjangoUrlFallback := or $redisExtTls $redisExtUrlSec $redisExtPyUrlSec -}}
{{- $valkeyExt := $root.Values.valkey.external | default dict -}}
{{- $valkeyPlainUnauth := or $root.Values.valkey.enabled (and (not ($valkeyExt.tls | default false)) (empty (trim (toString ($valkeyExt.passwordSecretKey | default ""))))) -}}
{{- $vkHost := "" -}}
{{- $vkPort := "" -}}
{{- if $valkeyPlainUnauth -}}
{{- $vkHost = include "posthog.urlHost" (ternary "valkey" (include "posthog.bareHost" ($valkeyExt.host | default "")) $root.Values.valkey.enabled) -}}
{{- $vkPort = ternary "6379" (include "posthog.intDefault" (dict "value" $valkeyExt.port "default" 6379)) $root.Values.valkey.enabled -}}
{{- end -}}
{{- if $redisNodeUrlFallback -}}
{{- /* posthog-node natively falls back to REDIS_URL when *_REDIS_HOST is empty, avoiding plaintext password logging in cdp-services.js and ioredis bare-IPv6 parse errors. */ -}}
{{- range $prefix := list "CDP_REDIS" "LOGS_REDIS" "METRICS_REDIS" "TRACES_REDIS" "COOKIELESS_REDIS" -}}
{{- $hostKey := printf "%s_HOST" $prefix -}}
{{- $portKey := printf "%s_PORT" $prefix -}}
{{- if hasKey $entries $hostKey -}}
{{- $hostEntry := index $entries $hostKey -}}
{{- $hostVal := $hostEntry.value | default "" -}}
{{- if or (hasKey $hostEntry "valueFrom") (hasPrefix "redis://" $hostVal) (hasPrefix "rediss://" $hostVal) -}}
{{- $_ := set $entries $hostKey (dict "value" "") -}}
{{- $_ := unset $entries $portKey -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* recording-api requires SESSION_RECORDING_API_REDIS_HOST directly (sanitized via getRedisHost); unset separate port so URL port wins cleanly. */ -}}
{{- if hasKey $entries "SESSION_RECORDING_API_REDIS_HOST" -}}
{{- $recEntry := index $entries "SESSION_RECORDING_API_REDIS_HOST" -}}
{{- $recVal := $recEntry.value | default "" -}}
{{- if or (hasKey $recEntry "valueFrom") (hasPrefix "redis://" $recVal) (hasPrefix "rediss://" $recVal) -}}
{{- $_ := unset $entries "SESSION_RECORDING_API_REDIS_PORT" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (or $redisExtTls $redisExtUrlSec) (eq (.workload.image | default "") "feature-flags") -}}
{{- $_ := set $entries "COOKIELESS_DISABLED" (dict "value" "true") -}}
{{- if $valkeyPlainUnauth -}}
{{- $_ := set $entries "COOKIELESS_REDIS_HOST" (dict "value" $vkHost) -}}
{{- $_ := set $entries "COOKIELESS_REDIS_PORT" (dict "value" $vkPort) -}}
{{- else -}}
{{- $_ := unset $entries "COOKIELESS_REDIS_HOST" -}}
{{- $_ := unset $entries "COOKIELESS_REDIS_PORT" -}}
{{- end -}}
{{- end -}}
{{- $isBeat := eq (.workload.django | default "") "beat" -}}
{{- $skipWarehouse := .workload.skipWarehouse | default false -}}
{{- $hasWhEnvFrom := and $root.Values.features.dataWarehouse.enabled (not (empty (dig "envFrom" list ($root.Values.warehouse | default dict) | default list))) -}}
{{- $whUnsets := dict -}}
{{- if .workload.django -}}
{{- $defaults := dict -}}
{{- if and (not $isBeat) (not $skipWarehouse) -}}
{{- if not $hasWhEnvFrom -}}
{{- $_ := set $defaults "USE_LOCAL_SETUP" (ternary "true" "false" $root.Values.rustfs.enabled) -}}
{{- end -}}
{{- if not $redisDjangoUrlFallback -}}
{{- $_ := set $defaults "DATA_WAREHOUSE_REDIS_HOST" (include "posthog.expandValue" (dict "root" $root "value" "@REDIS_URL_HOST@")) -}}
{{- $_ := set $defaults "DATA_WAREHOUSE_REDIS_PORT" (include "posthog.expandValue" (dict "root" $root "value" "@REDIS_PORT@")) -}}
{{- else if $valkeyPlainUnauth -}}
{{- $_ := set $defaults "DATA_WAREHOUSE_REDIS_HOST" $vkHost -}}
{{- $_ := set $defaults "DATA_WAREHOUSE_REDIS_PORT" $vkPort -}}
{{- end -}}
{{- end -}}
{{- if not .bootstrap -}}
{{- $isReleaseTrust := eq $root.Values.django.proxyTrust.mode "release" -}}
{{- $trustedIPs := include "posthog.trustedProxyIPs" $root | fromJsonArray -}}
{{- $_ := set $defaults "IS_BEHIND_PROXY" "true" -}}
{{- $_ := set $defaults "TRUST_ALL_PROXIES" (toString $isReleaseTrust) -}}
{{- $_ := set $defaults "TRUSTED_PROXIES" (ternary "" (join "," $trustedIPs) $isReleaseTrust) -}}
{{- $_ := set $defaults "POSTHOG_SKIP_MIGRATION_CHECKS" "1" -}}
{{- if and (eq (.workload.django | default "") "web") (hasPrefix "http://" (include "posthog.siteUrl" $root)) -}}
{{- $_ := set $defaults "SECURE_COOKIES" "false" -}}
{{- $_ := set $defaults "SOCIAL_AUTH_REDIRECT_IS_HTTPS" "false" -}}
{{- end -}}
{{- end -}}
{{- range $name, $value := $defaults -}}
{{- if not (hasKey $entries $name) }}{{- $_ := set $entries $name (dict "value" $value) -}}{{- end -}}
{{- end -}}
{{- if and (not $isBeat) (not $skipWarehouse) $root.Values.features.dataWarehouse.enabled -}}
{{- $whLayer := include "posthog.warehouseEnv" $root | fromJson -}}
{{- $whUnsets = include "posthog.envNullKeys" (dict "settings" ($root.Values.warehouse | default dict) "resolved" $whLayer) | fromJson -}}
{{- range $name, $_ := $whUnsets -}}
{{- $_ := unset $entries $name -}}
{{- end -}}
{{- range $dwk := list "DATA_WAREHOUSE_REDIS_HOST" "DATA_WAREHOUSE_REDIS_PORT" -}}
{{- if hasKey $whLayer $dwk -}}
{{- $dwe := index $whLayer $dwk -}}
{{- if and (not (hasKey $dwe "valueFrom")) (empty (trim (toString ($dwe.value | default "")))) -}}
{{- $_ := unset $whLayer $dwk -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (or (hasKey $whLayer "DATA_WAREHOUSE_REDIS_HOST") (hasKey $whUnsets "DATA_WAREHOUSE_REDIS_HOST")) (not (hasKey $whLayer "DATA_WAREHOUSE_REDIS_PORT")) -}}
{{- $_ := unset $entries "DATA_WAREHOUSE_REDIS_PORT" -}}
{{- end -}}
{{- range $name, $entry := $whLayer -}}
{{- $_ := set $entries $name $entry -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $ovSettings := .overrides | default dict -}}
{{- $pgExtSecret := "" -}}
{{- if not $root.Values.postgres.enabled -}}
{{- $pgExtSecret = trim (toString (dig "external" "existingSecret" "" ($root.Values.postgres | default dict) | default "")) -}}
{{- end -}}
{{- $ovLayer := include "posthog.envLayer" (dict "settings" $ovSettings "secret" $secret "pgExtSecret" $pgExtSecret) | fromJson -}}
{{- $ovUnsets := include "posthog.envNullKeys" (dict "settings" $ovSettings "resolved" $ovLayer) | fromJson -}}
{{- range $name, $_ := $ovUnsets -}}
{{- $_ := unset $entries $name -}}
{{- end -}}
{{- range $prefix := list "DATA_WAREHOUSE_REDIS" "COOKIELESS_REDIS" "CDP_REDIS" "LOGS_REDIS" "METRICS_REDIS" "TRACES_REDIS" "SESSION_RECORDING_API_REDIS" "CDP_VALKEY" "CDP_FREQUENCY_CAP_VALKEY" "CDP_EMAIL_ATTACHMENTS_VALKEY" "SES_RATE_LIMITER_VALKEY" -}}
{{- $hostKey := printf "%s_HOST" $prefix -}}
{{- if or (hasKey $ovLayer $hostKey) (hasKey $ovUnsets $hostKey) -}}
{{- $portKey := printf "%s_PORT" $prefix -}}
{{- $tlsKey := printf "%s_TLS" $prefix -}}
{{- if not (hasKey $ovLayer $portKey) }}{{- $_ := unset $entries $portKey -}}{{- end -}}
{{- if not (hasKey $ovLayer $tlsKey) }}{{- $_ := unset $entries $tlsKey -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- range $name, $entry := $ovLayer -}}
{{- $_ := set $entries $name $entry -}}
{{- end -}}
{{- $psmEntry := get $entries "PLUGIN_SERVER_MODE" | default dict -}}
{{- $hasPluginServerMode := or (hasKey $psmEntry "valueFrom") (not (empty (trim (toString ($psmEntry.value | default ""))))) -}}
{{- if and (not $root.Values.features.aiEvents.enabled) (eq (.workload.image | default "") "node") (not $hasPluginServerMode) (not (hasKey $entries "NODEJS_CAPABILITY_GROUPS")) (not (hasKey $ovUnsets "NODEJS_CAPABILITY_GROUPS")) -}}
{{- $_ := set $entries "NODEJS_CAPABILITY_GROUPS" (dict "value" "cdp_workflows,realtime_cohorts") -}}
{{- end -}}
{{- if hasKey $ovLayer "DATABASE_URL" -}}
{{- $dbEntry := index $entries "DATABASE_URL" -}}
{{- $baseSecEnv := .workload.secretEnv | default dict -}}
{{- range $alias := list "PERSONS_DB_READER_URL" "PERSONS_DB_WRITER_URL" "PERSONS_DATABASE_URL" "BEHAVIORAL_COHORTS_DATABASE_URL" -}}
{{- if and (or (hasKey $entries $alias) (eq (toString (index $baseSecEnv $alias | default "")) "DATABASE_URL")) (not (hasKey $ovLayer $alias)) (not (hasKey $ovUnsets $alias)) -}}
{{- if contains "$(" ($dbEntry.value | default "") -}}
{{- $_ := set $entries $alias (dict "value" "$(DATABASE_URL)") -}}
{{- else -}}
{{- $_ := set $entries $alias $dbEntry -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- else if hasKey $ovUnsets "DATABASE_URL" -}}
{{- $baseSecEnv := .workload.secretEnv | default dict -}}
{{- range $alias := list "PERSONS_DB_READER_URL" "PERSONS_DB_WRITER_URL" "PERSONS_DATABASE_URL" "BEHAVIORAL_COHORTS_DATABASE_URL" -}}
{{- if and (eq (toString (index $baseSecEnv $alias | default "")) "DATABASE_URL") (not (hasKey $ovLayer $alias)) -}}
{{- $_ := unset $entries $alias -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $tempExtCfg := $root.Values.temporal.external | default dict -}}
{{- $tempTls := and (not $root.Values.temporal.enabled) ($tempExtCfg.tls | default false) -}}
{{- $tempCaKey := trim (toString ($tempExtCfg.clientRootCaSecretKey | default "")) -}}
{{- $tempCertKey := trim (toString ($tempExtCfg.clientCertSecretKey | default "")) -}}
{{- $tempKeyKey := trim (toString ($tempExtCfg.clientKeySecretKey | default "")) -}}
{{- if and $tempTls (not (empty $tempCaKey)) (not (empty $tempCertKey)) (not (empty $tempKeyKey)) (hasKey $entries "TEMPORAL_HOST") -}}
{{- $tempSec := default $secret (trim (toString ($tempExtCfg.existingSecret | default ""))) -}}
{{- $tempPairs := list (list "TEMPORAL_CLIENT_CERT" $tempCertKey) (list "TEMPORAL_CLIENT_KEY" $tempKeyKey) -}}
{{- if ne (.workload.image | default "") "cymbal" -}}
{{- $tempPairs = prepend $tempPairs (list "TEMPORAL_CLIENT_ROOT_CA" $tempCaKey) -}}
{{- end -}}
{{- range $pair := $tempPairs -}}
{{- $envK := index $pair 0 -}}
{{- $secK := index $pair 1 -}}
{{- if and (not (hasKey $ovUnsets $envK)) (not (hasKey $ovLayer $envK)) -}}
{{- $_ := set $entries $envK (dict "valueFrom" (dict "secretKeyRef" (dict "name" $tempSec "key" $secK))) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $valkeyExtCfg := $root.Values.valkey.external | default dict -}}
{{- $valkeyPwKey := trim (toString ($valkeyExtCfg.passwordSecretKey | default "")) -}}
{{- if and (not $root.Values.valkey.enabled) (not (empty $valkeyPwKey)) -}}
{{- $valkeySec := default $secret (trim (toString ($valkeyExtCfg.existingSecret | default ""))) -}}
{{- range $prefix := list "CDP_VALKEY" "CDP_FREQUENCY_CAP_VALKEY" "CDP_EMAIL_ATTACHMENTS_VALKEY" "SES_RATE_LIMITER_VALKEY" -}}
{{- $hostKey := printf "%s_HOST" $prefix -}}
{{- $pwKey := printf "%s_PASSWORD" $prefix -}}
{{- if and (hasKey $entries $hostKey) (not (hasKey $ovUnsets $pwKey)) (not (hasKey $ovLayer $pwKey)) (not (hasKey $ovLayer $hostKey)) -}}
{{- $hostEntry := index $entries $hostKey -}}
{{- if or (hasKey $hostEntry "valueFrom") (not (empty (trim (toString ($hostEntry.value | default ""))))) -}}
{{- $_ := set $entries $pwKey (dict "valueFrom" (dict "secretKeyRef" (dict "name" $valkeySec "key" $valkeyPwKey))) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and .workload.django (not $isBeat) (not $skipWarehouse) -}}
{{- $dwUnsets := dict -}}
{{- range $k, $_ := $whUnsets -}}
{{- if not (hasKey $ovLayer $k) }}{{- $_ := set $dwUnsets $k true -}}{{- end -}}
{{- end -}}
{{- range $k, $_ := $ovUnsets -}}
{{- $_ := set $dwUnsets $k true -}}
{{- end -}}
{{- $useLocalUnset := hasKey $dwUnsets "USE_LOCAL_SETUP" -}}
{{- $useLocalEntry := get $entries "USE_LOCAL_SETUP" | default dict -}}
{{- $useLocalSecret := hasKey $useLocalEntry "valueFrom" -}}
{{- $useLocalFromEnvFrom := and $hasWhEnvFrom (not (hasKey $entries "USE_LOCAL_SETUP")) -}}
{{- $useLocalDeferred := or $useLocalUnset $useLocalSecret $useLocalFromEnvFrom -}}
{{- $useLocalRaw := ternary ($useLocalEntry.value | default "") (ternary "true" "false" $root.Values.rustfs.enabled) (hasKey $useLocalEntry "value") -}}
{{- $useLocal := and (not $useLocalDeferred) (or (and .bootstrap $root.Values.rustfs.enabled) $root.Values.features.dataWarehouse.enabled) (eq (include "posthog.isTruthy" $useLocalRaw) "true") -}}
{{- $injectLocalDefaults := and $useLocal (not $hasWhEnvFrom) -}}
{{- $bundledLocalPaths := and $injectLocalDefaults $root.Values.rustfs.enabled -}}
{{- if not $useLocalDeferred -}}
{{- $_ := set $entries "USE_LOCAL_SETUP" (dict "value" (ternary "true" "false" $useLocal)) -}}
{{- end -}}
{{- if $injectLocalDefaults -}}
{{- if and (not (hasKey $entries "DATAWAREHOUSE_LOCAL_BUCKET_REGION")) (not (hasKey $dwUnsets "DATAWAREHOUSE_LOCAL_BUCKET_REGION")) -}}
{{- $_ := set $entries "DATAWAREHOUSE_LOCAL_BUCKET_REGION" (dict "value" (include "posthog.expandValue" (dict "root" $root "value" "@OBJECT_STORAGE_REGION@"))) -}}
{{- end -}}
{{- if $bundledLocalPaths -}}
{{- $siteUrl := include "posthog.siteUrl" $root -}}
{{- $siteHostRaw := (urlParse $siteUrl).host -}}
{{- $siteUrlHost := include "posthog.urlHost" (include "posthog.urlHostNoPort" $siteHostRaw) -}}
{{- $whDomHost := ternary $siteUrlHost $siteHostRaw (hasPrefix "https://" $siteUrl) -}}
{{- $localPaths := dict "DATAWAREHOUSE_BUCKET" "data-warehouse" "DATAWAREHOUSE_BUCKET_DOMAIN" (printf "%s/data-warehouse" $whDomHost) "BUCKET_URL" "s3://data-warehouse/data-warehouse" "BUCKET_PATH" "data-warehouse" -}}
{{- range $key, $value := $localPaths -}}
{{- if and (not (get $entries $key)) (not (hasKey $dwUnsets $key)) -}}
{{- $_ := set $entries $key (dict "value" $value) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $aliases := dict -}}
{{- if $injectLocalDefaults -}}
{{- $_ := set $aliases "DATAWAREHOUSE_LOCAL_ACCESS_KEY" "OBJECT_STORAGE_ACCESS_KEY_ID" -}}
{{- $_ := set $aliases "DATAWAREHOUSE_LOCAL_ACCESS_SECRET" "OBJECT_STORAGE_SECRET_ACCESS_KEY" -}}
{{- end -}}
{{- if and (not $root.Values.rustfs.enabled) (not (hasKey $entries "AWS_REGION")) (not (hasKey $dwUnsets "AWS_REGION")) -}}
{{- $_ := set $entries "AWS_REGION" (dict "value" (include "posthog.expandValue" (dict "root" $root "value" "@OBJECT_STORAGE_REGION@"))) -}}
{{- end -}}
{{- if hasKey $entries "AWS_REGION" }}{{- $_ := set $aliases "AWS_DEFAULT_REGION" "AWS_REGION" -}}{{- end -}}
{{- range $alias, $source := $aliases -}}
{{- if and (not (hasKey $entries $alias)) (not (hasKey $dwUnsets $alias)) (hasKey $entries $source) -}}
{{- $entry := index $entries $source -}}
{{- if contains "$(" ($entry.value | default "") -}}
{{- $_ := set $entries $alias (dict "value" (printf "$(%s)" $source)) -}}
{{- else -}}
{{- $_ := set $entries $alias $entry -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and .workload.podIP (not (hasKey $entries "POD_IP")) (not (hasKey $ovUnsets "POD_IP")) -}}
{{- $_ := set $entries "POD_IP" (dict "valueFrom" (dict "fieldRef" (dict "fieldPath" "status.podIP"))) -}}
{{- end -}}
{{- if and .workload.podName (not (hasKey $entries "POD_NAME")) (not (hasKey $ovUnsets "POD_NAME")) -}}
{{- $_ := set $entries "POD_NAME" (dict "valueFrom" (dict "fieldRef" (dict "fieldPath" "metadata.name"))) -}}
{{- end -}}
{{- include "posthog.renderEnv" (dict "entries" $entries) -}}
{{- end -}}
