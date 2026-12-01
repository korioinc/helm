{
	admin off
	grace_period 30s
	servers {
		{{- with (index .Values "caddy-proxy" | default dict).trustedProxyCIDRs }}
		trusted_proxies static {{ join " " . }}
		{{- end }}
		trusted_proxies_strict
		client_ip_headers X-Forwarded-For
	}
}

# Capture reads the leftmost XFF address. Forward the verified result, not the raw chain.
(posthog_client_ip) {
	header_up X-Forwarded-For {client_ip}
	header_up X-Real-IP {client_ip}
	header_up -Forwarded
	header_up -Forwarded-For
	header_up -X-Forwarded
	header_up -X-Original-Forwarded-For
	header_up -Client-IP
	header_up -X-Client-IP
	header_up -X-Cluster-Client-IP
	header_up -CF-Connecting-IP
	header_up -True-Client-IP
	header_up -Fastly-Client-IP
	header_up -Fly-Client-IP
	header_up -CloudFront-Viewer-Address
}

(posthog_proxy) {
	handle {args[0]} {
		reverse_proxy {args[1]} {
			import posthog_client_ip
		}
	}
}

{{- $localWarehouse := eq (include "posthog.localWarehouseActive" .) "true" }}
{{- if eq (include "posthog.localWarehouseHttpRedirect" .) "true" }}
# The pinned ClickHouse S3 client follows 307 for both HEAD and GET.
# Redirect HTTP requests to HTTPS, while serving forwarded HTTPS requests directly (when caddy-proxy.trustedProxyCIDRs is set) to avoid loops on host-merging Ingress controllers.
:8081 {
	handle /_caddy/health {
		respond 200
	}
{{- $trustedCidrs := (index .Values "caddy-proxy" | default dict).trustedProxyCIDRs }}
	{{- if $trustedCidrs }}
	@warehouse-https {
		remote_ip {{ join " " $trustedCidrs }}
		header_regexp X-Forwarded-Proto (?i)^\s*https(?:\s*,|\s*$)
		path /data-warehouse/*
		not path /data-warehouse/
	}
	handle @warehouse-https {
		reverse_proxy rustfs-storage:19000 {
			import posthog_client_ip
		}
	}
	@warehouse-ui-https {
		remote_ip {{ join " " $trustedCidrs }}
		header_regexp X-Forwarded-Proto (?i)^\s*https(?:\s*,|\s*$)
		path /data-warehouse /data-warehouse/
	}
	handle @warehouse-ui-https {
		reverse_proxy web:8000 {
			import posthog_client_ip
		}
	}
	{{- end }}
	@warehouse {
		path /data-warehouse/*
		not path /data-warehouse/
	}
	handle @warehouse {
		redir {{ include "posthog.siteUrl" . }}{uri} 307
	}
	@warehouse-ui {
		path /data-warehouse /data-warehouse/
	}
	handle @warehouse-ui {
		redir {{ include "posthog.siteUrl" . }}{uri} 307
	}
	handle {
		respond 404
	}
}

{{- end }}
:8080 {
	handle /_caddy/health {
		respond 200
	}

	@replay-capture {
		path /s
		path /s/
		path /s/*
	}

	@capture-ai {
		path /i/v0/ai
		path /i/v0/ai/
		path /i/v0/ai/*
		path /i/v1/ai/events
		path /i/v1/ai/events/
	}

	@capture {
		path /e
		path /e/
		path /e/*
		path /i/v0
		path /i/v0/
		path /i/v0/*
		path /i/v1/analytics/events
		path /i/v1/analytics/events/
		path /batch
		path /batch/
		path /batch/*
		path /capture
		path /capture/
		path /capture/*
		path /track
		path /track/
		path /track/*
		path /engage
		path /engage/
		path /engage/*
	}

	@capture-logs {
		path /i/v1/logs
		path /i/v1/logs/
		path /i/v1/logs/*
		path /i/v1/traces
		path /i/v1/traces/
		path /i/v1/traces/*
		path /i/v1/metrics
		path /i/v1/metrics/
		path /i/v1/metrics/*
		path /i/v1/prometheus
		path /i/v1/prometheus/
		path /i/v1/prometheus/*
	}

	@flags {
		path /flags
		path /flags/
		path /flags/*
		path /decide
		path /decide/
		path /decide/*
		# Local evaluation (flag definitions) — mirrors cloud Contour routing to Rust
		path /api/feature_flag/local_evaluation
		path /api/feature_flag/local_evaluation/
		path /api/feature_flag/local_evaluation/*
	}

	@hypercache {
		path /api/surveys
		path /api/surveys/
		path /array/*
	}

	@hypercache-surveys-token {
		path /surveys /surveys/
		query token=*
	}

	@hypercache-surveys-apikey {
		path /surveys /surveys/
		query api_key=*
	}

	@hypercache-surveys-method {
		path /surveys /surveys/
		method POST OPTIONS HEAD
	}

	@webhooks {
		path /public/webhooks
		path /public/webhooks/
		path /public/webhooks/*
		path /public/m
		path /public/m/
		path /public/m/*
	}

	@livestream-blocked {
		path /livestream/metrics
		path /livestream/metrics/*
		path /livestream/served
		path /livestream/served/*
		path /livestream/stats/debug
		path /livestream/stats/debug/*
	}

	@livestream {
		path /livestream
		path /livestream/
		path /livestream/*
	}

	handle @livestream-blocked {
		respond 404
	}

	{{- if .Values.features.livestream.enabled }}
	handle @livestream {
		uri strip_prefix /livestream
		reverse_proxy livestream:8080 {
			import posthog_client_ip
			flush_interval -1
		}
	}
	{{- else }}
	handle @livestream {
		respond 404
	}
	{{- end }}

	{{- if .Values.features.aiEvents.enabled }}
	import posthog_proxy @capture-ai capture-ai:3000
	{{- else }}
	# Must stay ahead of @capture so /i/v0/ai/* never falls into /i/v0/*.
	handle @capture-ai {
		respond 404
	}
	{{- end }}
	import posthog_proxy @capture capture:3000
	{{- if .Values.features.sessionReplay.enabled }}
	import posthog_proxy @replay-capture replay-capture:3000
	{{- else }}
	handle @replay-capture {
		respond 404
	}
	{{- end }}
	{{- if .Values.features.logsMetricsTraces.enabled }}
	import posthog_proxy @capture-logs capture-logs:4318
	{{- else }}
	handle @capture-logs {
		respond 404
	}
	{{- end }}
	import posthog_proxy @flags feature-flags:3001
	import posthog_proxy @hypercache hypercache-server:3002
	import posthog_proxy @hypercache-surveys-token hypercache-server:3002
	import posthog_proxy @hypercache-surveys-apikey hypercache-server:3002
	import posthog_proxy @hypercache-surveys-method hypercache-server:3002
	import posthog_proxy @webhooks plugins:6738

	{{- if .Values.rustfs.enabled }}
	@rustfs-storage {
		{{- if $localWarehouse }}
		path /data-warehouse/*
		{{- end }}
		path /posthog/*
		{{- if .Values.features.aiEvents.enabled }}
		path /ai-blobs/*
		{{- end }}
		not path {{- if $localWarehouse }} /data-warehouse/{{- end }} /posthog/{{- if .Values.features.aiEvents.enabled }} /ai-blobs/{{- end }}
	}
	@rustfs-presigned-post {
		method POST
		path /posthog /posthog/
		header_regexp Content-Type (?i)^multipart/form-data(?:\s*;|$)
	}

	import posthog_proxy @rustfs-storage rustfs-storage:19000
	import posthog_proxy @rustfs-presigned-post rustfs-storage:19000
	{{- end }}
	import posthog_proxy * web:8000
}
