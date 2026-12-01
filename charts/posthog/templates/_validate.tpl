{{/* Reject empty, URL-shaped, whitespace, or host:port values in *.external.host (accept DNS/IPv4 or bare/bracketed IPv6). */}}
{{- define "posthog.validateExternalHost" -}}
{{- $raw := toString (.host | default "") -}}
{{- if empty $raw -}}
{{- fail (printf "%s.enabled=false requires %s.external.host" .store .store) -}}
{{- end -}}
{{- $bare := include "posthog.bareHost" $raw -}}
{{- $bracketMismatch := ne (hasPrefix "[" $raw) (hasSuffix "]" $raw) -}}
{{- $isIpv6 := and (ge (len (splitList ":" $bare)) 3) (regexMatch `^[0-9a-fA-F:.]+$` $bare) -}}
{{- if or $bracketMismatch (empty $bare) (regexMatch `[\s/@?#]` $raw) (and (contains ":" $bare) (not $isIpv6)) (and (hasPrefix "[" $raw) (not $isIpv6)) -}}
{{- fail (printf "%s.external.host must be a hostname or IP address without scheme or port (set %s.external.port separately), got %q" .store .store $raw) -}}
{{- end -}}
{{- end -}}

{{- define "posthog.requireExternalSecret" -}}
{{- if and (not .hasSecret) .keys -}}
{{- range $k, $def := .keys -}}
{{- $v := trim (toString (index $.ext $k | default "")) -}}
{{- if and (not (empty $v)) (ne $v $def) -}}
{{- fail (printf "%s.external.%s requires auth.existingSecret or %s.external.existingSecret" $.store $k $.store) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Check whether a string is a syntactically valid http(s):// URL with a non-empty host (guarded against urlParse panics). */}}
{{- define "posthog.isValidHttpUrl" -}}
{{- $s := trim (toString (.url | default "")) -}}
{{- $bad := ternary `[\s,\x00-\x1f\x7f]` `[\s\x00-\x1f\x7f]` (.noComma | default false) -}}
{{- $schemeOk := or (hasPrefix "http://" (lower $s)) (hasPrefix "https://" (lower $s)) -}}
{{- $badPct := regexMatch `%(?:$|[^0-9A-Fa-f]|[0-9A-Fa-f](?:$|[^0-9A-Fa-f]))` $s -}}
{{- if and $schemeOk (not (regexMatch $bad $s)) (not $badPct) -}}
{{- $rest := regexReplaceAll `^(?i)https?://` $s "" -}}
{{- $auth := first (splitList "/" (first (splitList "?" (first (splitList "#" $rest))))) -}}
{{- $userOk := true -}}
{{- if contains "@" $auth -}}
{{- $userinfo := regexReplaceAll `@[^@]*$` $auth "" -}}
{{- $userOk = regexMatch `^[A-Za-z0-9._~:!$&'()*+,;=%@-]*$` $userinfo -}}
{{- end -}}
{{- $hostPort := regexReplaceAll `^.*@` $auth "" -}}
{{- $hostPortOk := false -}}
{{- if hasPrefix "[" $hostPort -}}
{{- if regexMatch `^\[[0-9a-fA-F:.]+\](?::[0-9]+)?$` $hostPort -}}
{{- $bare := regexReplaceAll `^\[([^\]]+)\].*$` $hostPort "$1" -}}
{{- $hostPortOk = and (contains ":" $bare) (eq (include "posthog.isValidIp" $bare) "true") -}}
{{- end -}}
{{- else -}}
{{- $hostPortOk = regexMatch `^[A-Za-z0-9._+-]+(?::[0-9]+)?$` $hostPort -}}
{{- end -}}
{{- if and $userOk $hostPortOk -}}
{{- if not (empty (include "posthog.urlHostNoPort" ((urlParse $s).host | default ""))) -}}true{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Run essential chart-level cross-field validations once per render (leave K8s/CRD/app validation to Kubernetes and Operators). */}}
{{- define "posthog.validate" -}}
{{- if not (hasKey . "_posthogValidated") -}}
{{- $_ := set . "_posthogValidated" true -}}
{{- $auth := .Values.auth | default dict -}}
{{- $authSecret := trim (toString ($auth.existingSecret | default "")) -}}
{{- $chStateSecret := trim (toString (.Values.clickhouse.existingStateSecret | default "")) -}}
{{- $httpRoute := .Values.httpRoute | default dict -}}
{{- $siteUrl := include "posthog.siteUrl" . -}}
{{- if or (empty $siteUrl) (regexMatch `[\s?"#;@{}]` $siteUrl) (ne (include "posthog.isValidHttpUrl" (dict "url" $siteUrl)) "true") -}}
{{- fail "siteUrl is required and must be a valid HTTP(S) URL (e.g. https://posthog.example.com)" -}}
{{- end -}}
{{- $siteParsed := urlParse $siteUrl -}}
{{- if or (empty (include "posthog.urlHostNoPort" ($siteParsed.host | default ""))) (not (empty ($siteParsed.userinfo | default ""))) (not (empty ($siteParsed.path | default ""))) (not (empty ($siteParsed.query | default ""))) (not (empty ($siteParsed.fragment | default ""))) -}}
{{- fail "siteUrl is required and must be a valid HTTP(S) URL (e.g. https://posthog.example.com)" -}}
{{- end -}}
{{- if dig "requireExternalSecrets" false (.Values.gitops | default dict) -}}
{{- if or (empty $authSecret) (empty $chStateSecret) -}}
{{- fail "gitops.requireExternalSecrets=true requires both auth.existingSecret and clickhouse.existingStateSecret" -}}
{{- end -}}
{{- end -}}
{{- if or (not (regexMatch "^[a-z]([-a-z0-9]*[a-z0-9])?$" .Release.Name)) (gt (len .Release.Name) 31) -}}
{{- fail "PostHog release name must be a lowercase DNS label starting with a letter and at most 31 characters" -}}
{{- end -}}
{{- $clusterDomain := include "posthog.clusterDomain" . -}}
{{- if not (regexMatch `^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$` $clusterDomain) -}}
{{- fail (printf "clusterDomain %q must be a valid DNS domain (optional single trailing dot allowed)" .Values.clusterDomain) -}}
{{- end -}}
{{- $workloads := include "posthog.moduleMaps" (dict "root" . "file" "workloads.yaml") | fromJson -}}
{{- range $pName, $_ := (.Values.persistence | default dict) -}}
{{- $pw := index $workloads $pName | default dict -}}
{{- if empty $pw.dataMounts }}{{ fail (printf "Unknown persistence.%s; use a PVC-backed data service declared in modules/" $pName) }}{{ end -}}
{{- end -}}
{{- range $name, $_ := (.Values.workloads | default dict) -}}
{{- if not (hasKey $workloads $name) }}{{ fail (printf "Unknown workload %s; use a workload declared in modules/" $name) }}{{ end -}}
{{- end -}}
{{- if not .Values.postgres.enabled -}}
{{- $pgExt := .Values.postgres.external | default dict -}}
{{- include "posthog.validateExternalHost" (dict "store" "postgres" "host" $pgExt.host) -}}
{{- if and .Values.temporal.enabled (contains ":" (toString ($pgExt.host | default ""))) -}}
{{- fail "postgres.external.host cannot be a raw IPv6 literal when bundled temporal.enabled=true; use a DNS hostname" -}}
{{- end -}}
{{- $hasPgSec := or (not (empty $authSecret)) (not (empty (trim (toString ($pgExt.existingSecret | default ""))))) -}}
{{- include "posthog.requireExternalSecret" (dict "store" "postgres" "ext" $pgExt "hasSecret" $hasPgSec "keys" (dict "databaseUrlSecretKey" "DATABASE_URL" "cyclotronDatabaseUrlSecretKey" "CYCLOTRON_NODE_DATABASE_URL" "passwordSecretKey" "POSTGRES_PASSWORD")) -}}
{{- $pgCaCm := trim (toString (dig "caBundleConfigMap" "" $pgExt | default "")) -}}
{{- $pgCaSec := trim (toString (dig "caBundleSecret" "" $pgExt | default "")) -}}
{{- if and (not (empty $pgCaCm)) (not (empty $pgCaSec)) -}}
{{- fail "postgres.external.caBundleConfigMap and postgres.external.caBundleSecret are mutually exclusive; set only one" -}}
{{- end -}}
{{- if or (not (empty $pgCaCm)) (not (empty $pgCaSec)) -}}
{{- if and (hasKey $pgExt "caBundleKey") (not (kindIs "invalid" (index $pgExt "caBundleKey"))) (empty (trim (toString (index $pgExt "caBundleKey")))) -}}
{{- fail "postgres.external.caBundleKey must be a non-empty key name" -}}
{{- end -}}
{{- $pgCaKey := default "ca.crt" (trim (toString (dig "caBundleKey" "" $pgExt | default ""))) -}}
{{- if or (regexMatch `[/\\\s\x00-\x1f\x7f]` $pgCaKey) (contains ".." $pgCaKey) -}}
{{- fail "postgres.external.caBundleKey must be a single key name without path separators or whitespace" -}}
{{- end -}}
{{- end -}}
{{- $pgTlsCaRaw := trim (toString (dig "tlsCaFile" "" $pgExt | default "")) -}}
{{- if not (empty $pgTlsCaRaw) -}}
{{- if or (not (hasPrefix "/" $pgTlsCaRaw)) (hasSuffix "/" $pgTlsCaRaw) (eq $pgTlsCaRaw "/") (contains ".." $pgTlsCaRaw) (regexMatch `[\s\x00-\x1f\x7f]` $pgTlsCaRaw) -}}
{{- fail "postgres.external.tlsCaFile must be an absolute file path without '..' or whitespace" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not .Values.redis.enabled -}}
{{- $redisExt := .Values.redis.external | default dict -}}
{{- $redisUrlSec := trim (toString ($redisExt.urlSecretKey | default "")) -}}
{{- if or (empty $redisUrlSec) (not (empty ($redisExt.host | default ""))) -}}
{{- include "posthog.validateExternalHost" (dict "store" "redis" "host" $redisExt.host) -}}
{{- end -}}
{{- $hasRedisSec := or (not (empty $authSecret)) (not (empty (trim (toString ($redisExt.existingSecret | default ""))))) -}}
{{- include "posthog.requireExternalSecret" (dict "store" "redis" "ext" $redisExt "hasSecret" $hasRedisSec "keys" (dict "urlSecretKey" "" "pythonUrlSecretKey" "")) -}}
{{- end -}}
{{- if not .Values.valkey.enabled -}}
{{- $valkeyExt := .Values.valkey.external | default dict -}}
{{- include "posthog.validateExternalHost" (dict "store" "valkey" "host" $valkeyExt.host) -}}
{{- $hasValkeySec := or (not (empty $authSecret)) (not (empty (trim (toString ($valkeyExt.existingSecret | default ""))))) -}}
{{- include "posthog.requireExternalSecret" (dict "store" "valkey" "ext" $valkeyExt "hasSecret" $hasValkeySec "keys" (dict "passwordSecretKey" "")) -}}
{{- end -}}
{{- if not .Values.etcd.enabled -}}
{{- $etcdEps := (.Values.etcd.external | default dict).endpoints | default list -}}
{{- if empty $etcdEps }}{{ fail "etcd.enabled=false requires at least one URL in etcd.external.endpoints" }}{{ end -}}
{{- range $ep := $etcdEps -}}
{{- $epStr := trim (toString ($ep | default "")) -}}
{{- if contains "@" $epStr -}}
{{- fail "etcd.external.endpoints entries must not contain userinfo/credentials (upstream PersonHog EtcdStore does not support etcd authentication)" -}}
{{- end -}}
{{- $epDisplay := regexReplaceAll `(?s)[?#].*$` $epStr "" -}}
{{- $epLower := lower $epDisplay -}}
{{- $epSchemeOk := or (hasPrefix "http://" $epLower) (hasPrefix "https://" $epLower) -}}
{{- $epAuth := first (splitList "/" (regexReplaceAll `^(?i)https?://` $epDisplay "")) -}}
{{- $epAuthOk := or (regexMatch `^\[[0-9a-fA-F:.]+\](?::[0-9]+)?$` $epAuth) (regexMatch `^[A-Za-z0-9._-]+(?::[0-9]+)?$` $epAuth) -}}
{{- $epBadPct := regexMatch `%(?:$|[^0-9A-Fa-f]|[0-9A-Fa-f](?:$|[^0-9A-Fa-f]))` $epDisplay -}}
{{- if or (regexMatch `[\s,\x00-\x1f\x7f]` $epStr) (not $epSchemeOk) (not $epAuthOk) $epBadPct (ne (include "posthog.isValidHttpUrl" (dict "url" $epDisplay "noComma" true)) "true") -}}
{{- fail (printf "etcd.external.endpoints entries must be valid http:// URLs without commas, got %q" $epDisplay) -}}
{{- end -}}
{{- if not (empty ((urlParse $epDisplay).userinfo | default "")) -}}
{{- fail "etcd.external.endpoints entries must not contain userinfo/credentials (upstream PersonHog EtcdStore does not support etcd authentication)" -}}
{{- end -}}
{{- if not (hasPrefix "http://" $epLower) -}}
{{- fail (printf "etcd.external.endpoints entries must use plaintext http:// (upstream PersonHog etcd-client is built without TLS; terminate TLS via a local proxy/sidecar), got %q" $epDisplay) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $tempSchedMode := default "self-hosted" (trim (toString (dig "schedules" "mode" "" .Values.temporal))) -}}
{{- if not (has $tempSchedMode (list "self-hosted" "all" "disabled")) -}}
{{- fail (printf "temporal.schedules.mode must be one of self-hosted, all, disabled; got %q" $tempSchedMode) -}}
{{- end -}}
{{- if not .Values.temporal.enabled -}}
{{- $tempExt := .Values.temporal.external | default dict -}}
{{- include "posthog.validateExternalHost" (dict "store" "temporal" "host" $tempExt.host) -}}
{{- $tempTls := $tempExt.tls | default false -}}
{{- $tempCaKey := trim (toString ($tempExt.clientRootCaSecretKey | default "")) -}}
{{- $tempCertKey := trim (toString ($tempExt.clientCertSecretKey | default "")) -}}
{{- $tempKeyKey := trim (toString ($tempExt.clientKeySecretKey | default "")) -}}
{{- $tempTlsKeysSet := 0 -}}
{{- range $k := list $tempCaKey $tempCertKey $tempKeyKey -}}
{{- if not (empty $k) }}{{- $tempTlsKeysSet = add $tempTlsKeysSet 1 -}}{{- end -}}
{{- end -}}
{{- if or $tempTls (gt $tempTlsKeysSet 0) -}}
{{- if not $tempTls -}}
{{- fail "temporal.external.clientRootCaSecretKey/clientCertSecretKey/clientKeySecretKey require temporal.external.tls=true" -}}
{{- end -}}
{{- if ne $tempTlsKeysSet 3 -}}
{{- fail "temporal.external client TLS requires all three of clientRootCaSecretKey, clientCertSecretKey, and clientKeySecretKey (PostHog Django and Node reject partial TLS config)" -}}
{{- end -}}
{{- $hasTempSec := or (not (empty $authSecret)) (not (empty (trim (toString ($tempExt.existingSecret | default ""))))) -}}
{{- include "posthog.requireExternalSecret" (dict "store" "temporal" "ext" $tempExt "hasSecret" $hasTempSec "keys" (dict "clientRootCaSecretKey" "" "clientCertSecretKey" "" "clientKeySecretKey" "")) -}}
{{- end -}}
{{- end -}}
{{- if .Values.rustfs.enabled -}}
{{- if lt (len (trim (toString (.Values.rustfs.accessKey | default "")))) 3 -}}
{{- fail "rustfs.accessKey must be at least 3 characters when rustfs.enabled=true" -}}
{{- end -}}
{{- else -}}
{{- $rfExt := .Values.rustfs.external | default dict -}}
{{- $rfEp := trim (toString ($rfExt.endpoint | default "")) -}}
{{- $rfPubEp := trim (toString ($rfExt.publicEndpoint | default "")) -}}
{{- if ne (include "posthog.isValidHttpUrl" (dict "url" $rfEp)) "true" -}}
{{- fail "rustfs.enabled=false requires rustfs.external.endpoint to be a valid http(s):// URL" -}}
{{- end -}}
{{- if and (not (empty $rfPubEp)) (ne (include "posthog.isValidHttpUrl" (dict "url" $rfPubEp)) "true") -}}
{{- fail "rustfs.external.publicEndpoint must be a valid http(s):// URL" -}}
{{- end -}}
{{- if not ($rfExt.useWorkloadIdentity | default false) -}}
{{- if and (empty (trim (toString ($rfExt.accessKey | default "")))) (empty (trim (toString ($rfExt.accessKeySecretKey | default "")))) }}{{ fail "rustfs.enabled=false requires rustfs.external.accessKey or rustfs.external.accessKeySecretKey unless rustfs.external.useWorkloadIdentity=true" }}{{ end -}}
{{- if and (empty $authSecret) (empty (trim (toString ($rfExt.existingSecret | default "")))) -}}
{{- fail "rustfs.enabled=false requires auth.existingSecret or rustfs.external.existingSecret unless rustfs.external.useWorkloadIdentity=true" -}}
{{- end -}}
{{- end -}}
{{- if and .Values.features.dataWarehouse.enabled (eq (include "posthog.warehouseUseLocalSetup" .) "true") -}}
{{- $wh := include "posthog.warehouseEnv" . | fromJson -}}
{{- $hasWhEnvFrom := not (empty (dig "envFrom" list (.Values.warehouse | default dict) | default list)) -}}
{{- if not $hasWhEnvFrom -}}
{{- range $reqWhKey := list "DATAWAREHOUSE_BUCKET" "DATAWAREHOUSE_BUCKET_DOMAIN" "BUCKET_URL" "BUCKET_PATH" -}}
{{- $reqWhEntry := index $wh $reqWhKey | default dict -}}
{{- if and (not (hasKey $reqWhEntry "valueFrom")) (empty (trim (toString ($reqWhEntry.value | default "")))) -}}
{{- fail "rustfs.enabled=false with warehouse.env.USE_LOCAL_SETUP='true' requires DATAWAREHOUSE_BUCKET, DATAWAREHOUSE_BUCKET_DOMAIN, BUCKET_URL, and BUCKET_PATH (or warehouse.envFrom) for external path-style S3 storage; otherwise set USE_LOCAL_SETUP='false' (or disable features.dataWarehouse.enabled)" -}}
{{- end -}}
{{- end -}}
{{- if ($rfExt.useWorkloadIdentity | default false) -}}
{{- range $reqCredKey := list "DATAWAREHOUSE_LOCAL_ACCESS_KEY" "DATAWAREHOUSE_LOCAL_ACCESS_SECRET" -}}
{{- $reqCredEntry := index $wh $reqCredKey | default dict -}}
{{- if and (not (hasKey $reqCredEntry "valueFrom")) (empty (trim (toString ($reqCredEntry.value | default "")))) -}}
{{- fail "warehouse.env.USE_LOCAL_SETUP='true' with rustfs.external.useWorkloadIdentity=true requires DATAWAREHOUSE_LOCAL_ACCESS_KEY and DATAWAREHOUSE_LOCAL_ACCESS_SECRET in warehouse.{env,secretEnv,envFrom}" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if ($httpRoute.enabled | default false) -}}
{{- if empty ($httpRoute.parentRefs | default list) }}{{ fail "httpRoute.enabled=true requires at least one entry in httpRoute.parentRefs" }}{{ end -}}
{{- if and (dig "warehouseHttpRedirect" "enabled" false $httpRoute) (eq (include "posthog.localWarehouseHttpRedirect" .) "true") (empty ($httpRoute.warehouseHttpRedirect.parentRefs | default list)) -}}
{{- fail "httpRoute.warehouseHttpRedirect.enabled requires at least one entry in httpRoute.warehouseHttpRedirect.parentRefs" -}}
{{- end -}}
{{- end -}}
{{- $trustedIPs := include "posthog.trustedProxyIPs" . | fromJsonArray -}}
{{- if eq .Values.django.proxyTrust.mode "explicit" -}}
{{- if empty $trustedIPs -}}
{{- fail "django.proxyTrust.mode=explicit requires trustedIPs" -}}
{{- end -}}
{{- range $rawIp := $trustedIPs -}}
{{- if ne (include "posthog.isValidIp" $rawIp) "true" -}}
{{- fail (printf "django.proxyTrust.trustedIPs entry %q must be a single IPv4 or IPv6 address without CIDR prefix or port (Django TRUSTED_PROXIES rejects CIDRs/ports; use caddy-proxy.trustedProxyCIDRs with django.proxyTrust.mode=release for CIDR matching)" $rawIp) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- include "posthog.validateKafka" . -}}
{{- end -}}
{{- end -}}
