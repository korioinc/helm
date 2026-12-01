{{- define "posthog.clickhouseStateSecretName" -}}
{{- default (include "posthog.name" (dict "root" . "component" "clickhouse-state")) (trim (toString (.Values.clickhouse.existingStateSecret | default ""))) -}}
{{- end -}}

{{/* Standard Helm secret preservation when existingStateSecret is not supplied. */}}
{{- define "posthog.clickhouseStateData" -}}
{{- $name := include "posthog.clickhouseStateSecretName" . -}}
{{- $existing := lookup "v1" "Secret" .Release.Namespace $name -}}
{{- $data := deepCopy ($existing.data | default dict) -}}
{{- range $key := list "interserver-password" "management-password" "cluster-secret" -}}
{{- if empty (index $data $key) -}}
{{- $_ := set $data $key (randAlphaNum 32 | b64enc) -}}
{{- end -}}
{{- end -}}
{{- if empty (index $data "keeper-identity") -}}
{{- $_ := set $data "keeper-identity" (printf "clickhouse:%s" (randAlphaNum 32) | b64enc) -}}
{{- end -}}
{{- if empty (index $data "named-collections-key") -}}
{{- $_ := set $data "named-collections-key" (randBytes 16 | b64dec | printf "%x" | b64enc) -}}
{{- end -}}
{{- $data | toJson -}}
{{- end -}}

{{/* Auto-scale ClickHouse caches and query limits to limits.memory (falling back to requests.memory). */}}
{{- define "posthog.clickhouseMemory" -}}
{{- $s := .Values.clickhouse.settings | default dict -}}
{{- $chRes := include "posthog.cleanResources" (dict "resources" .Values.clickhouse.resources) | fromJson -}}
{{- $limitBytes := int64 (include "posthog.memoryLimitBytes" (dict "resources" $chRes "label" "ClickHouse" "fallbackRequest" true)) -}}
{{- $maxQuery := int64 10000000000 -}}
{{- $markCache := int64 1073741824 -}}
{{- $extGroup := int64 0 -}}
{{- $extSort := int64 0 -}}
{{- $ratioStr := "0.8" -}}
{{- if not (kindIs "invalid" $s.maxServerMemoryUsageToRamRatio) -}}
{{- $rs := trim (include "posthog.scalarString" $s.maxServerMemoryUsageToRamRatio) -}}
{{- if ne $rs "" }}{{- $ratioStr = $rs -}}{{- end -}}
{{- end -}}
{{- $ratio := float64 $ratioStr -}}
{{- if gt $limitBytes 0 -}}
{{- $usableBytes := ternary (mulf (float64 $limitBytes) $ratio) (float64 $limitBytes) (gt $ratio 0.0) -}}
{{- $maxQuery = int64 (printf "%.0f" (mulf $usableBytes 0.75)) -}}
{{- $extGroup = int64 (printf "%.0f" (mulf $usableBytes 0.375)) -}}
{{- $extSort = $extGroup -}}
{{- $rawMark := int64 (printf "%.0f" (mulf (float64 $limitBytes) 0.125)) -}}
{{- $markCap := max (int64 1) (int64 (printf "%.0f" (mulf $usableBytes 0.25))) -}}
{{- $markCache = min $markCap (max (int64 268435456) (min (int64 10737418240) $rawMark)) -}}
{{- end -}}
{{- $maxMem := include "posthog.intDefault" (dict "value" $s.maxMemoryUsage "default" "") -}}
{{- if ne $maxMem "" -}}
{{- $maxQuery = int64 $maxMem -}}
{{- if gt $maxQuery 0 -}}
{{- $halfQuery := div $maxQuery 2 -}}
{{- if or (eq $extGroup 0) (gt $extGroup $halfQuery) }}{{ $extGroup = $halfQuery }}{{ end -}}
{{- if or (eq $extSort 0) (gt $extSort $halfQuery) }}{{ $extSort = $halfQuery }}{{ end -}}
{{- end -}}
{{- end -}}
{{- with (include "posthog.intDefault" (dict "value" $s.markCacheSize "default" "")) }}{{ $markCache = int64 . }}{{- end -}}
{{- with (include "posthog.intDefault" (dict "value" $s.maxBytesBeforeExternalGroupBy "default" "")) }}{{ $extGroup = int64 . }}{{- end -}}
{{- with (include "posthog.intDefault" (dict "value" $s.maxBytesBeforeExternalSort "default" "")) }}{{ $extSort = int64 . }}{{- end -}}
{{- $uncompressed := int64 (include "posthog.intDefault" (dict "value" $s.uncompressedCacheSize "default" 0)) -}}
{{- dict
  "maxServerMemoryUsageToRamRatio" $ratioStr
  "maxMemoryUsage" (printf "%d" $maxQuery)
  "markCacheSize" (printf "%d" $markCache)
  "uncompressedCacheSize" (printf "%d" $uncompressed)
  "maxBytesBeforeExternalGroupBy" (printf "%d" $extGroup)
  "maxBytesBeforeExternalSort" (printf "%d" $extSort) | toJson -}}
{{- end -}}

{{/* ConfigMap items projected into the ClickHouse server. Use 50- prefix so chart XML
     loads after operator base configs (00-*) and before operator 99-extra-*.yaml. */}}
{{- define "posthog.clickhouseServerVolumes" -}}
- name: posthog-server-config
  configMap:
    name: {{ .Release.Name }}-assets
    items:
      - {key: clickhouse--server.xml, path: 50-posthog-server.xml}
      - {key: clickhouse--cluster.xml, path: 50-posthog-cluster.xml}
      - {key: clickhouse--replica-role.xml, path: 50-posthog-replica.xml}
- name: posthog-users-config
  configMap:
    name: {{ .Release.Name }}-assets
    items:
      - {key: clickhouse--users.xml, path: 50-posthog-users.xml}
- name: posthog-functions-config
  configMap:
    name: {{ .Release.Name }}-assets
    items:
      - {key: clickhouse--user_defined_function.xml, path: user_defined_function.xml}
{{- end -}}

{{- define "posthog.clickhouseServerAssets" -}}
{{- $assets := include "posthog.moduleMaps" (dict "root" . "file" "assets.yaml") | fromJson -}}
{{- $mounted := dict -}}
{{- range (include "posthog.clickhouseServerVolumes" . | fromYamlArray) -}}
{{- range .configMap.items -}}
{{- $path := required (printf "Unknown mounted asset %s" .key) (index $assets .key) -}}
{{- $_ := set $mounted .key (include "posthog.assetContent" (dict "root" $ "path" $path)) -}}
{{- end -}}
{{- end -}}
{{- $mounted | toJson -}}
{{- end -}}

{{- define "posthog.clickhouseKafkaCollections" -}}
{{- list "msk_cluster" "warpstream_ingestion" "warpstream_calculated_events" "warpstream_replay" "warpstream_shared" "warpstream_cyclotron" "warpstream_logs" "warpstream_traces" "warpstream_metrics" | toJson -}}
{{- end -}}

{{- define "posthog.clickhouseApplicationGrantQueries" -}}
<query>GRANT ALL ON *.*</query>
<query>REVOKE ACCESS MANAGEMENT, NAMED COLLECTION ADMIN, SHOW NAMED COLLECTIONS SECRETS, displaySecretsInShowAndSelect ON *.*</query>
{{- end -}}

{{- define "posthog.clickhouseReadonlySystemGrantQueries" -}}
<query>GRANT SELECT ON default.*</query>
<query>GRANT SELECT ON posthog.*</query>
<query>GRANT SELECT ON system.*</query>
<query>REVOKE SELECT ON system.query_log</query>
<query>REVOKE SELECT ON system.query_thread_log</query>
<query>REVOKE SELECT ON system.query_views_log</query>
<query>REVOKE SELECT ON system.text_log</query>
<query>REVOKE SELECT ON system.session_log</query>
<query>REVOKE SELECT ON system.processes</query>
<query>REVOKE SELECT ON system.opentelemetry_span_log</query>
<query>REVOKE SELECT ON system.mutations</query>
<query>REVOKE SELECT ON system.distributed_ddl_queue</query>
<query>REVOKE SELECT ON system.zookeeper</query>
<query>REVOKE SELECT ON system.query_cache</query>
<query>REVOKE SELECT ON system.error_log</query>
<query>REVOKE SELECT ON system.crash_log</query>
<query>REVOKE SELECT ON system.trace_log</query>
<query>REVOKE SELECT ON system.backup_log</query>
<query>REVOKE SELECT ON system.s3queue_log</query>
<query>REVOKE SELECT ON system.asynchronous_insert_log</query>
<query>REVOKE SELECT ON system.users</query>
<query>REVOKE SELECT ON system.grants</query>
<query>REVOKE SELECT ON system.role_grants</query>
<query>REVOKE SELECT ON system.named_collections</query>
{{- end -}}

{{- define "posthog.clickhousePodName" -}}
{{- $name := include "posthog.name" (dict "root" .root "component" "clickhouse") -}}
{{- printf "%s-%d-%d-0" $name (int (.shard | default 0)) (int (.replica | default 0)) -}}
{{- end -}}

{{- define "posthog.clickhouseHost" -}}
{{- $name := include "posthog.name" (dict "root" .root "component" "clickhouse") -}}
{{- printf "%s.%s-headless.%s.svc.%s" (include "posthog.clickhousePodName" .) $name .root.Release.Namespace (include "posthog.clusterDomain" .root) -}}
{{- end -}}

{{- define "posthog.clickhouseHosts" -}}
{{- $hosts := list -}}
{{- range $shard := until (int (.Values.clickhouse.shards | default 1)) -}}
{{- range $replica := until (int ($.Values.clickhouse.replicas | default 1)) -}}
{{- $hosts = append $hosts (printf "http://%s:8123" (include "posthog.clickhouseHost" (dict "root" $ "shard" $shard "replica" $replica))) -}}
{{- end -}}
{{- end -}}
{{- $hosts | toJson -}}
{{- end -}}

{{/* Shared podTemplate scheduling, priority, imagePullSecrets, and grace period for ClickHouseCluster and KeeperCluster. */}}
{{- define "posthog.clickhousePodTemplateBase" -}}
{{- $root := .root -}}
{{- $scope := .scope -}}
nodeSelector: {{ include "posthog.nodeSelector" (dict "root" $root "scope" $scope) }}
{{- $tols := include "posthog.tolerations" (dict "root" $root "scope" $scope) | fromJsonArray }}
{{- with $tols }}
tolerations: {{ . | toJson }}
{{- end }}
{{- with (trim (toString ($scope.nodeHostnameKey | default ""))) }}
nodeHostnameKey: {{ . | quote }}
{{- end }}
{{- with (trim (toString ($scope.topologyZoneKey | default ""))) }}
topologyZoneKey: {{ . | quote }}
{{- end }}
{{- with (default (trim (toString ($root.Values.priorityClassName | default ""))) (trim (toString ($scope.priorityClassName | default "")))) }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- with $root.Values.imagePullSecrets }}
imagePullSecrets: {{ . | toJson }}
{{- end }}
terminationGracePeriodSeconds: {{ int (ternary 120 $scope.terminationGracePeriodSeconds (kindIs "invalid" $scope.terminationGracePeriodSeconds)) }}
{{- end -}}

{{/* Resolve effective ClickHouse/Keeper Prometheus exporter state (enabled, port, endpoint); memoized per render. */}}
{{- define "posthog.prometheusConfig" -}}
{{- $label := .label | default "prometheus" -}}
{{- $cacheKey := printf "_posthogProm:%s" $label -}}
{{- if not (hasKey .root $cacheKey) -}}
{{- $expVal := dig "exporters" "enabled" nil (.root.Values.metrics | default dict) -}}
{{- $explicitOff := and (kindIs "bool" $expVal) (not $expVal) -}}
{{- $enabled := eq (include "posthog.exportersEnabled" .root) "true" -}}
{{- $extra := .extraConfig | default dict -}}
{{- $port := 9363 -}}
{{- $endpoint := "/metrics" -}}
{{- if hasKey $extra "prometheus" -}}
{{- $p := index $extra "prometheus" -}}
{{- if or (kindIs "invalid" $p) (and (kindIs "bool" $p) (not $p)) -}}
{{- $enabled = false -}}
{{- else if and (kindIs "bool" $p) $p -}}
{{- if not $explicitOff }}{{- $enabled = true -}}{{- end -}}
{{- else if kindIs "map" $p -}}
{{- $pClean := include "posthog.compactDict" $p | fromJson -}}
{{- if not (and (gt (len $p) 0) (eq (len $pClean) 0)) -}}
{{- with (trim (toString (index $pClean "endpoint" | default ""))) -}}{{- $endpoint = . -}}{{- end -}}
{{- if hasKey $pClean "port" -}}
{{- $s := trim (include "posthog.scalarString" (index $pClean "port")) -}}
{{- $digits := regexReplaceAll "^0+" $s "" -}}
{{- if or (not (regexMatch "^[0-9]+$" $s)) (gt (len $digits) 5) }}{{- fail (printf "%s.port must be an integer 0..65535, got %q" $label $s) -}}{{- end -}}
{{- $port = atoi (default "0" $digits) -}}
{{- if gt $port 65535 }}{{- fail (printf "%s.port must be an integer 0..65535, got %d" $label $port) -}}{{- end -}}
{{- if eq $port 0 }}{{- $enabled = false -}}{{- else if not $explicitOff }}{{- $enabled = true -}}{{- end -}}
{{- else if not $explicitOff -}}
{{- $enabled = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $_ := set .root $cacheKey (dict "enabled" $enabled "port" $port "endpoint" $endpoint | toJson) -}}
{{- end -}}
{{- index .root $cacheKey -}}
{{- end -}}

{{/* Resolve ClickHouseCluster/KeeperCluster extraConfig with unified Prometheus defaults when enabled. */}}
{{- define "posthog.clickhouseExtraConfig" -}}
{{- $extra := include "posthog.compactDict" (.extraConfig | default dict) | fromJson -}}
{{- $prom := .prom -}}
{{- if $prom.enabled -}}
{{- if and (hasKey $extra "prometheus") (not (kindIs "map" (index $extra "prometheus"))) }}{{- $extra = omit $extra "prometheus" -}}{{- end -}}
{{- $extra = include "posthog.mergeDict" (dict "base" (dict "prometheus" (dict "endpoint" "/metrics" "port" 9363 "metrics" true "events" true "asynchronous_metrics" true)) "override" $extra) | fromJson -}}
{{- $pMap := index $extra "prometheus" | default dict -}}
{{- $_ := set $pMap "port" (int $prom.port) -}}
{{- $_ := set $pMap "endpoint" $prom.endpoint -}}
{{- $_ := set $extra "prometheus" $pMap -}}
{{- else -}}
{{- $extra = omit $extra "prometheus" -}}
{{- end -}}
{{- $extra | toJson -}}
{{- end -}}

{{/* Resolve ClickHouse Warehouse S3 env entries directly under dedicated non-AWS-SDK env names so they never shadow global IRSA/AWS SDK env vars; memoized per render. */}}
{{- define "posthog.clickhouseWarehouseS3" -}}
{{- if not (hasKey . "_posthogChWhS3") -}}
{{- $entries := dict -}}
{{- if .Values.features.dataWarehouse.enabled -}}
{{- $wh := include "posthog.warehouseEnv" . | fromJson -}}
{{- $chSettings := dict "env" (.Values.clickhouse.env | default dict) "secretEnv" (.Values.clickhouse.secretEnv | default dict) -}}
{{- $chOv := include "posthog.envLayer" (dict "settings" $chSettings "secret" (include "posthog.secret" .)) | fromJson -}}
{{- $ep := ternary (index $chOv "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT") (index $wh "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" | default dict) (hasKey $chOv "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT") -}}
{{- if hasKey $ep "valueFrom" -}}
{{- $_ := set $entries "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" $ep -}}
{{- else if not (empty (trim (toString ($ep.value | default "")))) -}}
{{- $_ := set $entries "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" (dict "value" (trim (toString $ep.value))) -}}
{{- end -}}
{{- if hasKey $entries "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" -}}
{{- $reg := index $wh "AWS_REGION" | default dict -}}
{{- if hasKey $chOv "WAREHOUSE_CLICKHOUSE_S3_REGION" -}}
{{- $reg = index $chOv "WAREHOUSE_CLICKHOUSE_S3_REGION" -}}
{{- else if hasKey $chOv "AWS_REGION" -}}
{{- $reg = index $chOv "AWS_REGION" -}}
{{- end -}}
{{- if or (hasKey $reg "valueFrom") (not (empty (trim (toString ($reg.value | default ""))))) -}}
{{- $_ := set $entries "WAREHOUSE_CLICKHOUSE_S3_REGION" $reg -}}
{{- end -}}
{{- $chCredOverride := false -}}
{{- range $k := list "WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID" "WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY" "WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN" "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "AWS_SESSION_TOKEN" -}}
{{- if hasKey $chOv $k }}{{- $chCredOverride = true -}}{{- end -}}
{{- end -}}
{{- range $pair := list (list "AWS_ACCESS_KEY_ID" "WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID") (list "AWS_SECRET_ACCESS_KEY" "WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY") (list "AWS_SESSION_TOKEN" "WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN") -}}
{{- $srcKey := index $pair 0 -}}
{{- $dstKey := index $pair 1 -}}
{{- $e := dict -}}
{{- if $chCredOverride -}}
{{- if hasKey $chOv $dstKey -}}
{{- $e = index $chOv $dstKey -}}
{{- else if hasKey $chOv $srcKey -}}
{{- $e = index $chOv $srcKey -}}
{{- end -}}
{{- else -}}
{{- $e = index $wh $srcKey | default dict -}}
{{- end -}}
{{- if or (hasKey $e "valueFrom") (not (empty (trim (toString ($e.value | default ""))))) -}}
{{- $_ := set $entries $dstKey $e -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $_ := set . "_posthogChWhS3" ($entries | toJson) -}}
{{- end -}}
{{- index . "_posthogChWhS3" -}}
{{- end -}}

{{/* Compute ClickHouse <remote_url_allow_hosts> regex list from siteUrl, external S3, and external Data Warehouse settings. */}}
{{- define "posthog.clickhouseRemoteUrlAllowHosts" -}}
{{- $s := .Values.clickhouse.settings | default dict -}}
{{- $allowHosts := list -}}
{{- if kindIs "slice" $s.remoteUrlAllowHosts -}}
{{- range $s.remoteUrlAllowHosts -}}
{{- if not (kindIs "invalid" .) -}}
{{- with (trim (toString .)) }}{{- $allowHosts = append $allowHosts . -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- else -}}
{{- if .Values.rustfs.enabled -}}
{{- $allowHosts = append $allowHosts "^rustfs-storage$" -}}
{{- end -}}
{{- with (urlParse (include "posthog.siteUrl" .)).host -}}
{{- $h := lower (include "posthog.urlHostNoPort" .) -}}
{{- if $h }}{{- $allowHosts = append $allowHosts (printf "^%s$" (regexQuoteMeta $h)) -}}{{- end -}}
{{- end -}}
{{- if not .Values.rustfs.enabled -}}
{{- $rfExt := .Values.rustfs.external | default dict -}}
{{- $extB := $rfExt.buckets | default dict -}}
{{- $extBuckets := list (default "posthog" (trim (toString ($extB.general | default "")))) -}}
{{- if .Values.features.aiEvents.enabled }}{{- $extBuckets = append $extBuckets (default "ai-blobs" (trim (toString ($extB.aiBlobs | default "")))) -}}{{- end -}}
{{- if .Values.features.sessionReplay.enabled }}{{- $extBuckets = append $extBuckets (default "posthog-replay" (trim (toString ($extB.replay | default "")))) -}}{{- end -}}
{{- range $epUrl := list (trim (toString ($rfExt.endpoint | default ""))) (trim (toString ($rfExt.publicEndpoint | default ""))) -}}
{{- with (urlParse $epUrl).host -}}
{{- $h := lower (include "posthog.urlHostNoPort" .) -}}
{{- if $h -}}
{{- $allowHosts = append $allowHosts (printf "^%s$" (regexQuoteMeta $h)) -}}
{{- if and (not ($rfExt.forcePathStyle | default false)) (ne (include "posthog.isIpHost" $h) "true") -}}
{{- range $b := $extBuckets -}}
{{- if $b -}}
{{- $allowHosts = append $allowHosts (printf "^%s\\.%s$" (regexQuoteMeta (lower $b)) (regexQuoteMeta $h)) -}}
{{- if regexMatch `^s3(?:-fips)?(?:\.dualstack)?(?:[.-][a-z]{2,4}(?:-[a-z]+)+-[0-9]+)?\.amazonaws\.com(?:\.cn)?$` $h -}}
{{- $awsSuffix := ternary "amazonaws.com.cn" "amazonaws.com" (hasSuffix ".amazonaws.com.cn" $h) -}}
{{- $s3Region := lower (default "us-east-1" (trim (toString ($rfExt.region | default "")))) -}}
{{- $allowHosts = append $allowHosts (printf "^%s\\.s3\\.%s$" (regexQuoteMeta (lower $b)) (regexQuoteMeta $awsSuffix)) -}}
{{- $allowHosts = append $allowHosts (printf "^%s\\.s3\\.%s\\.%s$" (regexQuoteMeta (lower $b)) (regexQuoteMeta $s3Region) (regexQuoteMeta $awsSuffix)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if .Values.features.dataWarehouse.enabled -}}
{{- $whEp := index (include "posthog.clickhouseWarehouseS3" . | fromJson) "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" | default dict -}}
{{- if not (hasKey $whEp "valueFrom") -}}
{{- $whEpVal := trim (toString ($whEp.value | default "")) -}}
{{- if eq (include "posthog.isValidHttpUrl" (dict "url" $whEpVal)) "true" -}}
{{- with (urlParse $whEpVal).host -}}
{{- $h := lower (include "posthog.urlHostNoPort" .) -}}
{{- if $h }}{{- $allowHosts = append $allowHosts (printf "^%s$" (regexQuoteMeta $h)) -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $wh := include "posthog.warehouseEnv" . | fromJson -}}
{{- $whDom := index $wh "DATAWAREHOUSE_BUCKET_DOMAIN" | default dict -}}
{{- if not (hasKey $whDom "valueFrom") -}}
{{- $whDomVal := trim (lower (toString ($whDom.value | default ""))) -}}
{{- if $whDomVal -}}
{{- $whDomUrl := ternary $whDomVal (printf "http://%s" $whDomVal) (or (hasPrefix "http://" $whDomVal) (hasPrefix "https://" $whDomVal)) -}}
{{- if eq (include "posthog.isValidHttpUrl" (dict "url" $whDomUrl)) "true" -}}
{{- $h := include "posthog.urlHostNoPort" ((urlParse $whDomUrl).host | default "") -}}
{{- if $h }}{{- $allowHosts = append $allowHosts (printf "^%s$" (regexQuoteMeta $h)) -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $allowHosts = uniq $allowHosts -}}
{{- end -}}
{{- $allowHosts | toJson -}}
{{- end -}}
