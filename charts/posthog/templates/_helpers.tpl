{{- define "posthog.name" -}}
{{- $name := printf "%s-%s" .root.Release.Name .component -}}
{{- if gt (len $name) 63 }}{{ fail (printf "Resource name %q exceeds 63 characters; shorten release name" $name) }}{{ end -}}
{{- $name -}}
{{- end -}}

{{/* Normalize clusterDomain (Kubernetes FQDN users sometimes configure with a trailing dot). */}}
{{- define "posthog.clusterDomain" -}}
{{- trimSuffix "." (trim (toString .Values.clusterDomain)) -}}
{{- end -}}

{{- define "posthog.labels" -}}
app.kubernetes.io/name: posthog
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{/* Return "true" for Django str_to_bool truthy values. */}}
{{- define "posthog.isTruthy" -}}
{{- if has (lower (trim (toString (. | default "")))) (list "1" "true" "t" "yes" "y" "on") -}}true{{- end -}}
{{- end -}}

{{/* Parse a non-negative base-10 integer string/scalar (stripping leading zeros), falling back to default on null/blank/invalid. */}}
{{- define "posthog.intDefault" -}}
{{- if kindIs "invalid" .value -}}
{{- .default -}}
{{- else -}}
{{- $s := trim (include "posthog.scalarString" .value) -}}
{{- ternary (default "0" (regexReplaceAll "^0+" $s "")) (toString .default) (regexMatch "^[0-9]+$" $s) -}}
{{- end -}}
{{- end -}}

{{/* Compact nulls, trim string values, and drop blank strings (preserving falsy numbers like 0 and booleans). */}}
{{- define "posthog.trimDict" -}}
{{- $out := dict -}}
{{- range $k, $v := (. | default dict) -}}
{{- if not (kindIs "invalid" $v) -}}
{{- if kindIs "string" $v -}}
{{- $tv := trim $v -}}
{{- if ne $tv "" }}{{- $_ := set $out $k $tv -}}{{- end -}}
{{- else -}}
{{- $_ := set $out $k $v -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/* Parse limits.memory (or requests.memory fallback) to integer bytes for memory-aware auto-tuning. */}}
{{- define "posthog.memoryLimitBytes" -}}
{{- $res := .resources | default dict -}}
{{- $memSpec := ternary (default (dig "requests" "memory" "" $res) (dig "limits" "memory" "" $res)) (dig "limits" "memory" "" $res) (.fallbackRequest | default false) -}}
{{- $s := trim (toString $memSpec) -}}
{{- if not $s -}}0
{{- else -}}
{{- $s = trimPrefix "+" $s -}}
{{- $units := dict "" 1 "n" 0.000000001 "u" 0.000001 "m" 0.001 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "Pi" 1125899906842624 "Ei" 1152921504606846976 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "P" 1000000000000000 "E" 1000000000000000000 -}}
{{- if regexMatch `^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$` $s -}}
{{- printf "%.0f" (float64 $s) -}}
{{- else if regexMatch `^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E|m|u|n)$` $s -}}
{{- $num := regexReplaceAll `(Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E|m|u|n)$` $s "" -}}
{{- $unit := trimPrefix $num $s -}}
{{- printf "%.0f" (mulf (float64 $num) (float64 (index $units $unit))) -}}
{{- else -}}
{{- fail (printf "Unsupported %s memory quantity %q" (default "container" .label) $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "posthog.claim" -}}
{{- $p := required (printf "persistence.%s is required when bundled %s is enabled" .component .component) (index (.root.Values.persistence | default dict) .component) -}}
{{- $name := default (printf "%s-%s-%s" .root.Release.Namespace .root.Release.Name .component) (trim (toString ($p.existingClaim | default ""))) -}}
{{- if gt (len $name) 63 }}{{ fail "PVC name must fit in 63 characters; shorten namespace/release or use existingClaim" }}{{ end -}}
{{- $name -}}
{{- end -}}

{{- define "posthog.image" -}}
{{- $i := .root.Values.image -}}
{{- if ne .key "posthog" }}{{ $i = index (.root.Values.images | default dict) .key }}{{ end -}}
{{- if not (kindIs "map" $i) }}{{ fail (printf "Image %q is missing or null in values; set repository and tag or digest" .key) }}{{ end -}}
{{- $repo := trim (toString ($i.repository | default "")) -}}
{{- if empty $repo }}{{ fail (printf "Image %q requires a non-empty repository" .key) }}{{ end -}}
{{- $tag := "" -}}
{{- if not (kindIs "invalid" $i.tag) }}{{- $tag = trim (include "posthog.scalarString" $i.tag) -}}{{- end -}}
{{- $digest := trim (toString ($i.digest | default "")) -}}
{{- if $digest -}}
{{ printf "%s@%s" $repo $digest }}
{{- else if $tag -}}
{{ printf "%s:%s" $repo $tag }}
{{- else -}}
{{ fail (printf "Set a tag or digest for image %s" .key) }}
{{- end -}}
{{- end -}}

{{- define "posthog.secret" -}}
{{ default (printf "%s-runtime" .Release.Name) (trim (toString (dig "existingSecret" "" (.Values.auth | default dict) | default ""))) }}
{{- end -}}

{{/* ClickHouse Operator v0.0.7 defaults tag=latest even when hash is set. */}}
{{- define "posthog.operatorImage" -}}
{{- if not (kindIs "map" .) }}{{ fail "Operator image configuration is missing or null; set repository and tag or digest" }}{{ end -}}
{{- $repo := trim (toString (.repository | default "")) -}}
{{- if empty $repo }}{{ fail "Operator image configuration requires a non-empty repository" }}{{ end -}}
{{- $tag := "" -}}
{{- if not (kindIs "invalid" .tag) }}{{- $tag = trim (include "posthog.scalarString" .tag) -}}{{- end -}}
{{- $digest := trim (toString (.digest | default "")) -}}
repository: {{ $repo | quote }}
{{- if $digest }}
tag: {{ printf "%s@%s" (default "pinned" $tag) $digest | quote }}
{{- else if $tag }}
tag: {{ $tag | quote }}
{{- else }}
{{ fail (printf "Set a tag or digest for image %s" $repo) }}
{{- end }}
{{- end -}}

{{- define "posthog.operatorStorage" -}}
{{- $size := trim (toString (.size | default "")) -}}
{{- if empty $size }}{{ fail "Storage PVC size must be a non-empty Kubernetes quantity" }}{{ end -}}
{{- $sc := trim (toString (.storageClass | default "")) -}}
accessModes: {{ .accessModes | default (list "ReadWriteOnce") | toJson }}
{{- if eq $sc "-" }}
storageClassName: ""
{{- else if $sc }}
storageClassName: {{ $sc | quote }}
{{- end }}
resources:
  requests:
    storage: {{ $size | quote }}
{{- end -}}

{{/* Component scheduling override: omit, null, or all-null 2-file revert inherits global; explicit {}/[] clears global. */}}
{{- define "posthog.nodeSelector" -}}
{{- if and (hasKey .scope "nodeSelector") (kindIs "map" (index .scope "nodeSelector")) -}}
{{- $raw := index .scope "nodeSelector" -}}
{{- $clean := include "posthog.compactDict" $raw | fromJson -}}
{{- if and (gt (len $raw) 0) (eq (len $clean) 0) -}}
{{- include "posthog.compactDict" .root.Values.nodeSelector -}}
{{- else -}}
{{- $clean | toJson -}}
{{- end -}}
{{- else -}}
{{- include "posthog.compactDict" .root.Values.nodeSelector -}}
{{- end -}}
{{- end -}}

{{- define "posthog.tolerations" -}}
{{- if and (hasKey .scope "tolerations") (not (kindIs "invalid" (index .scope "tolerations"))) -}}
{{- (.scope.tolerations | default list) | toJson -}}
{{- else -}}
{{- (.root.Values.tolerations | default list) | toJson -}}
{{- end -}}
{{- end -}}

{{/* Check whether built-in ClickHouse/Keeper/Kafka Prometheus exporters are enabled. */}}
{{- define "posthog.exportersEnabled" -}}
{{- $exp := dig "exporters" "enabled" nil (.Values.metrics | default dict) -}}
{{- if kindIs "bool" $exp -}}
{{- ternary "true" "false" $exp -}}
{{- else -}}
{{- ternary "true" "false" (.Values.metrics.serviceMonitor.enabled | default false) -}}
{{- end -}}
{{- end -}}

{{/* Extract hostname without port from a urlParse .host value (handles IPv4, DNS, and bracketed IPv6; rejects empty/non-numeric ports). */}}
{{- define "posthog.urlHostNoPort" -}}
{{- $h := trim (toString .) -}}
{{- if hasPrefix "[" $h -}}
{{- if regexMatch `^\[([^\]]+)\](?::[0-9]+)?$` $h -}}
{{- regexReplaceAll `^\[([^\]]+)\](?::[0-9]+)?$` $h "$1" -}}
{{- end -}}
{{- else if regexMatch `^([^:]+)(?::[0-9]+)?$` $h -}}
{{- regexReplaceAll `^([^:]+)(?::[0-9]+)?$` $h "$1" -}}
{{- end -}}
{{- end -}}

{{/* Strip optional IPv6 brackets from a host literal. */}}
{{- define "posthog.bareHost" -}}
{{- trimSuffix "]" (trimPrefix "[" (toString (. | default ""))) -}}
{{- end -}}

{{/* Format a host literal for URL authority (brackets IPv6 addresses). */}}
{{- define "posthog.urlHost" -}}
{{- $h := include "posthog.bareHost" . -}}
{{- ternary (printf "[%s]" $h) $h (contains ":" $h) -}}
{{- end -}}

{{/* Return "true" if a bare host (without port/brackets) is an IPv4 or IPv6 address literal. */}}
{{- define "posthog.isIpHost" -}}
{{- $h := trim (toString .) -}}
{{- ternary "true" "false" (or (contains ":" $h) (regexMatch `^[0-9]+(\.[0-9]+){3}$` $h)) -}}
{{- end -}}

{{/* Return "true" if input is a single valid IPv4 or bare IPv6 address (no brackets, port, CIDR prefix, or zone). */}}
{{- define "posthog.isValidIp" -}}
{{- $s := toString (. | default "") -}}
{{- $ipv4Re := `^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$` -}}
{{- $hexRe := `^[0-9a-fA-F]{1,4}$` -}}
{{- if regexMatch $ipv4Re $s -}}
true
{{- else if and (contains ":" $s) (regexMatch `^[0-9a-fA-F:.]+$` $s) -}}
{{- $halves := splitList "::" $s -}}
{{- if gt (len $halves) 2 -}}
false
{{- else -}}
{{- $valid := true -}}
{{- $groups := 0 -}}
{{- $hasCompress := eq (len $halves) 2 -}}
{{- $left := index $halves 0 -}}
{{- $right := "" -}}
{{- if $hasCompress -}}
{{- $right = index $halves 1 -}}
{{- end -}}
{{- if and $hasCompress (contains "." $left) -}}
{{- $valid = false -}}
{{- else -}}
{{- $leftParts := ternary list (splitList ":" $left) (empty $left) -}}
{{- $rightParts := ternary list (splitList ":" $right) (empty $right) -}}
{{- $tailParts := ternary $rightParts $leftParts $hasCompress -}}
{{- $headParts := ternary $leftParts list $hasCompress -}}
{{- range $p := $headParts -}}
{{- if not (regexMatch $hexRe $p) }}{{- $valid = false -}}{{- else }}{{- $groups = add $groups 1 -}}{{- end -}}
{{- end -}}
{{- $tLen := len $tailParts -}}
{{- range $i, $p := $tailParts -}}
{{- if and (eq (int $i) (int (sub $tLen 1))) (contains "." $p) -}}
{{- if not (regexMatch $ipv4Re $p) }}{{- $valid = false -}}{{- else }}{{- $groups = add $groups 2 -}}{{- end -}}
{{- else -}}
{{- if not (regexMatch $hexRe $p) }}{{- $valid = false -}}{{- else }}{{- $groups = add $groups 1 -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- if $hasCompress -}}
{{- if gt $groups 7 }}{{- $valid = false -}}{{- end -}}
{{- else -}}
{{- if ne $groups 8 }}{{- $valid = false -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- ternary "true" "false" $valid -}}
{{- end -}}
{{- else -}}
false
{{- end -}}
{{- end -}}

{{/* Inject a default labelSelector onto topologySpreadConstraints entries that omit or null it. */}}
{{- define "posthog.topologySpread" -}}
{{- $defaultSelector := dict "matchLabels" .matchLabels -}}
{{- $tsc := list -}}
{{- range (.constraints | default list) -}}
{{- $item := deepCopy . -}}
{{- if or (not (hasKey $item "labelSelector")) (kindIs "invalid" (index $item "labelSelector")) }}{{- $_ := set $item "labelSelector" $defaultSelector -}}{{- end -}}
{{- $tsc = append $tsc $item -}}
{{- end -}}
{{- $tsc | toJson -}}
{{- end -}}

{{/* Format a YAML scalar without float64 scientific notation for integer values. */}}
{{- define "posthog.scalarString" -}}
{{- if and (kindIs "float64" .) (eq (float64 (int64 .)) .) -}}
{{- printf "%d" (int64 .) -}}
{{- else -}}
{{- toString . -}}
{{- end -}}
{{- end -}}

{{/* Strip null values recursively from a map. */}}
{{- define "posthog.compactDict" -}}
{{- include "posthog.mergeDict" (dict "base" dict "override" (. | default dict)) -}}
{{- end -}}

{{/* Recursively merge maps while preserving explicit falsy/empty overrides (false, 0, "", [], {}), unsetting explicit nulls, and pruning nested maps emptied by null removal. */}}
{{- define "posthog.mergeDict" -}}
{{- $dst := dict -}}
{{- range $k, $v := (.base | default dict) -}}
{{- if kindIs "invalid" $v -}}
{{- else if kindIs "map" $v -}}
{{- $sub := include "posthog.mergeDict" (dict "base" dict "override" $v) | fromJson -}}
{{- if or (eq (len $v) 0) (gt (len $sub) 0) }}{{- $_ := set $dst $k $sub -}}{{- end -}}
{{- else -}}
{{- $_ := set $dst $k (deepCopy $v) -}}
{{- end -}}
{{- end -}}
{{- range $k, $v := (.override | default dict) -}}
{{- if kindIs "invalid" $v -}}
{{- $_ := unset $dst $k -}}
{{- else if kindIs "map" $v -}}
{{- $sub := include "posthog.mergeDict" (dict "base" (ternary (index $dst $k) dict (kindIs "map" (index $dst $k))) "override" $v) | fromJson -}}
{{- if and (gt (len $v) 0) (eq (len $sub) 0) }}{{- $_ := unset $dst $k -}}{{- else }}{{- $_ := set $dst $k $sub -}}{{- end -}}
{{- else -}}
{{- $_ := set $dst $k (deepCopy $v) -}}
{{- end -}}
{{- end -}}
{{- $dst | toJson -}}
{{- end -}}

{{/* Strip null/empty entries from a resources map while preserving K8s 1.32+ DRA claims. */}}
{{- define "posthog.cleanResources" -}}
{{- $res := .resources | default dict -}}
{{- $clean := dict -}}
{{- if kindIs "map" $res -}}
{{- range $section := list "requests" "limits" -}}
{{- $m := index $res $section -}}
{{- if kindIs "map" $m -}}
{{- $sub := include "posthog.trimDict" $m | fromJson -}}
{{- if gt (len $sub) 0 }}{{- $_ := set $clean $section $sub -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- $claims := index $res "claims" -}}
{{- if and (kindIs "slice" $claims) (gt (len $claims) 0) -}}
{{- $_ := set $clean "claims" $claims -}}
{{- end -}}
{{- end -}}
{{- $clean | toJson -}}
{{- end -}}

{{/* Three-tier resources merge (global -> module defaults -> user override); explicit {} or null clears inherited resources. */}}
{{- define "posthog.workloadResources" -}}
{{- $base := include "posthog.mergeDict" (dict "base" (.root.Values.resources | default dict) "override" (.defaults | default dict)) | fromJson -}}
{{- $merged := $base -}}
{{- if (.hasOverride | default false) -}}
{{- $ov := .override -}}
{{- if or (kindIs "invalid" $ov) (and (kindIs "map" $ov) (eq (len $ov) 0)) -}}
{{- $merged = dict -}}
{{- else if kindIs "map" $ov -}}
{{- $merged = dict -}}
{{- range $section := list "requests" "limits" -}}
{{- if hasKey $ov $section -}}
{{- $s := index $ov $section -}}
{{- if and (kindIs "map" $s) (gt (len $s) 0) -}}
{{- $_ := set $merged $section (include "posthog.mergeDict" (dict "base" (index $base $section | default dict) "override" $s) | fromJson) -}}
{{- end -}}
{{- else if hasKey $base $section -}}
{{- $_ := set $merged $section (deepCopy (index $base $section)) -}}
{{- end -}}
{{- end -}}
{{- if hasKey $ov "claims" -}}
{{- $c := index $ov "claims" -}}
{{- if and (kindIs "slice" $c) (gt (len $c) 0) }}{{- $_ := set $merged "claims" $c -}}{{- end -}}
{{- else if hasKey $base "claims" -}}
{{- $_ := set $merged "claims" (deepCopy (index $base "claims")) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- include "posthog.cleanResources" (dict "resources" $merged) -}}
{{- end -}}

{{/* Normalized siteUrl: trims whitespace and trailing slash, lowercases scheme and host (valid siteUrl has no path/query). */}}
{{- define "posthog.siteUrl" -}}
{{- $u := trimSuffix "/" (trim (toString (.Values.siteUrl | default ""))) -}}
{{- if or (hasPrefix "https://" (lower $u)) (hasPrefix "http://" (lower $u)) -}}{{ lower $u }}
{{- else -}}{{ $u }}{{- end -}}
{{- end -}}

{{/* Resolve warehouse USE_LOCAL_SETUP ("true" or "false"); defaults to rustfs.enabled unless driven by secretEnv, envFrom, or explicit null unset. */}}
{{- define "posthog.warehouseUseLocalSetup" -}}
{{- $wh := .Values.warehouse | default dict -}}
{{- $whSecRaw := $wh.secretEnv | default dict -}}
{{- $whSec := include "posthog.compactDict" $whSecRaw | fromJson -}}
{{- $whEnv := $wh.env | default dict -}}
{{- $hasWhEnvFrom := not (empty ($wh.envFrom | default list)) -}}
{{- if hasKey $whSec "USE_LOCAL_SETUP" -}}
false
{{- else if hasKey $whEnv "USE_LOCAL_SETUP" -}}
{{- if kindIs "invalid" (index $whEnv "USE_LOCAL_SETUP") -}}
false
{{- else -}}
{{- ternary "true" "false" (eq (include "posthog.isTruthy" (index $whEnv "USE_LOCAL_SETUP")) "true") -}}
{{- end -}}
{{- else if hasKey $whSecRaw "USE_LOCAL_SETUP" -}}
false
{{- else if $hasWhEnvFrom -}}
false
{{- else -}}
{{- ternary "true" "false" .Values.rustfs.enabled -}}
{{- end -}}
{{- end -}}

{{/* Check whether local RustFS warehouse setup is active. */}}
{{- define "posthog.localWarehouseActive" -}}
{{- if and .Values.rustfs.enabled .Values.features.dataWarehouse.enabled -}}
{{- include "posthog.warehouseUseLocalSetup" . -}}
{{- else -}}
false
{{- end -}}
{{- end -}}

{{/* Check whether the :8081 HTTP->HTTPS redirect for local warehouse is needed (HTTPS siteUrl only). */}}
{{- define "posthog.localWarehouseHttpRedirect" -}}
{{- ternary "true" "false" (and (eq (include "posthog.localWarehouseActive" .) "true") (hasPrefix "https://" (include "posthog.siteUrl" .))) -}}
{{- end -}}

{{/* Check whether a workload (bundled data service or feature-gated application) is enabled. */}}
{{- define "posthog.workloadEnabled" -}}
{{- if .workload.dataService -}}
{{- ternary "true" "false" (dig "enabled" true (index .root.Values .workload.dataService | default dict)) -}}
{{- else -}}
{{- $feature := .workload.feature | default "" -}}
{{- if not $feature -}}true
{{- else -}}
{{- $cfg := index .root.Values.features $feature -}}
{{- if kindIs "invalid" $cfg }}{{ fail (printf "Unknown feature toggle %q declared by workload" $feature) }}{{ end -}}
{{- ternary "true" "false" ($cfg.enabled | default false) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Collect service maps at every directory depth; names remain globally unique. Top-level _* YAML anchors are ignored. */}}
{{- define "posthog.moduleMaps" -}}
{{- $cacheKey := printf "_posthogModuleMaps:%s" .file -}}
{{- if not (hasKey .root $cacheKey) -}}
{{- $merged := dict -}}
{{- $pattern := printf "modules/**/%s" .file -}}
{{- range $path, $_ := .root.Files.Glob $pattern -}}
{{- $entries := $.root.Files.Get $path | fromYaml -}}
{{- if hasKey $entries "Error" }}{{ fail (printf "Invalid module map %s: %s" $path $entries.Error) }}{{ end -}}
{{- range $key, $value := $entries -}}
{{- if hasPrefix "_" $key }}{{ continue }}{{ end -}}
{{- if hasKey $merged $key }}{{ fail (printf "Duplicate %s entry %s in %s" $.file $key $path) }}{{ end -}}
{{- $_ := set $merged $key $value -}}
{{- end -}}
{{- end -}}
{{- $_ := set .root $cacheKey (toJson $merged) -}}
{{- end -}}
{{- index .root $cacheKey -}}
{{- end -}}

{{/* Auto-discover ordered PostgreSQL post-migration SQL patches under modules/postgres/patches/*.sql. */}}
{{- define "posthog.postgresPatches" -}}
{{- if not (hasKey .root "_posthogPostgresPatches") -}}
{{- $patches := list -}}
{{- range $path, $_ := .root.Files.Glob "modules/postgres/patches/*.sql" -}}
{{- $base := base $path -}}
{{- if not (regexMatch `^[0-9]{3}-[a-z0-9][a-z0-9._-]*\.sql$` $base) -}}
{{- fail (printf "PostgreSQL patch %q must match NNN-name.sql (lowercase ASCII, digits, ., _, -)" $path) -}}
{{- end -}}
{{- $patches = append $patches (dict "key" (printf "postgres-patch--%s" $base) "name" $base "path" $path "mountPath" (printf "/opt/posthog/patches/%s" $base)) -}}
{{- end -}}
{{- $_ := set .root "_posthogPostgresPatches" ($patches | toJson) -}}
{{- end -}}
{{- index .root "_posthogPostgresPatches" -}}
{{- end -}}

{{/* Merge declared module assets.yaml entries with auto-discovered PostgreSQL SQL patches. */}}
{{- define "posthog.assets" -}}
{{- if not (hasKey .root "_posthogAssets") -}}
{{- $assets := deepCopy (include "posthog.moduleMaps" (dict "root" .root "file" "assets.yaml") | fromJson) -}}
{{- range (include "posthog.postgresPatches" (dict "root" .root) | fromJsonArray) -}}
{{- if hasKey $assets .key }}{{ fail (printf "Duplicate asset key %s from %s" .key .path) }}{{ end -}}
{{- $_ := set $assets .key .path -}}
{{- end -}}
{{- $_ := set .root "_posthogAssets" ($assets | toJson) -}}
{{- end -}}
{{- index .root "_posthogAssets" -}}
{{- end -}}

{{/* Use the same rendered asset for the ConfigMap and its rollout checksum (memoized per render). */}}
{{- define "posthog.assetContent" -}}
{{- $cacheKey := printf "_posthogAsset:%s" .path -}}
{{- if not (hasKey .root $cacheKey) -}}
{{- $content := .root.Files.Get .path -}}
{{- if hasSuffix ".tpl" .path -}}
{{- $content = tpl $content .root -}}
{{- end -}}
{{- $_ := set .root $cacheKey $content -}}
{{- end -}}
{{- index .root $cacheKey -}}
{{- end -}}

{{- define "posthog.mountedAssets" -}}
{{- $mounted := dict -}}
{{- $chartAssetsCm := printf "%s-assets" .root.Release.Name -}}
{{- $hasChartAssets := false -}}
{{- range (.spec.volumes | default list) -}}
{{- if and (eq (toString (.name | default "")) "assets") (kindIs "map" .configMap) -}}
{{- if eq (toString (.configMap.name | default "")) $chartAssetsCm -}}
{{- $hasChartAssets = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $hasChartAssets -}}
{{- $assets := include "posthog.assets" (dict "root" .root) | fromJson -}}
{{- range concat (.spec.initContainers | default list) (.spec.containers | default list) -}}
{{- range .volumeMounts -}}
{{- if and (eq .name "assets") (not (empty .subPath)) -}}
{{- $path := required (printf "Unknown mounted asset %s" .subPath) (index $assets .subPath) -}}
{{- $_ := set $mounted .subPath (include "posthog.assetContent" (dict "root" $.root "path" $path)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $mounted | toJson -}}
{{- end -}}

{{/* Render declared infrastructure and workload initialization containers. */}}
{{- define "posthog.bootstrapContainer" -}}
{{- $root := .root -}}
{{- $init := deepCopy (required (printf "Unknown bootstrap step %s" .name) (index .bootstrap .name)) -}}
{{- $ov := deepCopy (.overrides | default dict) -}}
{{- if .extraEnv -}}
{{- $_ := set $init "env" (mergeOverwrite ($init.env | default dict) .extraEnv) -}}
{{- range $k := list "env" "secretEnv" -}}
{{- if hasKey $ov $k -}}
{{- $m := deepCopy (index $ov $k | default dict) -}}
{{- range $ek, $_ := $.extraEnv }}{{- $_ := unset $m $ek -}}{{- end -}}
{{- $_ := set $ov $k $m -}}
{{- end -}}
{{- end -}}
{{- end -}}
- name: {{ .name }}
  image: {{ include "posthog.image" (dict "root" $root "key" $init.image) | quote }}
  imagePullPolicy: {{ $root.Values.imagePullPolicy }}
  {{- with $init.command }}
  command: {{ . | toJson }}
  {{- end }}
  {{- with $init.args }}
  args: {{ . | toJson }}
  {{- end }}
  {{- $initEnv := include "posthog.env" (dict "root" $root "workload" $init "overrides" $ov "bootstrap" true) }}
  {{- with $initEnv }}
  env:
    {{- . | nindent 4 }}
  {{- end }}
  {{- with .envFrom }}
  envFrom: {{ . | toJson }}
  {{- end }}
  resources: {{ $init.resources | default (dict "requests" (dict "cpu" "50m" "memory" "64Mi") "limits" (dict "memory" "256Mi")) | toJson }}
  securityContext: {{ include "posthog.initSecurityContext" (dict "root" $root "base" ($init.securityContext | default dict) "podSecCtx" (.podSecCtx | default dict) "podSecOverrides" (.podSecOverrides | default dict)) }}
  {{- $cfgFiles := concat ($init.configFiles | default list) (.extraConfigFiles | default list) }}
  {{- if or $cfgFiles $init.operatorStatus .extraVolumeMounts }}
  volumeMounts:
    {{- range $cfgFiles }}
    - {name: assets, mountPath: {{ .mountPath | quote }}, subPath: {{ .key | quote }}, readOnly: true}
    {{- end }}
    {{- if $init.operatorStatus }}
    - {name: operator-api, mountPath: /var/run/posthog-operator, readOnly: true}
    {{- end }}
    {{- range (.extraVolumeMounts | default list) }}
    - {{ . | toJson }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- define "posthog.djangoDefaults" -}}
{{- if not (hasKey .root "_posthogDjangoProfiles") -}}
{{- $_ := set .root "_posthogDjangoProfiles" (.root.Files.Get "modules/server/django.yaml" | fromYaml) -}}
{{- end -}}
{{- $profiles := index .root "_posthogDjangoProfiles" -}}
{{- $prof := deepCopy (required (printf "Unknown Django defaults profile: %s" .profile) (get $profiles .profile)) -}}
{{- $_ := set $prof "django" .profile -}}
{{- $prof | toJson -}}
{{- end -}}

{{/* Return trimmed non-empty entries from django.proxyTrust.trustedIPs as JSON array, unwrapping optional brackets on IPv6 literals. */}}
{{- define "posthog.trustedProxyIPs" -}}
{{- $ips := list -}}
{{- range (.Values.django.proxyTrust.trustedIPs | default list) -}}
{{- if not (kindIs "invalid" .) -}}
{{- $ip := trim (toString .) -}}
{{- if and (hasPrefix "[" $ip) (hasSuffix "]" $ip) (contains ":" $ip) -}}
{{- $ip = trimSuffix "]" (trimPrefix "[" $ip) -}}
{{- end -}}
{{- if not (empty $ip) }}{{- $ips = append $ips $ip -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- $ips | toJson -}}
{{- end -}}

{{/* Resolve optional external PostgreSQL root CA bundle mount and volume (memoized per render). */}}
{{- define "posthog.postgresCa" -}}
{{- if not (hasKey . "_posthogPostgresCa") -}}
{{- $out := dict "enabled" false -}}
{{- if not .Values.postgres.enabled -}}
{{- $pgExt := .Values.postgres.external | default dict -}}
{{- $cm := trim (toString (dig "caBundleConfigMap" "" $pgExt | default "")) -}}
{{- $sec := trim (toString (dig "caBundleSecret" "" $pgExt | default "")) -}}
{{- if or (not (empty $cm)) (not (empty $sec)) -}}
{{- $key := default "ca.crt" (trim (toString (dig "caBundleKey" "" $pgExt | default ""))) -}}
{{- $defaultFile := "/etc/posthog/postgres-ca/ca.crt" -}}
{{- $rawFile := trim (toString (dig "tlsCaFile" "" $pgExt | default "")) -}}
{{- $filePath := default $defaultFile $rawFile -}}
{{- $useSubPath := and (not (empty $rawFile)) (ne $rawFile $defaultFile) -}}
{{- $mount := ternary (dict "name" "postgres-ca" "mountPath" $filePath "subPath" "ca.crt" "readOnly" true) (dict "name" "postgres-ca" "mountPath" "/etc/posthog/postgres-ca" "readOnly" true) $useSubPath -}}
{{- $volume := dict "name" "postgres-ca" -}}
{{- if not (empty $cm) -}}
{{- $_ := set $volume "configMap" (dict "name" $cm "defaultMode" 292 "items" (list (dict "key" $key "path" "ca.crt"))) -}}
{{- else -}}
{{- $_ := set $volume "secret" (dict "secretName" $sec "defaultMode" 292 "items" (list (dict "key" $key "path" "ca.crt"))) -}}
{{- end -}}
{{- $out = dict "enabled" true "filePath" $filePath "mount" $mount "volume" $volume -}}
{{- end -}}
{{- end -}}
{{- $_ := set . "_posthogPostgresCa" ($out | toJson) -}}
{{- end -}}
{{- index . "_posthogPostgresCa" -}}
{{- end -}}
