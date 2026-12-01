{{/* Normalize a seccompProfile map: strip nil/blank type and omit localhostProfile unless type is Localhost. */}}
{{- define "posthog.cleanSeccompProfile" -}}
{{- if and (kindIs "map" .) (gt (len .) 0) -}}
{{- $sp := include "posthog.compactDict" . | fromJson -}}
{{- $type := trim (toString (index $sp "type" | default "")) -}}
{{- if empty $type -}}
{}
{{- else -}}
{{- $_ := set $sp "type" $type -}}
{{- if ne $type "Localhost" -}}
{{- $sp = omit $sp "localhostProfile" -}}
{{- else if hasKey $sp "localhostProfile" -}}
{{- $lp := trim (toString (index $sp "localhostProfile" | default "")) -}}
{{- if $lp }}{{- $_ := set $sp "localhostProfile" $lp -}}{{- else }}{{- $sp = omit $sp "localhostProfile" -}}{{- end -}}
{{- end -}}
{{- $sp | toJson -}}
{{- end -}}
{{- else -}}
{}
{{- end -}}
{{- end -}}

{{/* Merge workload defaults, global podSecurityContext, omitFixedUidGid, and explicit override. */}}
{{- define "posthog.podSecurityContext" -}}
{{- $root := .root -}}
{{- $gSec := deepCopy ($root.Values.podSecurityContext | default dict) -}}
{{- range $k := list "runAsUser" "runAsGroup" "runAsNonRoot" "fsGroupChangePolicy" -}}
{{- if and (hasKey $gSec $k) (kindIs "invalid" (index $gSec $k)) }}{{- $_ := unset $gSec $k -}}{{- end -}}
{{- end -}}
{{- $base := include "posthog.mergeDict" (dict "base" (.defaults | default dict) "override" $gSec) | fromJson -}}
{{- if dig "omitFixedUidGid" false ($root.Values.security | default dict) -}}
{{- $base = omit $base "runAsUser" "runAsGroup" "fsGroup" "fsGroupChangePolicy" -}}
{{- end -}}
{{- $res := include "posthog.mergeDict" (dict "base" $base "override" (.override | default dict)) | fromJson -}}
{{- if not (hasKey $res "fsGroup") -}}
{{- $res = omit $res "fsGroupChangePolicy" -}}
{{- end -}}
{{- if hasKey $res "seccompProfile" -}}
{{- $sp := include "posthog.cleanSeccompProfile" (index $res "seccompProfile") | fromJson -}}
{{- if gt (len $sp) 0 }}{{- $_ := set $res "seccompProfile" $sp -}}{{- else }}{{- $_ := unset $res "seccompProfile" -}}{{- end -}}
{{- end -}}
{{- $res | toJson -}}
{{- end -}}

{{/* Build container-level securityContext with normalized seccompProfile. */}}
{{- define "posthog.containerSecurityContext" -}}
{{- $sec := ternary (dict "allowPrivilegeEscalation" false "capabilities" (dict "drop" (list "ALL"))) dict (.application | default false) -}}
{{- if .defaults }}{{- $sec = include "posthog.mergeDict" (dict "base" $sec "override" .defaults) | fromJson -}}{{- end -}}
{{- if (.hasOverride | default false) }}{{- $sec = include "posthog.mergeDict" (dict "base" $sec "override" (.override | default dict)) | fromJson -}}{{- end -}}
{{- if hasKey $sec "seccompProfile" -}}
{{- $sp := include "posthog.cleanSeccompProfile" (index $sec "seccompProfile") | fromJson -}}
{{- if gt (len $sp) 0 }}{{- $_ := set $sec "seccompProfile" $sp -}}{{- else }}{{- $_ := unset $sec "seccompProfile" -}}{{- end -}}
{{- end -}}
{{- $sec | toJson -}}
{{- end -}}

{{/* Build initContainer securityContext honoring omitFixedUidGid, global/workload podSecurityContext, and avoiding runAsNonRoot=true + runAsUser=0 synthesis. */}}
{{- define "posthog.initSecurityContext" -}}
{{- $omit := dig "omitFixedUidGid" false (.root.Values.security | default dict) -}}
{{- $podSec := .podSecCtx | default dict -}}
{{- $gRaw := .root.Values.podSecurityContext | default dict -}}
{{- $gOv := ternary (omit $gRaw "runAsUser" "runAsGroup") $gRaw $omit -}}
{{- $wOv := .podSecOverrides | default dict -}}
{{- $src := include "posthog.mergeDict" (dict "base" $gOv "override" $wOv) | fromJson -}}
{{- $sec := include "posthog.mergeDict" (dict "base" (dict "allowPrivilegeEscalation" false "capabilities" (dict "drop" (list "ALL"))) "override" (.base | default dict)) | fromJson -}}
{{- if .inheritPodIds -}}
{{- if hasKey $podSec "runAsUser" }}{{- $_ := set $sec "runAsUser" (int $podSec.runAsUser) -}}{{- end -}}
{{- if hasKey $podSec "runAsGroup" -}}
{{- $_ := set $sec "runAsGroup" (int $podSec.runAsGroup) -}}
{{- else if hasKey $podSec "runAsUser" -}}
{{- $_ := set $sec "runAsGroup" (int $podSec.runAsUser) -}}
{{- end -}}
{{- end -}}
{{- if $omit }}{{- $sec = omit $sec "runAsUser" "runAsGroup" -}}{{- end -}}
{{- if and (hasKey $src "runAsUser") (not (hasKey $src "runAsGroup")) -}}
{{- if hasKey $podSec "runAsGroup" -}}{{- $_ := set $sec "runAsGroup" (int $podSec.runAsGroup) -}}{{- else -}}{{- $_ := set $sec "runAsGroup" (int $src.runAsUser) -}}{{- end -}}
{{- end -}}
{{- $sec = include "posthog.mergeDict" (dict "base" $sec "override" (pick $src "runAsUser" "runAsGroup" "runAsNonRoot")) | fromJson -}}
{{- if hasKey $sec "runAsUser" }}{{- $_ := set $sec "runAsUser" (int $sec.runAsUser) -}}{{- end -}}
{{- if hasKey $sec "runAsGroup" }}{{- $_ := set $sec "runAsGroup" (int $sec.runAsGroup) -}}{{- end -}}
{{- if and (not (hasKey $src "runAsNonRoot")) (hasKey $sec "runAsUser") (eq (int $sec.runAsUser) 0) (not (eq (index $podSec "runAsNonRoot") true)) -}}
{{- $_ := unset $sec "runAsNonRoot" -}}
{{- end -}}
{{- if and (.includeSeccomp | default false) (hasKey $src "seccompProfile") -}}
{{- $sp := include "posthog.cleanSeccompProfile" (index $src "seccompProfile") | fromJson -}}
{{- if gt (len $sp) 0 }}{{- $_ := set $sec "seccompProfile" $sp -}}{{- end -}}
{{- end -}}
{{- $sec | toJson -}}
{{- end -}}
