{{/* Merge mutually-exclusive K8s handler maps (probes or lifecycle hooks) while honoring 2-file null/{} reverts. */}}
{{- define "posthog.mergeHandlers" -}}
{{- $base := deepCopy (.base | default dict) -}}
{{- $ov := .override -}}
{{- $handlers := ternary (uniq (concat (keys $base) (keys $ov))) .handlers (.allExclusive | default false) -}}
{{- $ovActive := dict -}}
{{- $ovClean := deepCopy $ov -}}
{{- range $h := $handlers -}}
{{- if hasKey $ov $h -}}
{{- $hv := index $ov $h -}}
{{- if or (kindIs "invalid" $hv) (and (kindIs "map" $hv) (eq (len $hv) 0)) -}}
{{- $base = omit $base $h -}}
{{- $ovClean = omit $ovClean $h -}}
{{- else if kindIs "map" $hv -}}
{{- $mh := include "posthog.mergeDict" (dict "base" (index $base $h | default dict) "override" $hv) | fromJson -}}
{{- $base = omit $base $h -}}
{{- if gt (len $mh) 0 -}}
{{- $_ := set $ovActive $h true -}}
{{- $_ := set $ovClean $h $mh -}}
{{- else -}}
{{- $ovClean = omit $ovClean $h -}}
{{- end -}}
{{- else -}}
{{- $base = omit $base $h -}}
{{- $_ := set $ovActive $h true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if gt (len $ovActive) 0 -}}
{{- range $h := $handlers -}}
{{- if not (hasKey $ovActive $h) }}{{- $base = omit $base $h -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- $merged := include "posthog.mergeDict" (dict "base" $base "override" $ovClean) | fromJson -}}
{{- $keep := gt (len $merged) 0 -}}
{{- if and $keep (.requireHandler | default false) -}}
{{- $keep = false -}}
{{- range $h := $handlers -}}
{{- if and (hasKey $merged $h) (kindIs "map" (index $merged $h)) (gt (len (index $merged $h)) 0) }}{{- $keep = true -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- ternary $merged dict $keep | toJson -}}
{{- end -}}

{{/* Merge a workload definition with values.workloads overrides and apply memory-aware auto-tuning. */}}
{{- define "posthog.workload" -}}
{{- $overrides := index (.root.Values.workloads | default dict) .name | default dict -}}
{{- $baseDefaults := deepCopy .defaults -}}
{{- with $baseDefaults.httpProbes -}}
{{- $p := int .port -}}
{{- $sp := .startupPath | default "/_readiness" -}}
{{- $rp := .readinessPath | default "/_readiness" -}}
{{- $lp := .livenessPath | default "/_liveness" -}}
{{- $_ := set $baseDefaults "startupProbe" (dict "httpGet" (dict "path" $sp "port" $p) "periodSeconds" 5 "timeoutSeconds" 3 "failureThreshold" 30) -}}
{{- $_ := set $baseDefaults "readinessProbe" (dict "httpGet" (dict "path" $rp "port" $p) "periodSeconds" 10 "timeoutSeconds" 5) -}}
{{- $_ := set $baseDefaults "livenessProbe" (dict "httpGet" (dict "path" $lp "port" $p) "periodSeconds" 15 "timeoutSeconds" 5 "failureThreshold" 3) -}}
{{- $_ := unset $baseDefaults "httpProbes" -}}
{{- end -}}
{{- $mergeOv := omit $overrides "dataService" "dataMounts" "env" "secretEnv" "nodeSelector" "tolerations" "securityContext" "podSecurityContext" "resources" "startupProbe" "readinessProbe" "livenessProbe" "lifecycle" -}}
{{- range $rk := list "replicas" "command" "args" "shmSizeLimit" "tmpSizeLimit" "terminationGracePeriodSeconds" "minReadySeconds" -}}
{{- if and (hasKey $mergeOv $rk) (kindIs "invalid" (index $mergeOv $rk)) }}{{- $mergeOv = omit $mergeOv $rk -}}{{- end -}}
{{- end -}}
{{- $w := include "posthog.mergeDict" (dict "base" $baseDefaults "override" $mergeOv) | fromJson -}}
{{- if hasKey $overrides "lifecycle" -}}
{{- $lcOv := index $overrides "lifecycle" -}}
{{- if or (kindIs "invalid" $lcOv) (and (kindIs "map" $lcOv) (eq (len $lcOv) 0)) -}}
{{- $_ := unset $w "lifecycle" -}}
{{- else if kindIs "map" $lcOv -}}
{{- $lc := deepCopy (index $w "lifecycle" | default dict) -}}
{{- range $hk, $hv := $lcOv -}}
{{- if or (kindIs "invalid" $hv) (and (kindIs "map" $hv) (eq (len $hv) 0)) -}}
{{- $_ := unset $lc $hk -}}
{{- else if and (kindIs "map" $hv) (or (eq $hk "preStop") (eq $hk "postStart")) -}}
{{- $mh := include "posthog.mergeHandlers" (dict "base" (index $lc $hk | default dict) "override" $hv "allExclusive" true) | fromJson -}}
{{- if gt (len $mh) 0 }}{{- $_ := set $lc $hk $mh -}}{{- else }}{{- $_ := unset $lc $hk -}}{{- end -}}
{{- else -}}
{{- $_ := set $lc $hk $hv -}}
{{- end -}}
{{- end -}}
{{- if gt (len $lc) 0 }}{{- $_ := set $w "lifecycle" $lc -}}{{- else }}{{- $_ := unset $w "lifecycle" -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- $probeHandlers := list "httpGet" "tcpSocket" "exec" "grpc" -}}
{{- range $pk := list "startupProbe" "readinessProbe" "livenessProbe" -}}
{{- if hasKey $overrides $pk -}}
{{- $ov := index $overrides $pk -}}
{{- if or (kindIs "invalid" $ov) (and (kindIs "map" $ov) (eq (len $ov) 0)) -}}
{{- $_ := unset $w $pk -}}
{{- else if kindIs "map" $ov -}}
{{- $merged := include "posthog.mergeHandlers" (dict "base" (index $w $pk | default dict) "override" $ov "handlers" $probeHandlers "requireHandler" true) | fromJson -}}
{{- if gt (len $merged) 0 }}{{- $_ := set $w $pk $merged -}}{{- else }}{{- $_ := unset $w $pk -}}{{- end -}}
{{- else -}}
{{- $_ := set $w $pk $ov -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $_ := set $w "resources" (include "posthog.workloadResources" (dict "root" .root "defaults" .defaults.resources "hasOverride" (hasKey $overrides "resources") "override" $overrides.resources) | fromJson) -}}
{{- if $w.django -}}
{{- $base := include "posthog.djangoDefaults" (dict "root" .root "profile" $w.django) | fromJson -}}
{{- range $k := list "env" "secretEnv" -}}
{{- $_ := set $w $k (include "posthog.mergeDict" (dict "base" (index $base $k | default dict) "override" (index $w $k | default dict)) | fromJson) -}}
{{- end -}}
{{- end -}}
{{- $hasCustomArgs := and (hasKey $overrides "args") (kindIs "slice" (index $overrides "args")) (gt (len (index $overrides "args")) 0) -}}
{{- if eq .name "postgres-db" -}}
{{- $limitBytes := int64 (include "posthog.memoryLimitBytes" (dict "resources" $w.resources "label" "PostgreSQL" "fallbackRequest" true)) -}}
{{- $sharedMB := int64 128 -}}
{{- $effCacheMB := int64 512 -}}
{{- $shmMB := int64 256 -}}
{{- if gt $limitBytes 0 -}}
{{- $totalMB := div $limitBytes 1048576 -}}
{{- $quarterMB := div $totalMB 4 -}}
{{- $halfMB := max (int64 1) (div $totalMB 2) -}}
{{- $sharedMB = min $halfMB (max (int64 16) (min (int64 4096) $quarterMB)) -}}
{{- $effCacheMB = max (int64 1) (div (mul $totalMB 3) 4) -}}
{{- $shmMB = $sharedMB -}}
{{- end -}}
{{- $pgConfig := dict
  "checkpoint_completion_target" "0.9"
  "effective_cache_size" (printf "%dMB" $effCacheMB)
  "idle_in_transaction_session_timeout" 60000
  "max_connections" (int (.root.Values.postgres.maxConnections | default 1000))
  "random_page_cost" "1.1"
  "shared_buffers" (printf "%dMB" $sharedMB) -}}
{{- range $k := keys (.root.Values.postgres.config | default dict) | sortAlpha -}}
{{- $v := index $.root.Values.postgres.config $k -}}
{{- if kindIs "invalid" $v -}}
{{- $_ := unset $pgConfig (lower $k) -}}
{{- else -}}
{{- $_ := set $pgConfig (lower $k) $v -}}
{{- end -}}
{{- end -}}
{{- $args := list "postgres" -}}
{{- range $k := keys $pgConfig | sortAlpha -}}
{{- $v := index $pgConfig $k -}}
{{- $s := include "posthog.scalarString" $v -}}
{{- $args = append $args "-c" -}}
{{- $args = append $args (printf "%s=%s" $k $s) -}}
{{- end -}}
{{- if not $hasCustomArgs }}{{- $_ := set $w "args" $args -}}{{- end -}}
{{- if empty (trim (toString ($overrides.shmSizeLimit | default ""))) }}{{- $_ := set $w "shmSizeLimit" (default (printf "%dMi" $shmMB) (trim (toString (.root.Values.postgres.shmSizeLimit | default "")))) -}}{{- end -}}
{{- else if or (eq .name "redis") (eq .name "valkey") -}}
{{- if not $hasCustomArgs -}}
{{- $args := $baseDefaults.args | default list -}}
{{- if eq .name "redis" -}}
{{- $args = concat $args (list "--maxmemory-policy" (default "volatile-lru" (trim (toString (.root.Values.redis.maxmemoryPolicy | default ""))))) -}}
{{- end -}}
{{- $limitBytes := int64 (include "posthog.memoryLimitBytes" (dict "resources" $w.resources "label" (title .name) "fallbackRequest" true)) -}}
{{- if gt $limitBytes 0 -}}
{{- /* Redis uses AOF; cap at 60% of limit for BGREWRITEAOF fork CoW headroom. Valkey is cache-only (--save "") so 75% is safe. */ -}}
{{- $maxMemMB := ternary (div (mul (div $limitBytes 1048576) 3) 5) (div (mul (div $limitBytes 1048576) 3) 4) (eq .name "redis") -}}
{{- if gt $maxMemMB 0 -}}
{{- $args = concat $args (list "--maxmemory" (printf "%dmb" $maxMemMB)) -}}
{{- end -}}
{{- end -}}
{{- $_ := set $w "args" $args -}}
{{- end -}}
{{- else if eq ($w.image | default "") "node" -}}
{{- $limitBytes := int64 (include "posthog.memoryLimitBytes" (dict "resources" $w.resources "label" .name)) -}}
{{- if gt $limitBytes 0 -}}
{{- /* Cap V8 old-space at 60% of limits.memory (skipping burstable Pods with no limit) for native librdkafka/GeoIP/S3 headroom and to lift V8's 4GB default cap on >8Gi Pods. */ -}}
{{- $heapMB := div (mul (div $limitBytes 1048576) 3) 5 -}}
{{- if ge $heapMB 128 -}}
{{- $env := deepCopy ($w.env | default dict) -}}
{{- if not (hasKey $env "NODE_OPTIONS") -}}
{{- $_ := set $env "NODE_OPTIONS" (printf "--max-old-space-size=%d" $heapMB) -}}
{{- $_ := set $w "env" $env -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $w | toJson -}}
{{- end -}}
