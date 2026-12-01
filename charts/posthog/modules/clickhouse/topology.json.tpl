{"hosts": {{ include "posthog.clickhouseHosts" . }}, "shards": {{ int (default 1 .Values.clickhouse.shards) }}, "replicas": {{ int (default 1 .Values.clickhouse.replicas) }}, "timeout_seconds": {{ int (default 4800 .Values.migration.timeoutSeconds) }},
"namespace": {{ .Release.Namespace | quote }}, "cluster_name": {{ .Release.Name | quote }},
"api_url": {{ printf "https://kubernetes.default.svc.%s" (include "posthog.clusterDomain" .) | quote }},
"posthog_image": {{ include "posthog.image" (dict "root" . "key" "posthog") | quote }}}
