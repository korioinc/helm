{{- $cidrs := (index .Values "caddy-proxy").trustedProxyCIDRs | default list -}}
{{- $publicPaths := (index .Values "caddy-proxy").publicApiPaths | default (list "/" "/track" "/track/*" "/event" "/profile" "/profile/*" "/import/*" "/export/*" "/insights/*" "/manage/*" "/healthcheck") -}}
{
	admin off
	auto_https off
	servers {
		{{- if $cidrs }}
		trusted_proxies static {{ join " " $cidrs }}
		trusted_proxies_strict
		client_ip_headers X-Real-Ip X-Forwarded-For
		{{- end }}
	}
}

(openpanel_client_ip) {
	header_up X-Forwarded-For {client_ip}
	header_up X-Real-IP {client_ip}
	header_up -Forwarded
}

:8080 {
	handle /_caddy/health {
		respond "ok" 200
	}

	@public_api {
		path {{ join " " $publicPaths }}
	}
	handle @public_api {
		reverse_proxy api:3000 {
			import openpanel_client_ip
			flush_interval -1
		}
	}

	handle {
		respond 404
	}
}

:8081 {
	handle /_caddy/health {
		respond "ok" 200
	}

	@metrics {
		path /api/metrics /api/metrics/*
	}
	handle @metrics {
		respond 404
	}

	handle_path /api* {
		reverse_proxy api:3000 {
			import openpanel_client_ip
			flush_interval -1
		}
	}

	handle {
		reverse_proxy dashboard:3000 {
			import openpanel_client_ip
		}
	}
}
