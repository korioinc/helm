{{/* Hash the rendered Pod and only the assets it actually mounts. */}}
{{- define "posthog.workloadPodTemplate" -}}
{{- $root := .root -}}
{{- $name := .name -}}
{{- $w := .workload -}}
{{- $spec := include "posthog.workloadPodSpec" . | fromYaml -}}
{{- $assets := include "posthog.mountedAssets" (dict "root" $root "spec" $spec) | fromJson -}}
{{- $labels := include "posthog.mergeDict" (dict "base" ($w.podLabels | default dict) "override" (dict "app.kubernetes.io/name" "posthog" "app.kubernetes.io/instance" $root.Release.Name "app.kubernetes.io/component" $name "posthog.com/release" $root.Release.Name)) | fromJson -}}
{{- $overrides := index ($root.Values.workloads | default dict) $name | default dict -}}
{{- $podAnn := include "posthog.mergeDict" (dict "base" ($root.Values.podAnnotations | default dict) "override" ($overrides.podAnnotations | default dict)) | fromJson -}}
{{- $_ := set $podAnn "checksum/config" (dict "spec" $spec "assets" $assets | toJson | sha256sum) -}}
{{- if $w.waitForBootstrap -}}
{{- $_ := set $podAnn "posthog.com/migration-job" (include "posthog.migrationJobName" $root) -}}
{{- end -}}
metadata:
  labels:
    {{- toYaml $labels | nindent 4 }}
  annotations:
    {{- toYaml $podAnn | nindent 4 }}
spec:
  {{- $spec | toYaml | nindent 2 }}
{{- end -}}

{{/* Resolve active workload ports once for both container specs and Services. */}}
{{- define "posthog.workloadActivePorts" -}}
{{- $root := .root -}}
{{- $localWhRedir := eq (include "posthog.localWarehouseHttpRedirect" $root) "true" -}}
{{- $rfConsole := dig "console" "enabled" true $root.Values.rustfs -}}
{{- $out := list -}}
{{- range (.workload.ports | default list) -}}
{{- if kindIs "map" . -}}
{{- if and (.localWarehouseOnly | default false) (not $localWhRedir) }}{{ continue }}{{ end -}}
{{- if and (.rustfsConsoleOnly | default false) (not $rfConsole) }}{{ continue }}{{ end -}}
{{- $cp := int .containerPort -}}
{{- $sp := int (default .containerPort .servicePort) -}}
{{- $svcOn := ternary .service true (hasKey . "service") -}}
{{- $out = append $out (dict "containerName" (.name | default (printf "p%d" $cp)) "serviceName" (.name | default (printf "p%d" $sp)) "containerPort" $cp "servicePort" $sp "service" $svcOn "appProtocol" (.appProtocol | default "")) -}}
{{- else -}}
{{- $p := int . -}}
{{- $out = append $out (dict "containerName" (printf "p%d" $p) "serviceName" (printf "p%d" $p) "containerPort" $p "servicePort" $p "service" true "appProtocol" "") -}}
{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- define "posthog.workloadPodSpec" -}}
{{- $root := .root -}}
{{- $name := .name -}}
{{- $w := .workload -}}
{{- $overrides := index ($root.Values.workloads | default dict) $name | default dict -}}
{{- $env := include "posthog.env" (dict "root" $root "workload" $w "overrides" $overrides) -}}
{{- $pgCa := include "posthog.postgresCa" $root | fromJson -}}
{{- $usesPg := false -}}
{{- if $pgCa.enabled -}}
{{- if or (eq ($w.dataService | default "") "temporal") (not (empty $w.django)) -}}
{{- $usesPg = true -}}
{{- else -}}
{{- $wEnv := $w.env | default dict -}}
{{- $wSec := $w.secretEnv | default dict -}}
{{- $ovEnv := $overrides.env | default dict -}}
{{- $ovSec := $overrides.secretEnv | default dict -}}
{{- range $pgKey := list "DATABASE_URL" "CYCLOTRON_NODE_DATABASE_URL" "READ_DATABASE_URL" "WRITE_DATABASE_URL" "PERSONS_READ_DATABASE_URL" "PERSONS_WRITE_DATABASE_URL" "PERSONS_DATABASE_URL" "PERSONS_DB_READER_URL" "PERSONS_DB_WRITER_URL" "BEHAVIORAL_COHORTS_DATABASE_URL" "BEHAVIORAL_COHORTS_READ_DATABASE_URL" "PRIMARY_DATABASE_URL" "FALLBACK_DATABASE_URL" -}}
{{- if or (not (kindIs "invalid" (index $wSec $pgKey))) (not (kindIs "invalid" (index $wEnv $pgKey))) (not (kindIs "invalid" (index $ovSec $pgKey))) (not (kindIs "invalid" (index $ovEnv $pgKey))) -}}
{{- $usesPg = true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $mountPgCa := and $pgCa.enabled $usesPg -}}
automountServiceAccountToken: false
{{- $customSa := trim (toString ($w.serviceAccountName | default "")) }}
{{- if $customSa }}
serviceAccountName: {{ $customSa | quote }}
{{- else if $w.waitForBootstrap }}
{{- $hasStorage := or ($w.storageAccess | default false) (and (not (empty $w.storageAccessFeature)) (dig $w.storageAccessFeature "enabled" false $root.Values.features)) }}
serviceAccountName: {{ include "posthog.name" (dict "root" $root "component" (ternary "app-storage" "migration-wait" $hasStorage)) }}
{{- else }}
serviceAccountName: {{ include "posthog.name" (dict "root" $root "component" "default") }}
{{- end }}
enableServiceLinks: false
terminationGracePeriodSeconds: {{ int (ternary 120 $w.terminationGracePeriodSeconds (kindIs "invalid" $w.terminationGracePeriodSeconds)) }}
{{- $priorityClass := default (trim (toString ($root.Values.priorityClassName | default ""))) (trim (toString ($w.priorityClassName | default ""))) }}
{{- with $priorityClass }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- with (trim (toString ($w.runtimeClassName | default ""))) }}
runtimeClassName: {{ . | quote }}
{{- end }}
{{- with (trim (toString ($w.dnsPolicy | default ""))) }}
dnsPolicy: {{ . | quote }}
{{- end }}
{{- with $w.dnsConfig }}
dnsConfig: {{ . | toJson }}
{{- end }}
nodeSelector: {{ include "posthog.nodeSelector" (dict "root" $root "scope" $overrides) }}
{{- $tols := include "posthog.tolerations" (dict "root" $root "scope" $overrides) | fromJsonArray }}
{{- with $tols }}
tolerations: {{ . | toJson }}
{{- end }}
{{- with $w.topologySpreadConstraints }}
topologySpreadConstraints: {{ include "posthog.topologySpread" (dict "constraints" . "matchLabels" (dict "app.kubernetes.io/instance" $root.Release.Name "app.kubernetes.io/component" $name)) }}
{{- end }}
{{- with $root.Values.imagePullSecrets }}
imagePullSecrets: {{ . | toJson }}
{{- end }}
{{- $affRaw := index $overrides "affinity" }}
{{- $affClean := dict }}
{{- $affRevert := false }}
{{- if kindIs "map" $affRaw }}
{{- $affClean = include "posthog.compactDict" $affRaw | fromJson }}
{{- $affRevert = and (gt (len $affRaw) 0) (eq (len $affClean) 0) }}
{{- end }}
{{- if and (kindIs "map" $affRaw) (not $affRevert) }}
{{- with $affClean }}
affinity: {{ . | toJson }}
{{- end }}
{{- else if .application }}
affinity:
  podAntiAffinity:
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        podAffinityTerm:
          topologyKey: kubernetes.io/hostname
          labelSelector:
            matchLabels:
              app.kubernetes.io/instance: {{ $root.Release.Name | quote }}
              app.kubernetes.io/component: {{ $name }}
{{- end }}
{{- $podSecOv := dict }}
{{- if hasKey $overrides "podSecurityContext" }}
{{- $podSecOv = $overrides.podSecurityContext | default dict }}
{{- end }}
{{- $podSecCtx := include "posthog.podSecurityContext" (dict "root" $root "defaults" ($w.podSecurityContext | default dict) "override" $podSecOv) | fromJson }}
{{- if $podSecCtx }}
securityContext: {{ $podSecCtx | toJson }}
{{- end }}
{{- if or $w.waitForBootstrap $w.geoip $w.bootstrapSteps $w.extraInitContainers }}
initContainers:
  {{- if $w.waitForBootstrap }}
  {{- include "posthog.migrationWaitContainer" (dict "root" $root "podSecCtx" $podSecCtx "podSecOverrides" $podSecOv) | nindent 2 }}
  {{- end }}
  {{- range ($w.extraInitContainers | default list) }}
  - {{ . | toJson }}
  {{- end }}
  {{- with $w.bootstrapSteps }}
  {{- $bootstrap := include "posthog.moduleMaps" (dict "root" $root "file" "bootstrap.yaml") | fromJson }}
  {{- range $step := . }}
  {{- $stepExtraMounts := $w.extraVolumeMounts | default list }}
  {{- if and $mountPgCa (eq $step "wait-for-postgres") }}
  {{- $stepExtraMounts = concat (list $pgCa.mount) $stepExtraMounts }}
  {{- end }}
  {{- include "posthog.bootstrapContainer" (dict "root" $root "name" $step "bootstrap" $bootstrap "overrides" $overrides "envFrom" ($w.envFrom | default list) "extraVolumeMounts" $stepExtraMounts "podSecCtx" $podSecCtx "podSecOverrides" $podSecOv) | nindent 2 }}
  {{- end }}
  {{- end }}
  {{- if $w.geoip }}
  - name: copy-image-assets
    image: {{ include "posthog.image" (dict "root" $root "key" "posthog") | quote }}
    imagePullPolicy: {{ $root.Values.imagePullPolicy }}
    command:
      - /bin/sh
      - -ec
      - |
        cp -f /code/share/GeoLite2-City.mmdb /share/GeoLite2-City.mmdb
        chmod 644 /share/GeoLite2-City.mmdb
    resources: {requests: {cpu: 10m, memory: 64Mi}, limits: {memory: 256Mi}}
    securityContext: {{ include "posthog.initSecurityContext" (dict "root" $root "base" (dict "runAsNonRoot" true "runAsUser" 65534 "runAsGroup" 65534) "podSecCtx" $podSecCtx "podSecOverrides" $podSecOv "inheritPodIds" true) }}
    volumeMounts:
      - {name: geoip, mountPath: /share}
  {{- end }}
{{- end }}
containers:
  - name: {{ $name }}
    image: {{ include "posthog.image" (dict "root" $root "key" $w.image) | quote }}
    imagePullPolicy: {{ $root.Values.imagePullPolicy }}
    {{- with $w.command }}
    command: {{ . | toJson }}
    {{- end }}
    {{- with $w.args }}
    args: {{ . | toJson }}
    {{- end }}
    {{- with $env }}
    env:
      {{- . | nindent 6 }}
    {{- end }}
    {{- $cEnvFrom := $w.envFrom | default list }}
    {{- if and $w.django (ne ($w.django | default "") "beat") $root.Values.features.dataWarehouse.enabled }}
    {{- $cEnvFrom = concat (dig "envFrom" list ($root.Values.warehouse | default dict) | default list) $cEnvFrom }}
    {{- end }}
    {{- with $cEnvFrom }}
    envFrom: {{ . | toJson }}
    {{- end }}
    {{- with $w.resources }}
    resources: {{ . | toJson }}
    {{- end }}
    {{- $secCtx := include "posthog.containerSecurityContext" (dict "application" (.application | default false) "defaults" $w.securityContext "hasOverride" (hasKey $overrides "securityContext") "override" $overrides.securityContext) | fromJson }}
    {{- if $secCtx }}
    securityContext: {{ $secCtx | toJson }}
    {{- end }}
    {{- $activePorts := include "posthog.workloadActivePorts" (dict "root" $root "workload" $w) | fromJsonArray -}}
    {{- if $activePorts }}
    ports:
      {{- range $activePorts }}
      - {{ dict "name" .containerName "containerPort" (int .containerPort) | toJson }}
      {{- end }}
    {{- end }}
    {{- with $w.lifecycle }}
    lifecycle: {{ . | toJson }}
    {{- end }}
    {{- with $w.startupProbe }}
    startupProbe: {{ . | toJson }}
    {{- end }}
    {{- with $w.readinessProbe }}
    readinessProbe: {{ . | toJson }}
    {{- end }}
    {{- with $w.livenessProbe }}
    livenessProbe: {{ . | toJson }}
    {{- end }}
    {{- $shmSize := trim (toString ($w.shmSizeLimit | default "")) }}
    {{- $tmpSize := trim (toString ($w.tmpSizeLimit | default "")) }}
    {{- if or $w.configFiles $w.secretFiles $w.dataMounts $w.geoip $shmSize $tmpSize $w.extraVolumeMounts $mountPgCa }}
    volumeMounts:
      {{- range $w.configFiles }}
      - {name: assets, mountPath: {{ .mountPath | quote }}, subPath: {{ .key | quote }}, readOnly: true}
      {{- end }}
      {{- range $w.secretFiles }}
      - {name: runtime-secrets, mountPath: {{ .mountDir | quote }}, readOnly: true}
      {{- end }}
      {{- range $w.dataMounts }}
      - name: data
        mountPath: {{ .mountPath }}
        {{- with .subPath }}
        subPath: {{ . }}
        {{- end }}
      {{- end }}
      {{- if $w.geoip }}
      - {name: geoip, mountPath: /share, readOnly: true}
      {{- end }}
      {{- with $shmSize }}
      - {name: dshm, mountPath: /dev/shm}
      {{- end }}
      {{- with $tmpSize }}
      - {name: tmp, mountPath: /tmp}
      {{- end }}
      {{- if $mountPgCa }}
      - {{ $pgCa.mount | toJson }}
      {{- end }}
      {{- range ($w.extraVolumeMounts | default list) }}
      - {{ . | toJson }}
      {{- end }}
    {{- end }}
  {{- range ($w.extraContainers | default list) }}
  - {{ . | toJson }}
  {{- end }}
{{- $needsAssets := or $w.waitForBootstrap (not (empty $w.configFiles)) -}}
{{- if or $w.waitForBootstrap $needsAssets $w.secretFiles $w.dataMounts $w.geoip $shmSize $tmpSize $w.extraVolumes $mountPgCa }}
volumes:
  {{- if $w.waitForBootstrap }}
  - name: migration-api
    projected:
      defaultMode: 0444
      sources:
        - serviceAccountToken: {path: token, expirationSeconds: 3600}
        - configMap:
            name: kube-root-ca.crt
            items: [{key: ca.crt, path: ca.crt}]
  {{- end }}
  {{- if $needsAssets }}
  - name: assets
    configMap: {name: {{ $root.Release.Name }}-assets, defaultMode: 0444}
  {{- end }}
  {{- if $w.secretFiles }}
  - name: runtime-secrets
    secret:
      secretName: {{ include "posthog.secret" $root | quote }}
      defaultMode: {{ ternary "0440" "0444" (hasKey $podSecCtx "fsGroup") }}
      items:
        {{- range $w.secretFiles }}
        - {key: {{ .key | quote }}, path: {{ (.fileName | default .key) | quote }}}
        {{- end }}
  {{- end }}
  {{- if $w.dataMounts }}
  - name: data
    persistentVolumeClaim:
      claimName: {{ include "posthog.claim" (dict "root" $root "component" $name) | quote }}
  {{- end }}
  {{- if $w.geoip }}
  - {name: geoip, emptyDir: {sizeLimit: 256Mi}}
  {{- end }}
  {{- with $shmSize }}
  - name: dshm
    emptyDir: {medium: Memory, sizeLimit: {{ . | quote }}}
  {{- end }}
  {{- with $tmpSize }}
  - name: tmp
    emptyDir: {sizeLimit: {{ . | quote }}}
  {{- end }}
  {{- if $mountPgCa }}
  - {{ $pgCa.volume | toJson }}
  {{- end }}
  {{- range ($w.extraVolumes | default list) }}
  - {{ . | toJson }}
  {{- end }}
{{- end }}
{{- end -}}

{{- define "posthog.workloadService" -}}
{{- $root := .root -}}
{{- $name := .name -}}
{{- $w := .workload -}}
{{- $svcCfg := dict -}}
{{- $svcType := "ClusterIP" -}}
{{- $svcTypeRaw := "" -}}
{{- if eq $name "caddy-proxy" -}}
{{- $svcCfg = dig "service" (dict) (index $root.Values "caddy-proxy" | default dict) | default dict -}}
{{- $svcTypeRaw = trim (toString ($svcCfg.type | default "")) -}}
{{- $svcType = default "ClusterIP" $svcTypeRaw -}}
{{- end -}}
{{- $sports := list -}}
{{- $defaultAppProto := ternary "http" "" (.application | default false) -}}
{{- range (include "posthog.workloadActivePorts" (dict "root" $root "workload" $w) | fromJsonArray) -}}
{{- if not .service }}{{ continue }}{{ end -}}
{{- $sp := int .servicePort -}}
{{- $entry := dict "name" .serviceName "port" $sp "targetPort" (int .containerPort) -}}
{{- with (default $defaultAppProto .appProtocol) }}{{- $_ := set $entry "appProtocol" . -}}{{- end -}}
{{- $np := int (include "posthog.intDefault" (dict "value" $svcCfg.nodePort "default" 0)) -}}
{{- $lbNoNodePorts := and (eq $svcType "LoadBalancer") (hasKey $svcCfg "allocateLoadBalancerNodePorts") (kindIs "bool" $svcCfg.allocateLoadBalancerNodePorts) (not $svcCfg.allocateLoadBalancerNodePorts) -}}
{{- if and (eq $name "caddy-proxy") (ne $svcType "ClusterIP") (eq $sp 80) (gt $np 0) (not $lbNoNodePorts) -}}
{{- $_ := set $entry "nodePort" $np -}}
{{- end -}}
{{- $sports = append $sports $entry -}}
{{- end -}}
{{- if $sports }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
  labels:
    {{- include "posthog.labels" (dict "root" $root "component" $name) | nindent 4 }}
  {{- $svcAnn := include "posthog.compactDict" $svcCfg.annotations | fromJson }}
  {{- with $svcAnn }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  {{- with $svcTypeRaw }}
  type: {{ . }}
  {{- end }}
  {{- if ne $svcType "ClusterIP" }}
  {{- with (trim (toString ($svcCfg.externalTrafficPolicy | default ""))) }}
  externalTrafficPolicy: {{ . | quote }}
  {{- end }}
  {{- end }}
  {{- if eq $svcType "LoadBalancer" }}
  {{- with (trim (toString ($svcCfg.loadBalancerClass | default ""))) }}
  loadBalancerClass: {{ . | quote }}
  {{- end }}
  {{- with $svcCfg.loadBalancerSourceRanges }}
  loadBalancerSourceRanges: {{ . | toJson }}
  {{- end }}
  {{- if and (hasKey $svcCfg "allocateLoadBalancerNodePorts") (not (kindIs "invalid" $svcCfg.allocateLoadBalancerNodePorts)) }}
  allocateLoadBalancerNodePorts: {{ $svcCfg.allocateLoadBalancerNodePorts }}
  {{- end }}
  {{- end }}
  {{- with (trim (toString ($svcCfg.ipFamilyPolicy | default ""))) }}
  ipFamilyPolicy: {{ . | quote }}
  {{- end }}
  {{- with $svcCfg.ipFamilies }}
  ipFamilies: {{ . | toJson }}
  {{- end }}
  selector:
    app.kubernetes.io/instance: {{ $root.Release.Name | quote }}
    app.kubernetes.io/component: {{ $name }}
  ports:
    {{- range $sports }}
    - {{ . | toJson }}
    {{- end }}
{{- if $w.headlessService }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ printf "%s-headless" $name }}
  labels:
    {{- include "posthog.labels" (dict "root" $root "component" (printf "%s-headless" $name)) | nindent 4 }}
spec:
  clusterIP: None
  selector:
    app.kubernetes.io/instance: {{ $root.Release.Name | quote }}
    app.kubernetes.io/component: {{ $name }}
  ports:
    {{- range $sports }}
    - {{ . | toJson }}
    {{- end }}
{{- end }}
{{- end }}
{{- end -}}
