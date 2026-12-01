debug: false
cors_allow_origins:
    - {{ lower (include "posthog.siteUrl" .) | quote }}
is_behind_proxy: true
trust_all_proxies: {{ eq .Values.django.proxyTrust.mode "release" }}
{{- if eq .Values.django.proxyTrust.mode "explicit" }}
trusted_proxies:
{{- range (include "posthog.trustedProxyIPs" . | fromJsonArray) }}
{{- if contains ":" . }}
    - {{ printf "%s/128" . | quote }}
{{- else }}
    - {{ printf "%s/32" . | quote }}
{{- end }}
{{- end }}
{{- end }}
jwt:
    authorization_url: 'http://web:8000/api/livestream/authorize/'
{{- $redisExt := .Values.redis.external | default dict }}
{{- $redisUrlSec := trim (toString ($redisExt.urlSecretKey | default "")) }}
{{- if .Values.redis.enabled }}
redis:
    address: 'redis'
    port: '6379'
    tls: false
    use_pub_sub: true
    subscriber_aware: true
{{- else if empty $redisUrlSec }}
redis:
    address: {{ include "posthog.urlHost" (include "posthog.bareHost" ($redisExt.host | default "")) | quote }}
    port: {{ include "posthog.intDefault" (dict "value" $redisExt.port "default" 6379) | quote }}
    tls: {{ $redisExt.tls | default false }}
    use_pub_sub: true
    subscriber_aware: true
{{- end }}
# The pinned image reads consumers. Older image overrides can still require kafka.
# Remove kafka only when the chart no longer supports those overrides.
kafka:
    brokers: 'kafka:9092'
    topic: 'events_plugin_ingestion'
    group_id: 'livestream'
    security_protocol: 'PLAINTEXT'
    session_recording_enabled: {{ .Values.features.sessionReplay.enabled }}
    session_recording_security_protocol: 'PLAINTEXT'
consumers:
    event:
        enabled: true
        brokers: 'kafka:9092'
        topic: 'events_plugin_ingestion'
        security_protocol: 'PLAINTEXT'
        group_id: 'livestream'
    session_recording:
        enabled: {{ .Values.features.sessionReplay.enabled }}
        brokers: 'kafka:9092'
        topic: 'session_recording_snapshot_item_events'
        security_protocol: 'PLAINTEXT'
        group_id: 'livestream-session-recordings'
    notification:
        enabled: false
mmdb:
    path: '/share/GeoLite2-City.mmdb'
