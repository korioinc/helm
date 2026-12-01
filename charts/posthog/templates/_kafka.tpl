{{- define "posthog.kafkaTopicResourceName" -}}
{{- . | lower | replace "_" "-" -}}
{{- end -}}

{{- define "posthog.kafkaStorage" -}}
{{- $size := trim (toString (.size | default "")) -}}
{{- if empty $size }}{{ fail "Kafka storage PVC size must be a non-empty Kubernetes quantity" }}{{- end -}}
{{- $baseSc := trim (toString (.storageClass | default "")) -}}
type: jbod
volumes:
  - id: 0
    type: persistent-claim
    size: {{ $size | quote }}
    {{- if eq $baseSc "-" }}
    class: ""
    {{- else if $baseSc }}
    class: {{ $baseSc | quote }}
    {{- end }}
    deleteClaim: false
    kraftMetadata: shared
  {{- range (.extraVolumes | default list) }}
  {{- if or (kindIs "invalid" .id) (le (int .id) 0) }}{{ fail "Kafka storage extraVolumes entries require a positive integer id (id 0 is reserved)" }}{{- end }}
  {{- $evSize := trim (toString (.size | default "")) }}
  {{- if empty $evSize }}{{ fail "Kafka storage extraVolumes PVC size must be a non-empty Kubernetes quantity" }}{{- end }}
  - id: {{ int .id }}
    type: persistent-claim
    size: {{ $evSize | quote }}
    {{- $sc := default $baseSc (trim (toString (.storageClass | default ""))) }}
    {{- if eq $sc "-" }}
    class: ""
    {{- else if $sc }}
    class: {{ $sc | quote }}
    {{- end }}
    deleteClaim: false
  {{- end }}
{{- end -}}

{{- define "posthog.kafkaPod" -}}
{{- $scope := .scope | default dict -}}
{{- $ns := include "posthog.nodeSelector" (dict "root" .root "scope" $scope) | fromJson -}}
{{- $tols := include "posthog.tolerations" (dict "root" .root "scope" $scope) | fromJsonArray -}}
{{- $podAnn := include "posthog.mergeDict" (dict "base" (.root.Values.podAnnotations | default dict) "override" ($scope.podAnnotations | default dict)) | fromJson -}}
{{- $podLabels := include "posthog.compactDict" ($scope.podLabels | default dict) | fromJson -}}
{{- if or $podAnn $podLabels }}
metadata:
  {{- with $podLabels }}
  labels:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with $podAnn }}
  annotations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end }}
{{- with .root.Values.imagePullSecrets }}
imagePullSecrets: {{ . | toJson }}
{{- end }}
{{- with $tols }}
tolerations: {{ . | toJson }}
{{- end }}
enableServiceLinks: false
{{- $gSec := .root.Values.podSecurityContext | default dict }}
{{- $seccomp := include "posthog.cleanSeccompProfile" (dig "seccompProfile" nil $gSec) | fromJson }}
{{- $kfSec := dict }}
{{- if gt (len $seccomp) 0 }}{{- $_ := set $kfSec "seccompProfile" $seccomp -}}{{- end }}
{{- $omitIds := dig "omitFixedUidGid" false (.root.Values.security | default dict) }}
{{- $hasExplicitFsGroup := and (hasKey $gSec "fsGroup") (not (kindIs "invalid" (index $gSec "fsGroup"))) }}
{{- $globalFsGroupNull := and (hasKey $gSec "fsGroup") (kindIs "invalid" (index $gSec "fsGroup")) }}
{{- /* Preserve Strimzi PVC write access when setting pod securityContext, and emit {} when omitFixedUidGid or fsGroup:null clears all fields so BaselinePodSecurityProvider skips default fsGroup: 0. */ -}}
{{- if and .pool (not $omitIds) }}
{{- if $hasExplicitFsGroup }}
{{- $_ := set $kfSec "fsGroup" (int (index $gSec "fsGroup")) }}
{{- else if and (gt (len $kfSec) 0) (not $globalFsGroupNull) }}
{{- $_ := set $kfSec "fsGroup" 0 }}
{{- end }}
{{- end }}
{{- if or (gt (len $kfSec) 0) (and .pool (or $omitIds $globalFsGroupNull)) }}
securityContext: {{ $kfSec | toJson }}
{{- end }}
{{- with (default (trim (toString (.root.Values.priorityClassName | default ""))) (trim (toString ($scope.priorityClassName | default "")))) }}
priorityClassName: {{ . | quote }}
{{- end }}
{{- if and .pool $scope.topologySpreadConstraints }}
topologySpreadConstraints: {{ include "posthog.topologySpread" (dict "constraints" $scope.topologySpreadConstraints "matchLabels" (dict "strimzi.io/cluster" .root.Release.Name "strimzi.io/pool-name" .pool)) }}
{{- end }}
{{- $aff := dict }}
{{- $affRaw := index $scope "affinity" }}
{{- $affClean := dict }}
{{- $affRevert := false }}
{{- if kindIs "map" $affRaw }}
{{- $affClean = include "posthog.compactDict" $affRaw | fromJson }}
{{- $affRevert = and (gt (len $affRaw) 0) (eq (len $affClean) 0) }}
{{- end }}
{{- if and (kindIs "map" $affRaw) (not $affRevert) }}
{{- $aff = $affClean }}
{{- else if .pool }}
{{- $_ := set $aff "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "weight" 100 "podAffinityTerm" (dict "topologyKey" "kubernetes.io/hostname" "labelSelector" (dict "matchLabels" (dict "strimzi.io/cluster" .root.Release.Name "strimzi.io/pool-name" .pool)))))) }}
{{- end }}
{{- if $ns }}
{{- $exprs := list }}
{{- range $key := keys $ns | sortAlpha }}
{{- $exprs = append $exprs (dict "key" $key "operator" "In" "values" (list (index $ns $key))) }}
{{- end }}
{{- $na := index $aff "nodeAffinity" | default dict }}
{{- $req := index $na "requiredDuringSchedulingIgnoredDuringExecution" | default dict }}
{{- $userTerms := index $req "nodeSelectorTerms" | default list }}
{{- $terms := list }}
{{- if gt (len $userTerms) 0 }}
{{- range $term := $userTerms }}
{{- $t := $term | default dict }}
{{- $_ := set $t "matchExpressions" (concat ($t.matchExpressions | default list) $exprs) }}
{{- $terms = append $terms $t }}
{{- end }}
{{- else }}
{{- $terms = list (dict "matchExpressions" $exprs) }}
{{- end }}
{{- $_ := set $req "nodeSelectorTerms" $terms }}
{{- $_ := set $na "requiredDuringSchedulingIgnoredDuringExecution" $req }}
{{- $_ := set $aff "nodeAffinity" $na }}
{{- end }}
{{- with $aff }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/* Parse modules/kafka/topics.txt with partition and config overrides. */}}
{{- define "posthog.kafkaTopics" -}}
{{- $topics := list -}}
{{- $baseConfig := .Values.kafka.topicConfig | default dict -}}
{{- $tp := .Values.kafka.topicPartitions | default dict -}}
{{- range .Files.Lines "modules/kafka/topics.txt" -}}
{{- $topic := trim . -}}
{{- if or (not $topic) (hasPrefix "#" $topic) }}{{ continue }}{{ end -}}
{{- $partitions := int ($.Values.kafka.defaultPartitions | default 1) -}}
{{- if and (hasKey $tp $topic) (not (kindIs "invalid" (index $tp $topic))) -}}
{{- $partitions = int (index $tp $topic) -}}
{{- else if eq $topic "personhog_updates" -}}
{{- $partitions = 1 -}}
{{- end -}}
{{- $topicOv := index ($.Values.kafka.topicConfigs | default dict) $topic | default dict -}}
{{- $cfg := dict -}}
{{- if or $baseConfig $topicOv -}}
{{- $cfg = include "posthog.mergeDict" (dict "base" $baseConfig "override" $topicOv) | fromJson -}}
{{- end -}}
{{- $topics = append $topics (dict "name" $topic "resourceName" (include "posthog.kafkaTopicResourceName" $topic) "partitions" $partitions "config" $cfg) -}}
{{- end -}}
{{- $topics | toJson -}}
{{- end -}}

{{- define "posthog.kafkaEffectiveMinIsr" -}}
{{- $minIsr := int (.Values.kafka.minInSyncReplicas | default 1) -}}
{{- $cfgMinIsr := index (.Values.kafka.config | default dict) "min.insync.replicas" -}}
{{- if not (kindIs "invalid" $cfgMinIsr) -}}
{{- $s := trim (include "posthog.scalarString" $cfgMinIsr) -}}
{{- if regexMatch "^[0-9]+$" $s }}{{- $minIsr = max $minIsr (atoi (default "0" (regexReplaceAll "^0+" $s ""))) -}}{{- end -}}
{{- end -}}
{{- $minIsr -}}
{{- end -}}

{{- define "posthog.validateKafka" -}}
{{- $rf := int (.Values.kafka.replicationFactor | default 1) -}}
{{- $minIsr := int (include "posthog.kafkaEffectiveMinIsr" .) -}}
{{- $brokerReplicas := int (.Values.kafka.brokers.replicas | default 1) -}}
{{- if gt $rf $brokerReplicas -}}
{{- fail "kafka.replicationFactor cannot exceed kafka.brokers.replicas" -}}
{{- end -}}
{{- if gt $minIsr $rf -}}
{{- fail "kafka.minInSyncReplicas cannot exceed kafka.replicationFactor" -}}
{{- end -}}
{{- end -}}
