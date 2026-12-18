# Domain 4b: Operator pass-throughs, guardrail relaxations, and Round 22–33 regressions.
require 'json'

module ArchitectureRegressionsRecent
  def self.run(ctx)
    default_docs = ctx[:default_docs]

    # Round-22 fixes, guardrail relaxations, and lightweight operator pass-throughs.
    r22_prom_off = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => false } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => false } }
    })
    raise 'prometheus: false must omit <prometheus> XML, extraConfig.prometheus, metrics ports, and ServiceMonitors' if r22_prom_off.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<prometheus>') ||
      (r22_prom_off.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      (r22_prom_off.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      r22_prom_off.any? { |d| d['kind'] == 'ServiceMonitor' && %w[arch-clickhouse arch-clickhouse-keeper].include?(d.dig('metadata', 'name')) }

    r22_probe_docs = render({
      'workloads' => {
        'capture' => {
          'readinessProbe' => { 'httpGet' => {}, 'tcpSocket' => { 'port' => 3000 } },
          'livenessProbe' => { 'httpGet' => nil }
        },
        'caddy-proxy' => {
          'readinessProbe' => { 'tcpSocket' => nil },
          'livenessProbe' => { 'initialDelaySeconds' => nil, 'periodSeconds' => 20 }
        },
        'temporal' => {
          'readinessProbe' => { 'grpc' => { 'service' => nil } }
        }
      }
    })
    r22_cap_c = find_dep(r22_probe_docs, 'capture').dig('spec', 'template', 'spec', 'containers', 0)
    raise "empty httpGet with tcpSocket must emit tcpSocket only: #{r22_cap_c['readinessProbe']}" unless r22_cap_c.dig('readinessProbe', 'tcpSocket') == { 'port' => 3000 } && !r22_cap_c['readinessProbe'].key?('httpGet')
    raise "null httpGet alone must unset capture livenessProbe: #{r22_cap_c['livenessProbe']}" if r22_cap_c.key?('livenessProbe')
    r22_cp_c = find_dep(r22_probe_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0)
    raise "unused tcpSocket: null must preserve caddy-proxy httpGet probe: #{r22_cp_c['readinessProbe']}" unless r22_cp_c.dig('readinessProbe', 'httpGet') == { 'path' => '/_caddy/health', 'port' => 8080 }
    raise "initialDelaySeconds: null must unset only that field on caddy-proxy livenessProbe: #{r22_cp_c['livenessProbe']}" unless r22_cp_c.dig('livenessProbe', 'httpGet') == { 'path' => '/_caddy/health', 'port' => 8080 } && !r22_cp_c['livenessProbe'].key?('initialDelaySeconds') && r22_cp_c.dig('livenessProbe', 'periodSeconds') == 20
    r22_tp_c = find_dep(r22_probe_docs, 'temporal').dig('spec', 'template', 'spec', 'containers', 0)
    raise "grpc.service: null must unset service while preserving port 7233: #{r22_tp_c['readinessProbe']}" unless r22_tp_c.dig('readinessProbe', 'grpc') == { 'port' => 7233 }

    r22_med_ov = render({
      'siteUrl' => 'HTTPS://PostHog.Example.Test:8443/',
      'ingress' => { 'enabled' => true },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }] },
      'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://ext-etcd:2379'] } },
      'kafka' => { 'cruiseControl' => { 'enabled' => false } },
      'django' => { 'proxyTrust' => { 'mode' => 'release', 'trustedIPs' => ['10.0.0.1'] } }
    }, files: ['examples/values.medium.yaml'])
    raise 'values.medium.yaml + etcd.enabled=false + cruiseControl.enabled=false must omit etcd-defrag and KafkaRebalance' if r22_med_ov.any? { |d| %w[CronJob KafkaRebalance].include?(d['kind']) }
    raise 'release mode with non-empty trustedIPs must emit TRUSTED_PROXIES=""' unless env_value(container_env(find_dep(r22_med_ov, 'web')), 'TRUSTED_PROXIES') == ''
    raise 'uppercase siteUrl must lowercase default Ingress host and HTTPRoute hostname' unless r22_med_ov.find { |d| d['kind'] == 'Ingress' }.dig('spec', 'rules', 0, 'host') == 'posthog.example.test' &&
      r22_med_ov.find { |d| d['kind'] == 'HTTPRoute' }.dig('spec', 'hostnames') == ['posthog.example.test']

    r22_ipv6_site = render({
      'siteUrl' => 'https://[2001:db8::1]:8443/',
      'images' => { 'node' => { 'digest' => 'sha512:' + ('a' * 128) } },
      'clickhouse' => { 'settings' => { 'maxServerMemoryUsageToRamRatio' => 0 } },
      'redis' => { 'maxmemoryPolicy' => '' }
    })
    r22_ipv6_xml = r22_ipv6_site.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'IPv6 https siteUrl must bracket DATAWAREHOUSE_BUCKET_DOMAIN, escape ClickHouse allow_hosts, and preserve ratio=0 with non-degenerate mark_cache_size' unless env_value(container_env(find_dep(r22_ipv6_site, 'web')), 'DATAWAREHOUSE_BUCKET_DOMAIN') == '[2001:db8::1]/data-warehouse' &&
      r22_ipv6_xml.include?('^2001:db8::1$') &&
      r22_ipv6_xml.include?('<max_server_memory_usage_to_ram_ratio>0</max_server_memory_usage_to_ram_ratio>') &&
      xml_text(r22_ipv6_xml, '//mark_cache_size').to_i >= 268_435_456

    r22_envfrom_dw_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'rustfs' => { 'enabled' => false, 'accessKey' => '', 'external' => { 'endpoint' => 'https://s3.ext', 'useWorkloadIdentity' => true } },
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false' } },
      'persistence' => { 'rustfs-storage' => nil },
      'migration' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] },
      'workloads' => {
        'web' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] },
        'celery-worker' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] },
        'temporal-django-worker' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] },
        'warehouse-load-worker' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] }
      }
    }
    r22_envfrom_dw = render(r22_envfrom_dw_vals)
    raise 'envFrom external Data Warehouse must render cleanly without literal DW keys' unless find_dep(r22_envfrom_dw, 'web')

    # Round-22 & Round-23 operator pass-throughs, P0-1 init ordering, P0-2 custom SA RBAC, P1-1 lifecycle sanitization,
    # P1-2 null resets, P1-3 caddy-proxy Service guards, P1-4 IPv6/IPv4 Ingress/HTTPRoute, P2-1 DW NOTES warning, P2-2 prometheusConfig.
    r22_ops = render({
      'features' => { 'livestream' => { 'enabled' => false } },
      'caddy-proxy' => {
        'service' => {
          'type' => 'LoadBalancer',
          'loadBalancerSourceRanges' => ['10.0.0.0/8'],
          'ipFamilyPolicy' => 'PreferDualStack',
          'ipFamilies' => %w[IPv4 IPv6],
          'allocateLoadBalancerNodePorts' => false,
          'nodePort' => 30080
        }
      },
      'migration' => {
        'serviceAccountName' => 'custom-mig-sa',
        'runtimeClassName' => 'gvisor',
        'dnsPolicy' => 'None',
        'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] },
        'extraInitContainers' => [{ 'name' => 'mig-proxy', 'image' => 'busybox:1.36', 'restartPolicy' => 'Always' }],
        'extraContainers' => [{ 'name' => 'mig-sidecar', 'image' => 'busybox:1.36' }]
      },
      'workloads' => {
        'temporal' => {
          'extraInitContainers' => [{ 'name' => 'temp-proxy', 'image' => 'busybox:1.36', 'restartPolicy' => 'Always' }]
        },
        'personhog-leader' => {
          'replicas' => 2,
          'strategy' => { 'type' => 'RollingUpdate' }
        },
        'postgres-db' => { 'args' => ['postgres', '-c', 'max_connections=250'], 'shmSizeLimit' => '1Gi' },
        'browserless' => { 'shmSizeLimit' => '1Gi', 'tmpSizeLimit' => '512Mi' },
        'caddy-proxy' => { 'serviceAccountName' => 'custom-caddy-sa' },
        'livestream' => { 'serviceAccountName' => 'disabled-ls-sa' },
        'plugins' => {
          'serviceAccountName' => 'custom-web-sa',
          'lifecycle' => {},
          'extraInitContainers' => [{ 'name' => 'plugins-proxy', 'image' => 'busybox:1.36', 'restartPolicy' => 'Always' }]
        },
        'capture' => {
          'lifecycle' => { 'preStop' => { 'sleep' => nil } }
        },
        'web' => {
          'serviceAccountName' => 'custom-web-sa',
          'runtimeClassName' => 'kata',
          'dnsPolicy' => 'ClusterFirst',
          'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] },
          'command' => ['/bin/sh', '-c'],
          'args' => ['./bin/docker-server'],
          'lifecycle' => { 'preStop' => { 'exec' => { 'command' => ['/bin/sleep', '15'] } }, 'stopSignal' => 'SIGTERM' },
          'resources' => { 'claims' => [{ 'name' => 'gpu-claim' }] },
          'extraInitContainers' => [{ 'name' => 'sql-proxy', 'image' => 'gcr.io/cloud-sql-connectors/cloud-sql-proxy:2', 'restartPolicy' => 'Always' }],
          'extraContainers' => [{ 'name' => 'otel-agent', 'image' => 'otel/opentelemetry-collector:latest' }]
        }
      }
    })
    r22_web_spec = find_dep(r22_ops, 'web').dig('spec', 'template', 'spec')
    r22_web_c = r22_web_spec['containers'].first
    raise 'web operator pass-throughs mismatch' unless r22_web_spec['serviceAccountName'] == 'custom-web-sa' &&
      r22_web_spec['runtimeClassName'] == 'kata' &&
      r22_web_spec['dnsPolicy'] == 'ClusterFirst' &&
      r22_web_spec.dig('dnsConfig', 'options') == [{ 'name' => 'ndots', 'value' => '2' }] &&
      r22_web_spec['containers'].any? { |c| c['name'] == 'otel-agent' } &&
      r22_web_c['command'] == ['/bin/sh', '-c'] &&
      r22_web_c['args'] == ['./bin/docker-server'] &&
      r22_web_c.dig('resources', 'claims') == [{ 'name' => 'gpu-claim' }]

    # P0-1: extraInitContainers must start before bootstrap/migration/asset initContainers so native sidecars serve them.
    r23_mig_spec = r22_ops.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec')
    r23_mig_inits = r23_mig_spec['initContainers'].map { |c| c['name'] }
    raise "migration extraInitContainers must run right after wait-for-prior-migration (before wait-for-kafka/postgres/migrations): #{r23_mig_inits}" unless r23_mig_inits[0..2] == %w[wait-for-prior-migration mig-proxy wait-for-kafka]
    r23_temp_inits = find_dep(r22_ops, 'temporal').dig('spec', 'template', 'spec', 'initContainers').map { |c| c['name'] }
    raise "temporal extraInitContainers must run before wait-for-postgres: #{r23_temp_inits}" unless r23_temp_inits == %w[temp-proxy wait-for-postgres]
    r23_plugins_inits = find_dep(r22_ops, 'plugins').dig('spec', 'template', 'spec', 'initContainers').map { |c| c['name'] }
    raise "plugins extraInitContainers must run after wait-for-migration and before copy-image-assets: #{r23_plugins_inits}" unless r23_plugins_inits == %w[wait-for-migration plugins-proxy copy-image-assets]
    r23_web_inits = r22_web_spec['initContainers'].map { |c| c['name'] }
    raise "web extraInitContainers must run right after wait-for-migration: #{r23_web_inits}" unless r23_web_inits == %w[wait-for-migration sql-proxy]

    # P0-2: Custom serviceAccountName auto-bound in RoleBindings (keeping default SAs, deduplicating, excluding disabled/non-wait workloads).
    r23_mig_rb = r22_ops.find { |d| d['kind'] == 'RoleBinding' && d.dig('metadata', 'name') == 'arch-migration' }
    raise "RoleBinding/arch-migration must bind both arch-migration and custom-mig-sa: #{r23_mig_rb['subjects']}" unless r23_mig_rb['subjects'].map { |s| s['name'] } == %w[arch-migration custom-mig-sa]
    r23_wait_rb = r22_ops.find { |d| d['kind'] == 'RoleBinding' && d.dig('metadata', 'name') == 'arch-migration-wait' }
    raise "RoleBinding/arch-migration-wait must bind defaults + deduplicated active custom-web-sa only (not caddy/disabled livestream): #{r23_wait_rb['subjects']}" unless r23_wait_rb['subjects'].map { |s| s['name'] } == %w[arch-migration-wait arch-app-storage custom-web-sa]

    # P1-1: lifecycle handler sanitization (exec replaces sleep without dual-handler conflict; stopSignal preserved; sleep: null and {} unset lifecycle).
    raise "web lifecycle.preStop exec override must drop inherited sleep and preserve stopSignal: #{r22_web_c['lifecycle']}" unless r22_web_c['lifecycle'] == { 'preStop' => { 'exec' => { 'command' => ['/bin/sleep', '15'] } }, 'stopSignal' => 'SIGTERM' }
    raise "capture lifecycle.preStop.sleep: null must unset lifecycle cleanly: #{find_dep(r22_ops, 'capture').dig('spec', 'template', 'spec', 'containers', 0, 'lifecycle')}" if find_dep(r22_ops, 'capture').dig('spec', 'template', 'spec', 'containers', 0).key?('lifecycle')
    raise "plugins lifecycle: {} must unset lifecycle cleanly" if find_dep(r22_ops, 'plugins').dig('spec', 'template', 'spec', 'containers', 0).key?('lifecycle')

    r22_pg_c = find_dep(r22_ops, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'explicit postgres-db args/shmSizeLimit must win over auto-tuning' unless r22_pg_c['args'] == ['postgres', '-c', 'max_connections=250'] &&
      find_dep(r22_ops, 'postgres-db').dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit') == '1Gi'
    raise 'temporal must remain single-instance Recreate while non-dataService personhog-leader allows RollingUpdate/replicas=2' unless find_dep(r22_ops, 'temporal').dig('spec', 'replicas') == 1 &&
      find_dep(r22_ops, 'temporal').dig('spec', 'strategy', 'type') == 'Recreate' &&
      find_dep(r22_ops, 'personhog-leader').dig('spec', 'replicas') == 2 &&
      find_dep(r22_ops, 'personhog-leader').dig('spec', 'strategy', 'type') == 'RollingUpdate'
    raise 'migration operator pass-throughs mismatch' unless r23_mig_spec['serviceAccountName'] == 'custom-mig-sa' &&
      r23_mig_spec['runtimeClassName'] == 'gvisor' &&
      r23_mig_spec['dnsPolicy'] == 'None' &&
      r23_mig_spec['containers'].any? { |c| c['name'] == 'mig-sidecar' }
    r22_cp_svc = r22_ops.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.fetch('spec')
    raise "caddy-proxy.service L4/dual-stack/allocateLoadBalancerNodePorts=false mismatch: #{r22_cp_svc}" unless r22_cp_svc['loadBalancerSourceRanges'] == ['10.0.0.0/8'] &&
      r22_cp_svc['ipFamilyPolicy'] == 'PreferDualStack' &&
      r22_cp_svc['ipFamilies'] == %w[IPv4 IPv6] &&
      r22_cp_svc['allocateLoadBalancerNodePorts'] == false &&
      !r22_cp_svc['ports'].find { |p| p['port'] == 80 }.key?('nodePort') &&
      !r22_cp_svc['ports'].find { |p| p['port'] == 8081 }.key?('nodePort')

    # P1-2: Nulling command/args/shmSizeLimit/tmpSizeLimit (and empty [] args on postgres-db/redis/valkey) cleanly resets to chart defaults/auto-tuning.
    r23_null_reset = render({
      'caddy-proxy' => { 'service' => { 'type' => 'NodePort', 'nodePort' => 30080 } },
      'workloads' => {
        'postgres-db' => { 'args' => nil, 'shmSizeLimit' => nil },
        'redis' => { 'args' => nil },
        'valkey' => { 'args' => nil },
        'browserless' => { 'shmSizeLimit' => nil },
        'caddy-proxy' => { 'command' => nil, 'tmpSizeLimit' => nil },
        'web' => { 'args' => nil }
      }
    })
    r23_pg = find_dep(r23_null_reset, 'postgres-db')
    raise 'postgres-db args/shmSizeLimit: nil must preserve auto-tuned args and 512Mi dshm' unless r23_pg.dig('spec', 'template', 'spec', 'containers', 0, 'args').first == 'postgres' &&
      r23_pg.dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit') == '512Mi'
    r23_redis_null_args = find_dep(r23_null_reset, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    r23_valkey_null_args = find_dep(r23_null_reset, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "redis args: nil must preserve chart flags and --maxmemory: #{r23_redis_null_args}" unless r23_redis_null_args.first == 'redis-server' &&
      r23_redis_null_args.each_cons(2).any? { |pair| pair == %w[--appendonly yes] } &&
      r23_redis_null_args.include?('--maxmemory')
    raise "valkey args: nil must preserve chart flags and --maxmemory: #{r23_valkey_null_args}" unless r23_valkey_null_args.first == 'valkey-server' &&
      r23_valkey_null_args.each_cons(2).any? { |pair| pair == %w[--appendonly no] } &&
      r23_valkey_null_args.include?('--maxmemory')
    raise 'browserless shmSizeLimit: nil and caddy-proxy command/tmpSizeLimit: nil must preserve default command and sizes' unless find_dep(r23_null_reset, 'browserless').dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit') == '512Mi' &&
      find_dep(r23_null_reset, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0, 'command') == ['caddy'] &&
      find_dep(r23_null_reset, 'caddy-proxy').dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'tmp' }.dig('emptyDir', 'sizeLimit') == '64Mi'
    raise 'web args: nil must preserve ./bin/docker-server entrypoint' unless find_dep(r23_null_reset, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'args') == ['./bin/docker-server']
    r23_np_ports = r23_null_reset.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports')
    raise "NodePort caddy-proxy must pin port 80 to 30080 and leave port 8081 unassigned: #{r23_np_ports}" unless r23_np_ports.find { |p| p['port'] == 80 }['nodePort'] == 30080 &&
      !r23_np_ports.find { |p| p['port'] == 8081 }.key?('nodePort')

    r23_empty_args = render({ 'workloads' => { 'postgres-db' => { 'args' => [] }, 'redis' => { 'args' => [] }, 'valkey' => { 'args' => [] } } })
    r23_redis_empty_args = find_dep(r23_empty_args, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    r23_valkey_empty_args = find_dep(r23_empty_args, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "redis args: [] must retain base chart flags + --maxmemory: #{r23_redis_empty_args}" unless r23_redis_empty_args.first == 'redis-server' &&
      r23_redis_empty_args.each_cons(2).any? { |pair| pair == ['--save', ''] } &&
      r23_redis_empty_args.each_cons(2).any? { |pair| pair == %w[--appendonly yes] } &&
      r23_redis_empty_args.include?('--maxmemory')
    raise "valkey args: [] must retain base chart flags + --maxmemory: #{r23_valkey_empty_args}" unless r23_valkey_empty_args.first == 'valkey-server' &&
      r23_valkey_empty_args.each_cons(2).any? { |pair| pair == ['--save', ''] } &&
      r23_valkey_empty_args.each_cons(2).any? { |pair| pair == %w[--appendonly no] } &&
      r23_valkey_empty_args.include?('--maxmemory')
    raise 'postgres-db args: [] must retain auto-tuned postgres args' unless find_dep(r23_empty_args, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'args').first == 'postgres'

    # P1-4: IPv6 and IPv4 siteUrl omit Ingress rule host / TLS hosts and HTTPRoute hostnames (wildcard) unless explicit DNS host is supplied.
    r23_ipv6_edge = render({
      'siteUrl' => 'https://[2001:db8::1]:8443',
      'ingress' => { 'enabled' => true, 'tlsSecretName' => 'ip-san-tls', 'warehouseHttp' => { 'enabled' => true } },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw-http' }] } }
    })
    r23_ipv6_edge.select { |d| d['kind'] == 'Ingress' }.each do |ing|
      rule = ing.dig('spec', 'rules', 0)
      raise "IPv6 siteUrl Ingress #{ing.dig('metadata', 'name')} must omit host (wildcard) and keep valid http.paths: #{rule}" if rule.key?('host') || rule.dig('http', 'paths').nil?
    end
    r23_ipv6_main_ing = r23_ipv6_edge.find { |d| d['kind'] == 'Ingress' && d.dig('metadata', 'name') == 'arch' }
    raise "IPv6 siteUrl Ingress with tlsSecretName must emit tls without invalid empty hosts: #{r23_ipv6_main_ing['spec']}" unless r23_ipv6_main_ing.dig('spec', 'tls') == [{ 'secretName' => 'ip-san-tls' }]
    r23_ipv6_edge.select { |d| d['kind'] == 'HTTPRoute' }.each do |hr|
      raise "IPv6 siteUrl HTTPRoute #{hr.dig('metadata', 'name')} must omit hostnames: #{hr['spec']}" if hr.fetch('spec').key?('hostnames')
    end
    r23_ipv4_edge = render({
      'siteUrl' => 'https://192.0.2.10',
      'ingress' => { 'enabled' => true },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }] }
    })
    r23_ipv4_ing = r23_ipv4_edge.find { |d| d['kind'] == 'Ingress' }
    r23_ipv4_hr = r23_ipv4_edge.find { |d| d['kind'] == 'HTTPRoute' }
    raise "IPv4 siteUrl Ingress/HTTPRoute must omit host/hostnames (wildcard): #{r23_ipv4_ing['spec']} / #{r23_ipv4_hr['spec']}" if r23_ipv4_ing.dig('spec', 'rules', 0).key?('host') || r23_ipv4_hr.fetch('spec').key?('hostnames')
    r23_ipv6_dns_ing = render({ 'siteUrl' => 'https://[2001:db8::1]:8443', 'ingress' => { 'enabled' => true, 'host' => 'posthog.example.test', 'tlsSecretName' => 'tls' } }).find { |d| d['kind'] == 'Ingress' }
    raise 'IPv6 siteUrl with explicit DNS ingress.host + tlsSecretName must render host and tls cleanly' unless r23_ipv6_dns_ing.dig('spec', 'rules', 0, 'host') == 'posthog.example.test' &&
      r23_ipv6_dns_ing.dig('spec', 'tls') == [{ 'secretName' => 'tls', 'hosts' => ['posthog.example.test'] }]

    # P2-1: NOTES.txt warns for envFrom external Data Warehouse when remoteUrlAllowHosts is null, and clears when set.
    r23_dw_warn_notes = render_notes(r22_envfrom_dw_vals)
    raise "envFrom external DW without remoteUrlAllowHosts must warn in NOTES.txt:\n#{r23_dw_warn_notes}" unless r23_dw_warn_notes.include?('External Data Warehouse is enabled without literal warehouse.env')
    r23_dw_ok_notes = render_notes(r22_envfrom_dw_vals.merge('clickhouse' => { 'settings' => { 'remoteUrlAllowHosts' => ['^wh\\.s3\\.amazonaws\\.com$'] } }))
    raise 'explicit remoteUrlAllowHosts must clear envFrom external DW NOTES warning' if r23_dw_ok_notes.include?('External Data Warehouse is enabled without literal warehouse.env')

    # P2-2: extraConfig.prometheus activates component exporter when metrics.exporters.enabled is null, while explicit false disables both (without churning server.xml).
    r23_prom_auto = render({ 'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 9364 } } } } })
    r23_prom_ch = r23_prom_auto.find { |d| d['kind'] == 'ClickHouseCluster' }
    raise 'clickhouse extraConfig.prometheus with metrics.exporters.enabled=null must enable ClickHouse exporter on 9364 without enabling Keeper or server.xml <prometheus>' unless !r23_prom_auto.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<prometheus>') &&
      r23_prom_ch.dig('spec', 'settings', 'extraConfig', 'prometheus') == { 'asynchronous_metrics' => true, 'endpoint' => '/metrics', 'events' => true, 'metrics' => true, 'port' => 9364 } &&
      r23_prom_ch.dig('spec', 'annotations', 'checksum/posthog-assets') == default_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets') &&
      r23_prom_auto.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').any? { |p| p['name'] == 'metrics' && p['port'] == 9364 } &&
      !r23_prom_auto.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' } &&
      !(r23_prom_auto.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus')

    r23_prom_explicit_off = render({
      'metrics' => { 'exporters' => { 'enabled' => false } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 9364 } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 9365 } } }
    })
    raise 'metrics.exporters.enabled=false must keep both ClickHouse and Keeper exporters disabled even with extraConfig.prometheus maps' if (r23_prom_explicit_off.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      (r23_prom_explicit_off.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      r23_prom_explicit_off.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').any? { |p| p['name'] == 'metrics' } ||
      r23_prom_explicit_off.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' }

    # Round-24 fixes, guardrail relaxations, and lightweight operator pass-throughs:
    r24_dw_off_docs, r24_dw_empty_ep, r24_dw_no_region, r24_pg_s3_sec, r24_caddy_cl, r24_caddy_np, r24_tgp_null, r24_upper_host, r24_null_scalars, r24_backoff_zero, r24_kafka_aff, r24_ops_pass = parallel_map([
      # P1-1a: features.dataWarehouse.enabled=false omits ClickHouse <warehouse> XML/env, runtime web DW vars, and secretEnv DW validation.
      -> {
        render({
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'clickhouse' => { 'settings' => { 'remoteUrlAllowHosts' => nil } },
          'warehouse' => {
            'existingSecret' => 'dw-sec',
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_REGION' => 'us-east-1',
              'AWS_ACCESS_KEY_ID' => 'ak',
              'AWS_SECRET_ACCESS_KEY' => 'sk',
              'DATAWAREHOUSE_BUCKET' => 'prod-dw'
            },
            'secretEnv' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'WH_EP',
              'DATAWAREHOUSE_BUCKET_DOMAIN' => 'WH_DOM'
            }
          }
        })
      },
      # P1-1b: Empty WAREHOUSE_CLICKHOUSE_S3_ENDPOINT="" is treated as unset cleanly.
      -> { render({ 'warehouse' => { 'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => '' } } }) },
      # P1-1c: External warehouse S3 endpoint without AWS_REGION (MinIO/R2/Ceph) renders cleanly without <region> and trims endpoint.
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => '  https://minio.internal/wh/  ',
              'AWS_ACCESS_KEY_ID' => 'ak',
              'AWS_SECRET_ACCESS_KEY' => 'sk'
            }
          }
        })
      },
      # P1-2: Dedicated postgres.external.existingSecret (+ custom key names) & rustfs.external.accessKeySecretKey without auth.existingSecret.
      -> {
        render({
          'auth' => { 'existingSecret' => '' },
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'postgres' => {
            'enabled' => false,
            'external' => {
              'host' => 'rds.internal',
              'existingSecret' => 'pg-only-sec',
              'databaseUrlSecretKey' => 'DB_URI',
              'cyclotronDatabaseUrlSecretKey' => 'CYC_URI',
              'passwordSecretKey' => 'PG_PW'
            }
          },
          'rustfs' => {
            'enabled' => false,
            'external' => {
              'endpoint' => 'https://s3.internal',
              'existingSecret' => 's3-only-sec',
              'accessKeySecretKey' => 'S3_AK',
              'secretKeyKey' => 'S3_SK'
            }
          }
        }, fast_secrets: false)
      },
      # P1-3a: Layered prod(LoadBalancer)->dev(ClusterIP) overlay omits LB/NodePort fields cleanly.
      -> {
        render({
          'caddy-proxy' => {
            'service' => {
              'type' => 'ClusterIP',
              'nodePort' => 30080,
              'externalTrafficPolicy' => 'Local',
              'loadBalancerClass' => 'service.k8s.aws/nlb',
              'loadBalancerSourceRanges' => ['10.0.0.0/8'],
              'allocateLoadBalancerNodePorts' => false
            }
          }
        })
      },
      # P1-3b: Layered prod(LoadBalancer)->staging(NodePort) keeps nodePort/externalTrafficPolicy and omits LB-only fields.
      -> {
        render({
          'caddy-proxy' => {
            'service' => {
              'type' => 'NodePort',
              'nodePort' => 30080,
              'externalTrafficPolicy' => 'Local',
              'loadBalancerClass' => 'service.k8s.aws/nlb',
              'loadBalancerSourceRanges' => ['10.0.0.0/8'],
              'allocateLoadBalancerNodePorts' => false
            }
          }
        })
      },
      # P2-1: Null terminationGracePeriodSeconds resets back to module defaults (1230/600/360), not 120.
      -> {
        render({
          'workloads' => {
            'celery-worker' => { 'terminationGracePeriodSeconds' => nil },
            'warehouse-load-worker' => { 'terminationGracePeriodSeconds' => nil },
            'temporal-django-worker' => { 'terminationGracePeriodSeconds' => nil }
          }
        })
      },
      # P2-2: Explicit uppercase ingress.host and httpRoute.hostnames normalize to lowercase RFC 1123.
      -> {
        render({
          'ingress' => { 'enabled' => true, 'host' => 'PostHog.Example.Test', 'tlsSecretName' => 'tls', 'warehouseHttp' => { 'enabled' => true } },
          'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => ['PostHog.Example.Test', '*.PostHog.Example.Test'] }
        })
      },
      # P2-3: Nullable base-overlay scalar resets (including ttlSecondsAfterFinished: null) + personhog-leader scaling + Keeper 9-node odd quorum.
      -> {
        render({
          'migration' => { 'timeoutSeconds' => nil, 'backoffLimit' => nil, 'ttlSecondsAfterFinished' => nil },
          'clickhouse' => { 'shards' => nil, 'replicas' => nil },
          'keeper' => { 'replicas' => 9 },
          'kafka' => { 'defaultPartitions' => nil, 'replicationFactor' => nil, 'minInSyncReplicas' => nil },
          'workloads' => { 'personhog-leader' => { 'replicas' => 2, 'autoscaling' => { 'enabled' => true, 'minReplicas' => 2, 'maxReplicas' => 4 } } }
        })
      },
      # Explicit falsy backoffLimit: 0 must render 0, not fallback 3.
      -> { render({ 'migration' => { 'backoffLimit' => 0 } }) },
      # Kafka nodeSelector must compose with user affinity.nodeAffinity (multi-term + matchFields + preferred) and survive nodeAffinity: null.
      -> {
        render({
          'kafka' => {
            'brokers' => {
              'nodeSelector' => { 'workload.pool' => 'kafka' },
              'affinity' => {
                'nodeAffinity' => {
                  'preferredDuringSchedulingIgnoredDuringExecution' => [
                    { 'weight' => 50, 'preference' => { 'matchExpressions' => [{ 'key' => 'disk', 'operator' => 'In', 'values' => ['nvme'] }] } }
                  ],
                  'requiredDuringSchedulingIgnoredDuringExecution' => {
                    'nodeSelectorTerms' => [
                      {
                        'matchExpressions' => [{ 'key' => 'topology.kubernetes.io/zone', 'operator' => 'In', 'values' => ['az-a'] }],
                        'matchFields' => [{ 'key' => 'metadata.name', 'operator' => 'NotIn', 'values' => ['bad-node'] }]
                      },
                      {
                        'matchExpressions' => [{ 'key' => 'topology.kubernetes.io/zone', 'operator' => 'In', 'values' => ['az-b'] }]
                      }
                    ]
                  }
                }
              }
            },
            'controllers' => {
              'affinity' => { 'nodeAffinity' => nil }
            }
          }
        })
      },
      # Ergonomic pass-throughs: warehouse.envFrom, ClickHouse/Keeper grace/podLabels/env, Kafka helper scopes/affinity/podLabels, etcd.defrag & rustfs.lifecycle parity.
      -> {
        render({
          'warehouse' => {
            'env' => { 'USE_LOCAL_SETUP' => 'false' },
            'envFrom' => [{ 'secretRef' => { 'name' => 'dw-shared-cfg' } }]
          },
          'clickhouse' => {
            'terminationGracePeriodSeconds' => 300,
            'podLabels' => { 'cost-center' => 'analytics', 'app.kubernetes.io/component' => 'tamper' },
            'env' => { 'HTTP_PROXY' => 'http://proxy.internal:8080' },
            'secretEnv' => { 'CH_EXTRA_TOKEN' => 'EXTRA_CH_KEY' }
          },
          'keeper' => {
            'terminationGracePeriodSeconds' => 180,
            'podLabels' => { 'cost-center' => 'keeper' }
          },
          'kafka' => {
            'brokers' => {
              'replicas' => 2,
              'podLabels' => { 'pool' => 'kafka-broker' },
              'affinity' => { 'podAntiAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => [{ 'topologyKey' => 'kubernetes.io/hostname' }] } }
            },
            'entityOperator' => { 'podAnnotations' => { 'eo.io/tag' => '1' }, 'podLabels' => { 'role' => 'eo' } },
            'cruiseControl' => { 'enabled' => true, 'podAnnotations' => { 'cc.io/tag' => '1' }, 'priorityClassName' => 'kafka-ops' },
            'exporter' => { 'enabled' => true, 'podAnnotations' => { 'ke.io/tag' => '1' } }
          },
          'etcd' => {
            'defrag' => {
              'enabled' => true,
              'timeZone' => 'Asia/Seoul',
              'suspend' => true,
              'podLabels' => { 'job-team' => 'infra' },
              'nodeSelector' => { 'pool' => 'defrag' },
              'tolerations' => [{ 'key' => 'defrag', 'operator' => 'Exists' }],
              'priorityClassName' => 'defrag-prio'
            }
          },
          'rustfs' => {
            'lifecycle' => {
              'jobAnnotations' => { 'lifecycle.io/owner' => 'storage' },
              'podLabels' => { 'job-team' => 'storage' },
              'runtimeClassName' => 'gvisor',
              'dnsPolicy' => 'ClusterFirst',
              'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] }
            }
          }
        })
      }
    ], threads: 6, &:call)

    # Assertions for Round-24 P1-1
    r24_ch_off = r24_dw_off_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    r24_ch_off_env = r24_ch_off.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    raise "dataWarehouse=false leaked warehouse S3 XML/env into ClickHouse or web: ch_env=#{r24_ch_off_env}" if r24_dw_off_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<warehouse>') ||
      r24_ch_off_env.any? { |k| k.start_with?('AWS_', 'WAREHOUSE_') } ||
      container_env(find_dep(r24_dw_off_docs, 'web')).any? { |e| e['name'] == 'DATAWAREHOUSE_BUCKET' }
    raise 'empty WAREHOUSE_CLICKHOUSE_S3_ENDPOINT="" must omit <warehouse>' if r24_dw_empty_ep.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<warehouse>')
    r24_no_reg_xml = r24_dw_no_region.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r24_no_reg_ch_env = r24_dw_no_region.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    raise 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT without AWS_REGION must render <warehouse> without <region> and trimmed endpoint' unless r24_no_reg_xml.include?('<warehouse>') &&
      !r24_no_reg_xml.include?('from_env="WAREHOUSE_CLICKHOUSE_S3_REGION"') &&
      !r24_no_reg_xml.include?('from_env="AWS_REGION"') &&
      env_value(r24_no_reg_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT') == 'https://minio.internal/wh/'

    # Assertions for Round-24 P1-2
    r24_web_sec_env = container_env(find_dep(r24_pg_s3_sec, 'web'))
    r24_temp_sec_env = container_env(find_dep(r24_pg_s3_sec, 'temporal'))
    r24_plugins_sec_env = container_env(find_dep(r24_pg_s3_sec, 'plugins'))
    r24_ff_sec_env = container_env(find_dep(r24_pg_s3_sec, 'feature-flags'))
    r24_mig_inits = r24_pg_s3_sec.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers')
    r24_cyc_mig_env = r24_mig_inits.find { |c| c['name'] == 'migrate-cyclotron' }.fetch('env')
    r24_pp_mig_env = r24_mig_inits.find { |c| c['name'] == 'postgres-patches' }.fetch('env')
    raise 'postgres.external.existingSecret custom key wiring failed' unless r24_web_sec_env.include?({ 'name' => 'DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'DB_URI' } } }) &&
      r24_web_sec_env.include?({ 'name' => 'PGPASSWORD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'PG_PW' } } }) &&
      r24_temp_sec_env.include?({ 'name' => 'POSTGRES_PWD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'PG_PW' } } }) &&
      r24_plugins_sec_env.include?({ 'name' => 'CYCLOTRON_NODE_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'CYC_URI' } } }) &&
      r24_cyc_mig_env.include?({ 'name' => 'CYCLOTRON_NODE_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'CYC_URI' } } }) &&
      r24_pp_mig_env.include?({ 'name' => 'DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'DB_URI' } } })
    raise 'rustfs.external.accessKeySecretKey wiring failed' unless r24_web_sec_env.include?({ 'name' => 'OBJECT_STORAGE_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 's3-only-sec', 'key' => 'S3_AK' } } }) &&
      r24_web_sec_env.include?({ 'name' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 's3-only-sec', 'key' => 'S3_SK' } } }) &&
      r24_ff_sec_env.include?({ 'name' => 'AWS_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 's3-only-sec', 'key' => 'S3_AK' } } })

    # Assertions for Round-24 P1-3
    r24_cl_svc = r24_caddy_cl.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.fetch('spec')
    raise "ClusterIP overlay must omit LB/NodePort fields cleanly: #{r24_cl_svc}" if %w[externalTrafficPolicy loadBalancerClass loadBalancerSourceRanges allocateLoadBalancerNodePorts].any? { |k| r24_cl_svc.key?(k) } ||
      r24_cl_svc['ports'].any? { |p| p.key?('nodePort') }
    r24_np_svc = r24_caddy_np.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.fetch('spec')
    raise "NodePort overlay must keep nodePort/externalTrafficPolicy and omit LB-only fields: #{r24_np_svc}" unless r24_np_svc['externalTrafficPolicy'] == 'Local' &&
      r24_np_svc['ports'].find { |p| p['port'] == 80 }['nodePort'] == 30080 &&
      %w[loadBalancerClass loadBalancerSourceRanges allocateLoadBalancerNodePorts].none? { |k| r24_np_svc.key?(k) }

    # Assertions for Round-24 P2-1
    { 'celery-worker' => 1230, 'warehouse-load-worker' => 600, 'temporal-django-worker' => 360 }.each do |wk, expected_tgp|
      actual_tgp = find_dep(r24_tgp_null, wk).dig('spec', 'template', 'spec', 'terminationGracePeriodSeconds')
      raise "#{wk} terminationGracePeriodSeconds: nil must preserve module default #{expected_tgp}, got #{actual_tgp}" unless actual_tgp == expected_tgp
    end

    # Assertions for Round-24 P2-2
    r24_upper_host.select { |d| d['kind'] == 'Ingress' }.each do |ing|
      raise "explicit uppercase ingress.host not lowercased on #{ing.dig('metadata', 'name')}: #{ing['spec']}" unless ing.dig('spec', 'rules', 0, 'host') == 'posthog.example.test'
    end
    raise 'explicit uppercase ingress.host TLS hosts not lowercased' unless r24_upper_host.find { |d| d['kind'] == 'Ingress' && d.dig('metadata', 'name') == 'arch' }.dig('spec', 'tls', 0, 'hosts') == ['posthog.example.test']
    raise 'explicit uppercase httpRoute.hostnames not lowercased' unless r24_upper_host.find { |d| d['kind'] == 'HTTPRoute' }.dig('spec', 'hostnames') == ['posthog.example.test', '*.posthog.example.test']

    # Assertions for Round-24 P2-3 (including module templates + KafkaTopic + backoffLimit: 0)
    raise 'personhog-leader scaling + HPA must render cleanly' unless r24_null_scalars.any? { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-personhog-leader' }
    raise 'keeper.replicas=9 odd quorum must render cleanly' unless r24_null_scalars.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'replicas') == 9
    r24_null_mig = r24_null_scalars.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    r24_null_ch = r24_null_scalars.find { |d| d['kind'] == 'ClickHouseCluster' }
    r24_null_cm = r24_null_scalars.find { |d| d['kind'] == 'ConfigMap' && d.dig('data', 'clickhouse--topology.json') }.fetch('data')
    r24_null_topo = JSON.parse(r24_null_cm.fetch('clickhouse--topology.json'))
    r24_null_topic = r24_null_scalars.find { |d| d['kind'] == 'KafkaTopic' && d.dig('metadata', 'name') == 'events-plugin-ingestion' }
    r24_null_wk_env = r24_null_mig.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-kafka' }.fetch('env')
    raise "null scalar resets failed: topo=#{r24_null_topo}" unless r24_null_mig.dig('spec', 'activeDeadlineSeconds') == 4800 &&
      r24_null_mig.dig('spec', 'backoffLimit') == 3 &&
      r24_null_ch.dig('spec', 'shards') == 1 &&
      r24_null_ch.dig('spec', 'replicas') == 1 &&
      r24_null_topo['shards'] == 1 && r24_null_topo['replicas'] == 1 && r24_null_topo['timeout_seconds'] == 4800 &&
      !xml_texts(r24_null_cm.fetch('clickhouse--cluster.xml'), '//remote_servers/posthog/shard/replica/host').empty? &&
      r24_null_wk_env.include?({ 'name' => 'INIT_TIMEOUT_SECONDS', 'value' => '4800' }) &&
      r24_null_topic.dig('spec', 'partitions') == 1 && r24_null_topic.dig('spec', 'replicas') == 1
    raise 'explicit migration.backoffLimit=0 must render 0' unless r24_backoff_zero.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'backoffLimit') == 0

    # Assertions for Kafka nodeSelector + user affinity.nodeAffinity composition
    r24_brk_na = r24_kafka_aff.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'affinity', 'nodeAffinity')
    r24_brk_terms = r24_brk_na.dig('requiredDuringSchedulingIgnoredDuringExecution', 'nodeSelectorTerms')
    r24_ctrl_terms = r24_kafka_aff.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-controller' }.dig('spec', 'template', 'pod', 'affinity', 'nodeAffinity', 'requiredDuringSchedulingIgnoredDuringExecution', 'nodeSelectorTerms')
    raise "Kafka nodeAffinity composition failed: #{r24_brk_na}" unless r24_brk_na['preferredDuringSchedulingIgnoredDuringExecution']&.length == 1 &&
      r24_brk_terms.length == 2 &&
      r24_brk_terms[0]['matchFields'] == [{ 'key' => 'metadata.name', 'operator' => 'NotIn', 'values' => ['bad-node'] }] &&
      r24_brk_terms.all? { |t| t['matchExpressions'].include?({ 'key' => 'workload.pool', 'operator' => 'In', 'values' => ['kafka'] }) } &&
      r24_brk_terms[0]['matchExpressions'].include?({ 'key' => 'topology.kubernetes.io/zone', 'operator' => 'In', 'values' => ['az-a'] }) &&
      r24_brk_terms[1]['matchExpressions'].include?({ 'key' => 'topology.kubernetes.io/zone', 'operator' => 'In', 'values' => ['az-b'] }) &&
      r24_ctrl_terms == [{ 'matchExpressions' => [{ 'key' => 'kubernetes.io/os', 'operator' => 'In', 'values' => ['linux'] }] }]

    # Assertions for Round-24 ergonomic pass-throughs
    %w[web celery-worker temporal-django-worker warehouse-load-worker].each do |dw|
      ef = find_dep(r24_ops_pass, dw).dig('spec', 'template', 'spec', 'containers', 0, 'envFrom')
      raise "#{dw} missing warehouse.envFrom: #{ef}" unless ef == [{ 'secretRef' => { 'name' => 'dw-shared-cfg' } }]
    end
    raise 'celery-beat must NOT receive warehouse.envFrom' if find_dep(r24_ops_pass, 'celery-beat').dig('spec', 'template', 'spec', 'containers', 0).key?('envFrom')
    r24_mig_pg = r24_ops_pass.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }
    raise 'migration Django steps missing warehouse.envFrom' unless r24_mig_pg['envFrom'] == [{ 'secretRef' => { 'name' => 'dw-shared-cfg' } }]
    r24_ch = r24_ops_pass.find { |d| d['kind'] == 'ClickHouseCluster' }
    r24_kp = r24_ops_pass.find { |d| d['kind'] == 'KeeperCluster' }
    raise 'ClickHouse terminationGracePeriodSeconds/podLabels/env/secretEnv mismatch' unless r24_ch.dig('spec', 'podTemplate', 'terminationGracePeriodSeconds') == 300 &&
      r24_ch.dig('spec', 'labels') == { 'app.kubernetes.io/component' => 'clickhouse', 'cost-center' => 'analytics', 'posthog.com/release' => 'arch' } &&
      r24_ch.dig('spec', 'containerTemplate', 'env').include?({ 'name' => 'HTTP_PROXY', 'value' => 'http://proxy.internal:8080' }) &&
      r24_ch.dig('spec', 'containerTemplate', 'env').include?({ 'name' => 'CH_EXTRA_TOKEN', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'EXTRA_CH_KEY' } } })
    raise 'Keeper terminationGracePeriodSeconds/podLabels mismatch' unless r24_kp.dig('spec', 'podTemplate', 'terminationGracePeriodSeconds') == 180 &&
      r24_kp.dig('spec', 'labels', 'cost-center') == 'keeper'
    r24_kf = r24_ops_pass.find { |d| d['kind'] == 'Kafka' }
    r24_kf_pool = r24_ops_pass.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
    raise 'Kafka helper pod scopes and broker affinity/podLabels mismatch' unless r24_kf.dig('spec', 'entityOperator', 'template', 'pod', 'metadata', 'annotations', 'eo.io/tag') == '1' &&
      r24_kf.dig('spec', 'entityOperator', 'template', 'pod', 'metadata', 'labels', 'role') == 'eo' &&
      r24_kf.dig('spec', 'cruiseControl', 'template', 'pod', 'priorityClassName') == 'kafka-ops' &&
      r24_kf.dig('spec', 'kafkaExporter', 'template', 'pod', 'metadata', 'annotations', 'ke.io/tag') == '1' &&
      r24_kf_pool.dig('spec', 'template', 'pod', 'metadata', 'labels', 'pool') == 'kafka-broker' &&
      r24_kf_pool.dig('spec', 'template', 'pod', 'affinity', 'podAntiAffinity', 'requiredDuringSchedulingIgnoredDuringExecution') &&
      r24_kf_pool.dig('spec', 'template', 'pod', 'affinity', 'nodeAffinity')
    r24_defrag = r24_ops_pass.find { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }
    raise 'etcd.defrag timeZone/suspend/scheduling/podLabels mismatch' unless r24_defrag.dig('spec', 'timeZone') == 'Asia/Seoul' &&
      r24_defrag.dig('spec', 'suspend') == true &&
      r24_defrag.dig('spec', 'jobTemplate', 'spec', 'template', 'metadata', 'labels', 'job-team') == 'infra' &&
      r24_defrag.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'nodeSelector') == { 'pool' => 'defrag' } &&
      r24_defrag.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'priorityClassName') == 'defrag-prio'
    r24_lc = r24_ops_pass.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
    raise 'rustfs.lifecycle jobAnnotations/podLabels/runtimeClassName/dnsPolicy/dnsConfig mismatch' unless r24_lc.dig('metadata', 'annotations', 'lifecycle.io/owner') == 'storage' &&
      r24_lc.dig('spec', 'template', 'metadata', 'labels', 'job-team') == 'storage' &&
      r24_lc.dig('spec', 'template', 'spec', 'runtimeClassName') == 'gvisor' &&
      r24_lc.dig('spec', 'template', 'spec', 'dnsPolicy') == 'ClusterFirst' &&
      r24_lc.dig('spec', 'template', 'spec', 'dnsConfig', 'options') == [{ 'name' => 'ndots', 'value' => '2' }]

    # Round-25 bug fixes & over-guardrail relaxations:
    r25_ws_aws, r25_null_resets, r25_sched_inherit, r25_relax_docs, r25_ws_host, r25_sec_dw_notes = parallel_map([
      # P1-1: Whitespace-only AWS_REGION / AWS_SESSION_TOKEN omits both <region>/<session_token> XML and container env cleanly.
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_ACCESS_KEY_ID' => 'ak',
              'AWS_SECRET_ACCESS_KEY' => 'sk',
              'AWS_REGION' => '   ',
              'AWS_SESSION_TOKEN' => '   '
            }
          }
        })
      },
      # P1-2 & P2-1: Nullable maxConnections (1000), syncReplicatedSchema (true), keepTopics (true), kafkaPool replicas (3/1), and empty schedule/regex defaults.
      -> {
        render({
          'postgres' => { 'maxConnections' => nil, 'external' => nil },
          'redis' => { 'external' => nil },
          'valkey' => { 'external' => nil },
          'etcd' => { 'external' => nil, 'defrag' => { 'enabled' => true, 'schedule' => '' } },
          'temporal' => { 'external' => nil },
          'rustfs' => { 'external' => nil },
          'clickhouse' => { 'syncReplicatedSchema' => nil, 'settings' => { 'textLogLevel' => 'test' } },
          'kafka' => { 'keepTopics' => nil, 'controllers' => { 'replicas' => nil }, 'brokers' => { 'replicas' => nil }, 'exporter' => { 'enabled' => true, 'topicRegex' => '', 'groupRegex' => '' } },
          'caddy-proxy' => { 'service' => { 'type' => '' } },
          'persistence' => { 'postgres-db' => { 'existingClaim' => 'pre-created-pg', 'size' => '' } },
          'warehouse' => {
            'existingSecret' => 'wh-sec',
            'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://stale-base.example.com/', 'AWS_ACCESS_KEY_ID' => 'ak', 'AWS_SECRET_ACCESS_KEY' => 'sk' },
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'WH_EP' }
          }
        })
      },
      # P2-2: Component-level nodeSelector: null / tolerations: null inherits global/parent scheduling instead of wiping it.
      -> {
        render({
          'tolerations' => [{ 'key' => 'global', 'operator' => 'Exists' }],
          'clickhouse' => { 'nodeSelector' => nil, 'tolerations' => nil },
          'keeper' => { 'nodeSelector' => nil, 'tolerations' => nil },
          'kafka' => { 'brokers' => { 'nodeSelector' => nil, 'tolerations' => nil } },
          'workloads' => {
            'etcd' => { 'nodeSelector' => { 'pool' => 'etcd-parent' } },
            'rustfs-storage' => { 'nodeSelector' => { 'pool' => 'rustfs-parent' } }
          },
          'etcd' => { 'defrag' => { 'enabled' => true, 'nodeSelector' => nil, 'tolerations' => nil } },
          'rustfs' => { 'lifecycle' => { 'nodeSelector' => nil, 'tolerations' => nil } }
        })
      },
      # Over-guardrail relaxations: disabled image null, disabled workload autoscaling, BUCKET_PATH="", POD_NAME override, custom/future lifecycle handler.
      -> {
        render({
          'features' => { 'browserless' => { 'enabled' => false }, 'sessionReplay' => { 'enabled' => false } },
          'images' => { 'browserless' => nil },
          'workloads' => {
            'replay-capture' => { 'autoscaling' => { 'enabled' => true, 'managedExternally' => true, 'minReplicas' => 5, 'maxReplicas' => 2 } },
            'personhog-leader' => { 'env' => { 'POD_NAME' => 'custom-leader-id' } },
            'web' => { 'lifecycle' => { 'preStop' => { 'stopSignal' => 'SIGTERM' } } }
          },
          'warehouse' => {
            'env' => {
              'USE_LOCAL_SETUP' => 'false',
              'DATAWAREHOUSE_BUCKET' => 'root-bucket',
              'DATAWAREHOUSE_BUCKET_DOMAIN' => 'root-bucket.s3.amazonaws.com',
              'BUCKET_URL' => 's3://root-bucket',
              'BUCKET_PATH' => ''
            }
          }
        })
      },
      # Minor-6: Whitespace-only ingress.host / httpRoute.hostnames fall back cleanly to siteUrl host.
      -> {
        render({
          'ingress' => { 'enabled' => true, 'host' => '   ' },
          'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => ['   '] }
        })
      },
      # warehouse.secretEnv without remoteUrlAllowHosts renders cleanly and emits NOTES.txt warning (matching envFrom).
      -> {
        render_notes({
          'warehouse' => {
            'existingSecret' => 'wh-sec',
            'env' => { 'AWS_REGION' => 'us-east-1', 'AWS_ACCESS_KEY_ID' => 'ak' },
            'secretEnv' => { 'AWS_SECRET_ACCESS_KEY' => 'sk', 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'WH_EP' }
          }
        })
      }
    ], threads: 6, &:call)

    r25_ws_xml = r25_ws_aws.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r25_ws_env = r25_ws_aws.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    raise "whitespace AWS_REGION/AWS_SESSION_TOKEN must be omitted from XML and env: #{r25_ws_env}" if r25_ws_xml.include?('from_env="WAREHOUSE_CLICKHOUSE_S3_REGION"') ||
      r25_ws_xml.include?('from_env="WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN"') ||
      r25_ws_xml.include?('from_env="AWS_REGION"') ||
      r25_ws_xml.include?('from_env="AWS_SESSION_TOKEN"') ||
      %w[AWS_REGION AWS_SESSION_TOKEN WAREHOUSE_CLICKHOUSE_S3_REGION WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN].any? { |k| r25_ws_env.include?(k) }

    r25_pg_args = find_dep(r25_null_resets, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    r25_mig_ch_cmd = r25_null_resets.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-clickhouse' }.fetch('command')
    r25_topic = r25_null_resets.find { |d| d['kind'] == 'KafkaTopic' && d.dig('metadata', 'name') == 'events-plugin-ingestion' }
    r25_ctrl = r25_null_resets.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-controller' }
    r25_brk = r25_null_resets.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
    r25_defrag = r25_null_resets.find { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }
    r25_kf = r25_null_resets.find { |d| d['kind'] == 'Kafka' }
    r25_null_xml = r25_null_resets.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "Round-25 nullable defaults mismatch: pg=#{r25_pg_args} ch=#{r25_mig_ch_cmd}" unless r25_pg_args.include?('max_connections=1000') &&
      r25_mig_ch_cmd.include?('./bin/migrate') &&
      r25_topic.dig('metadata', 'annotations', 'helm.sh/resource-policy') == 'keep' &&
      r25_ctrl.dig('spec', 'replicas') == 3 && r25_brk.dig('spec', 'replicas') == 1 &&
      r25_defrag.dig('spec', 'schedule') == '0 3 * * 0' &&
      r25_kf.dig('spec', 'kafkaExporter', 'topicRegex') == '.*' &&
      r25_kf.dig('spec', 'kafkaExporter', 'groupRegex') == '.*' &&
      !r25_null_xml.include?('stale-base')

    raise 'component nodeSelector: nil / tolerations: nil must inherit global scheduling' unless r25_sched_inherit.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'nodeSelector') == { 'kubernetes.io/os' => 'linux' } &&
      r25_sched_inherit.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'tolerations') == [{ 'key' => 'global', 'operator' => 'Exists' }] &&
      r25_sched_inherit.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'affinity', 'nodeAffinity', 'requiredDuringSchedulingIgnoredDuringExecution', 'nodeSelectorTerms') == [{ 'matchExpressions' => [{ 'key' => 'kubernetes.io/os', 'operator' => 'In', 'values' => ['linux'] }] }] &&
      r25_sched_inherit.find { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'nodeSelector') == { 'kubernetes.io/os' => 'linux' } &&
      r25_sched_inherit.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template', 'spec', 'nodeSelector') == { 'kubernetes.io/os' => 'linux' }

    r25_web_c = find_dep(r25_relax_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'Round-25 guardrail relaxations mismatch' unless env_value(container_env(find_dep(r25_relax_docs, 'personhog-leader')), 'POD_NAME') == 'custom-leader-id' &&
      env_value(r25_web_c['env'], 'BUCKET_PATH') == '' &&
      r25_web_c['lifecycle'] == { 'preStop' => { 'stopSignal' => 'SIGTERM' } }

    raise 'whitespace ingress.host / httpRoute.hostnames must fall back to siteUrl host' unless r25_ws_host.find { |d| d['kind'] == 'Ingress' }.dig('spec', 'rules', 0, 'host') == 'posthog.example.test' &&
      r25_ws_host.find { |d| d['kind'] == 'HTTPRoute' }.dig('spec', 'hostnames') == ['posthog.example.test']
    raise 'warehouse.secretEnv without remoteUrlAllowHosts must warn in NOTES.txt' unless r25_sec_dw_notes.include?('External Data Warehouse is enabled without literal warehouse.env')

    # Round-26 bug fixes & simplifications (mergeHandlerMap handlerless/nested-null, minReadySeconds: null, empty PDB, ClickHouse S3 helper, siteUrl trim):
    r26_probes_pdb, r26_ch_s3_sep, r26_ch_ep_only, r26_ch_irsa_clear, r26_ch_sec_notes, r26_ch_lit_notes = parallel_map([
      -> {
        render({
          'siteUrl' => '  https://posthog.example.test/  ',
          'workloads' => {
            'web' => {
              'readinessProbe' => { 'httpGet' => nil, 'periodSeconds' => 20 },
              'lifecycle' => { 'preStop' => { 'sleep' => { 'seconds' => nil }, 'exec' => { 'command' => ['/bin/true'] } } },
              'podDisruptionBudget' => { 'minAvailable' => '' }
            },
            'celery-beat' => {
              'readinessProbe' => { 'periodSeconds' => 10 },
              'minReadySeconds' => nil
            },
            'celery-worker' => { 'minReadySeconds' => nil },
            'temporal-django-worker' => { 'minReadySeconds' => nil },
            'property-defs-ai' => { 'minReadySeconds' => 0 },
            'capture' => {
              'readinessProbe' => { 'httpGet' => { 'path' => nil, 'port' => nil }, 'tcpSocket' => { 'port' => 3000 } },
              'podDisruptionBudget' => { 'maxUnavailable' => '' }
            },
            'plugins' => { 'lifecycle' => { 'preStop' => { 'sleep' => { 'seconds' => nil } } } },
            'temporal' => { 'readinessProbe' => { 'grpc' => { 'port' => nil, 'service' => nil } } }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => { 'USE_LOCAL_SETUP' => 'false', 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/' },
            'envFrom' => [{ 'secretRef' => { 'name' => 'django-dw-rw' } }]
          },
          'clickhouse' => {
            'secretEnv' => { 'AWS_ACCESS_KEY_ID' => 'CH_RO_AK', 'AWS_SECRET_ACCESS_KEY' => 'CH_RO_SK' }
          }
        })
      },
      -> {
        render({
          'clickhouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => '  https://ch-only.s3.amazonaws.com/  ',
              'AWS_ACCESS_KEY_ID' => 'ch-ak',
              'AWS_SECRET_ACCESS_KEY' => 'ch-sk'
            }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_ACCESS_KEY_ID' => 'rw-ak',
              'AWS_SECRET_ACCESS_KEY' => 'rw-sk',
              'AWS_REGION' => 'us-east-1'
            }
          },
          'clickhouse' => {
            'settings' => { 's3UseEnvironmentCredentials' => true },
            'env' => { 'AWS_ACCESS_KEY_ID' => '   ', 'AWS_SECRET_ACCESS_KEY' => '', 'AWS_REGION' => '   ' }
          }
        })
      },
      -> {
        render_notes({
          'clickhouse' => {
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'CH_WH_EP', 'AWS_ACCESS_KEY_ID' => 'CH_AK', 'AWS_SECRET_ACCESS_KEY' => 'CH_SK' }
          }
        })
      },
      -> {
        render_notes({
          'warehouse' => {
            'existingSecret' => 'wh-sec',
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'WH_EP' }
          },
          'clickhouse' => {
            'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://ch-lit.s3.amazonaws.com/', 'AWS_ACCESS_KEY_ID' => 'ak', 'AWS_SECRET_ACCESS_KEY' => 'sk' }
          }
        })
      }
    ], threads: 6, &:call)

    r26_web_c = find_dep(r26_probes_pdb, 'web').dig('spec', 'template', 'spec', 'containers', 0)
    r26_cap_c = find_dep(r26_probes_pdb, 'capture').dig('spec', 'template', 'spec', 'containers', 0)
    r26_plg_c = find_dep(r26_probes_pdb, 'plugins').dig('spec', 'template', 'spec', 'containers', 0)
    r26_tmp_c = find_dep(r26_probes_pdb, 'temporal').dig('spec', 'template', 'spec', 'containers', 0)
    r26_beat_c = find_dep(r26_probes_pdb, 'celery-beat').dig('spec', 'template', 'spec', 'containers', 0)
    raise "Round-26 mergeHandlerMap / siteUrl trim mismatch: web=#{r26_web_c.slice('readinessProbe', 'lifecycle')} cap=#{r26_cap_c['readinessProbe']}" unless !r26_web_c.key?('readinessProbe') &&
      r26_web_c['lifecycle'] == { 'preStop' => { 'exec' => { 'command' => ['/bin/true'] } } } &&
      !r26_beat_c.key?('readinessProbe') &&
      r26_cap_c.dig('readinessProbe', 'tcpSocket') == { 'port' => 3000 } && !r26_cap_c['readinessProbe'].key?('httpGet') &&
      !r26_plg_c.key?('lifecycle') &&
      !r26_tmp_c.key?('readinessProbe') &&
      env_value(r26_web_c['env'], 'SITE_URL') == 'https://posthog.example.test'
    raise 'minReadySeconds: null must preserve module defaults (10/15) while 0 omits it' unless find_dep(r26_probes_pdb, 'celery-worker').dig('spec', 'minReadySeconds') == 10 &&
      find_dep(r26_probes_pdb, 'celery-beat').dig('spec', 'minReadySeconds') == 15 &&
      find_dep(r26_probes_pdb, 'temporal-django-worker').dig('spec', 'minReadySeconds') == 10 &&
      !find_dep(r26_probes_pdb, 'property-defs-ai').fetch('spec').key?('minReadySeconds')
    raise 'empty-string PDB minAvailable/maxUnavailable must not auto-enable PDBs' if r26_probes_pdb.any? { |d| d['kind'] == 'PodDisruptionBudget' && %w[arch-web arch-capture].include?(d.dig('metadata', 'name')) }

    r26_ch_sep_env = r26_ch_s3_sep.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r26_ch_sep_xml = r26_ch_s3_sep.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "clickhouse.secretEnv S3 creds alongside warehouse.envFrom failed: #{r26_ch_sep_env}" unless r26_ch_sep_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CH_RO_AK' } } }) &&
      r26_ch_sep_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CH_RO_SK' } } }) &&
      !r26_ch_sep_env.any? { |e| e['name'].start_with?('AWS_') } &&
      r26_ch_sep_xml.include?('<access_key_id from_env="WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID"') &&
      r26_ch_sep_xml.include?('<use_environment_credentials>false</use_environment_credentials>')
    r26_ch_ep_env = r26_ch_ep_only.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r26_ch_ep_xml = r26_ch_ep_only.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'clickhouse.env WAREHOUSE_CLICKHOUSE_S3_ENDPOINT must trim and auto-derive allow_hosts' unless env_value(r26_ch_ep_env, 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT') == 'https://ch-only.s3.amazonaws.com/' &&
      r26_ch_ep_xml.include?('^ch-only\\.s3\\.amazonaws\\.com$')
    r26_irsa_env_names = r26_ch_irsa_clear.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    r26_irsa_xml = r26_ch_irsa_clear.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "blank/whitespace clickhouse.env AWS_* clear must omit env vars for IRSA: #{r26_irsa_env_names}" if %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY WAREHOUSE_CLICKHOUSE_S3_REGION].any? { |k| r26_irsa_env_names.include?(k) } ||
      !r26_irsa_xml.include?('<use_environment_credentials>true</use_environment_credentials>')
    raise 'clickhouse.secretEnv WAREHOUSE_CLICKHOUSE_S3_ENDPOINT must warn in NOTES.txt' unless r26_ch_sec_notes.include?('External Data Warehouse is enabled without literal warehouse.env')
    raise 'literal clickhouse.env WAREHOUSE_CLICKHOUSE_S3_ENDPOINT overriding warehouse.secretEnv must clear NOTES.txt warning' if r26_ch_lit_notes.include?('External Data Warehouse is enabled without literal warehouse.env')

    # Round-27 fixes: atomic ClickHouse/Warehouse AWS credential layer, blank AWS_* cleanup when DW S3 endpoint is inactive, and affinity: null restoring default podAntiAffinity.
    r27_sts_ro, r27_sts_irsa, r27_dw_off_ws, r27_ep_clear_ws, r27_aff_null = parallel_map([
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_REGION' => 'us-east-1',
              'AWS_ACCESS_KEY_ID' => 'wh-ak',
              'AWS_SECRET_ACCESS_KEY' => 'wh-sk',
              'AWS_SESSION_TOKEN' => 'wh-sts-tok'
            }
          },
          'clickhouse' => {
            'env' => { 'AWS_SESSION_TOKEN' => '' },
            'secretEnv' => { 'AWS_ACCESS_KEY_ID' => 'CH_RO_AK', 'AWS_SECRET_ACCESS_KEY' => 'CH_RO_SK' }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_REGION' => 'us-east-1',
              'AWS_ACCESS_KEY_ID' => 'wh-ak',
              'AWS_SECRET_ACCESS_KEY' => 'wh-sk',
              'AWS_SESSION_TOKEN' => 'wh-sts-tok'
            }
          },
          'clickhouse' => {
            'settings' => { 's3UseEnvironmentCredentials' => true },
            'env' => { 'AWS_ACCESS_KEY_ID' => '', 'AWS_SECRET_ACCESS_KEY' => '   ', 'AWS_SESSION_TOKEN' => '' }
          }
        })
      },
      -> {
        render({
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'clickhouse' => {
            'env' => {
              'AWS_ACCESS_KEY_ID' => '   ',
              'AWS_SECRET_ACCESS_KEY' => '',
              'AWS_SESSION_TOKEN' => ' ',
              'AWS_REGION' => 'ap-northeast-2'
            },
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'STALE_WH_EP' }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_ACCESS_KEY_ID' => 'wh-ak',
              'AWS_SECRET_ACCESS_KEY' => 'wh-sk'
            }
          },
          'clickhouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => '',
              'AWS_ACCESS_KEY_ID' => '   ',
              'AWS_REGION' => '   '
            }
          }
        })
      },
      -> {
        render({
          'workloads' => {
            'web' => { 'affinity' => nil },
            'capture' => { 'affinity' => {} }
          },
          'kafka' => {
            'brokers' => { 'affinity' => nil },
            'controllers' => { 'affinity' => {} }
          }
        })
      }
    ], threads: 5, &:call)

    r27_sts_ro_env = r27_sts_ro.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r27_sts_ro_xml = r27_sts_ro.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'clickhouse.secretEnv RO creds must not inherit warehouse AWS_SESSION_TOKEN' if r27_sts_ro_env.any? { |e| %w[AWS_SESSION_TOKEN WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY].include?(e['name']) } ||
      r27_sts_ro_xml.include?('SESSION_TOKEN') ||
      env_value(r27_sts_ro_env, 'WAREHOUSE_CLICKHOUSE_S3_REGION') != 'us-east-1' ||
      !r27_sts_ro_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CH_RO_AK' } } })

    r27_sts_irsa_names = r27_sts_irsa.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    r27_sts_irsa_xml = r27_sts_irsa.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "IRSA clear over warehouse STS must omit all AWS cred vars: #{r27_sts_irsa_names}" if %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN].any? { |k| r27_sts_irsa_names.include?(k) } ||
      !r27_sts_irsa_xml.include?('<use_environment_credentials>true</use_environment_credentials>') ||
      !r27_sts_irsa_names.include?('WAREHOUSE_CLICKHOUSE_S3_REGION')

    r27_dw_off_env = r27_dw_off_ws.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r27_dw_off_names = r27_dw_off_env.map { |e| e['name'] }
    raise "inactive DW S3 must strip blank AWS_* and stale WAREHOUSE_CLICKHOUSE_S3_ENDPOINT while preserving explicit AWS_REGION: #{r27_dw_off_env}" if %w[WAREHOUSE_CLICKHOUSE_S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN].any? { |k| r27_dw_off_names.include?(k) } ||
      env_value(r27_dw_off_env, 'AWS_REGION') != 'ap-northeast-2'

    r27_ep_clear_names = r27_ep_clear_ws.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    raise "clickhouse.env WAREHOUSE_CLICKHOUSE_S3_ENDPOINT='' must also strip blank/whitespace AWS_*: #{r27_ep_clear_names}" if %w[WAREHOUSE_CLICKHOUSE_S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_REGION].any? { |k| r27_ep_clear_names.include?(k) }

    r27_web_aff = find_dep(r27_aff_null, 'web').dig('spec', 'template', 'spec', 'affinity')
    r27_cap_aff = find_dep(r27_aff_null, 'capture').dig('spec', 'template', 'spec', 'affinity')
    r27_brk_aff = r27_aff_null.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.dig('spec', 'template', 'pod', 'affinity')
    r27_ctl_aff = r27_aff_null.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['controller'] }.dig('spec', 'template', 'pod', 'affinity')
    raise "affinity: null must restore default podAntiAffinity while affinity: {} clears it: web=#{r27_web_aff} cap=#{r27_cap_aff} brk=#{r27_brk_aff} ctl=#{r27_ctl_aff}" unless r27_web_aff&.key?('podAntiAffinity') &&
      r27_cap_aff.nil? &&
      r27_brk_aff&.key?('podAntiAffinity') &&
      r27_ctl_aff&.key?('nodeAffinity') && !r27_ctl_aff.key?('podAntiAffinity')

    # Round-28 fixes: podSecurityContext & initSecurityContext null preservation (including 2-file overlays), workload/ClickHouse env null unsetting, 2-file ClickHouse AWS null revert, USE_LOCAL_SETUP auto-default on rustfs=false, orderedEnvEntry, static PV "-", and NOTES.* warning.
    r28_sec_null, r28_env_null, r28_ext_rf_auto, r28_order_pv, r28_wild_notes, r28_two_file = parallel_map([
      -> {
        render({
          'podSecurityContext' => { 'runAsUser' => nil, 'runAsNonRoot' => nil },
          'migration' => { 'podSecurityContext' => { 'runAsUser' => nil, 'runAsNonRoot' => nil } }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
              'AWS_REGION' => 'us-east-1',
              'AWS_ACCESS_KEY_ID' => 'wh-ak',
              'AWS_SECRET_ACCESS_KEY' => 'wh-sk',
              'AWS_SESSION_TOKEN' => 'wh-sts'
            }
          },
          'clickhouse' => {
            'settings' => { 's3UseEnvironmentCredentials' => true },
            'env' => { 'AWS_ACCESS_KEY_ID' => '', 'AWS_SECRET_ACCESS_KEY' => '', 'AWS_SESSION_TOKEN' => '', 'KAFKA_HOSTS' => nil }
          },
          'workloads' => {
            'web' => {
              'env' => { 'GRANIAN_WORKERS' => nil, 'POSTHOG_SKIP_MIGRATION_CHECKS' => nil, 'USE_LOCAL_SETUP' => nil, 'FOO_MIX' => nil },
              'secretEnv' => { 'OIDC_RSA_PRIVATE_KEY' => nil, 'FOO_MIX' => 'CUSTOM_FOO' }
            },
            'plugins' => { 'env' => { 'NODE_OPTIONS' => nil } },
            'personhog-leader' => { 'env' => { 'POD_IP' => nil } }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.test', 'accessKey' => 'ak' } },
          'warehouse' => { 'env' => { 'DATAWAREHOUSE_BUCKET' => 'dw', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'dw.example.test', 'BUCKET_URL' => 's3://dw/synced', 'BUCKET_PATH' => 'synced' } }
        })
      },
      -> {
        render({
          'persistence' => { 'postgres-db' => { 'storageClass' => '-' } },
          'clickhouse' => { 'storage' => { 'storageClass' => '-' } },
          'kafka' => { 'brokers' => { 'storage' => { 'storageClass' => '-' } } },
          'workloads' => { 'web' => { 'env' => { 'AAA_DEP' => '$(ZZZ_BASE)/path', 'ZZZ_BASE' => 'root', 'LIT_DOLLAR' => '$$ESCAPED' } } }
        })
      },
      -> { render_notes({ 'clickhouse' => { 'settings' => { 'remoteUrlAllowHosts' => ['.*'] } } }) },
      -> {
        render_layers(
          {
            'clickhouse' => { 'env' => { 'AWS_ACCESS_KEY_ID' => 'ch-ak', 'AWS_SECRET_ACCESS_KEY' => 'ch-sk' } },
            'warehouse' => {
              'env' => {
                'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/',
                'AWS_ACCESS_KEY_ID' => 'wh-ak',
                'AWS_SECRET_ACCESS_KEY' => 'wh-sk'
              }
            },
            'podSecurityContext' => { 'runAsUser' => 2000, 'runAsNonRoot' => false }
          },
          {
            'podSecurityContext' => { 'runAsUser' => nil, 'runAsNonRoot' => nil },
            'clickhouse' => { 'env' => { 'AWS_ACCESS_KEY_ID' => nil, 'AWS_SECRET_ACCESS_KEY' => nil } }
          }
        )
      }
    ], threads: 6, &:call)

    r28_mig = r28_sec_null.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    r28_mig_pg_sc = r28_mig.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.fetch('securityContext')
    r28_ch_init_sc = r28_sec_null.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext')
    raise "initSecurityContext null override must preserve non-root defaults: mig=#{r28_mig_pg_sc} ch=#{r28_ch_init_sc}" unless r28_mig_pg_sc['runAsNonRoot'] == true &&
      r28_mig_pg_sc['runAsUser'] == 10001 &&
      r28_ch_init_sc['runAsNonRoot'] == true &&
      r28_ch_init_sc['runAsUser'] == 65534

    r28_2f_valkey_sc = find_dep(r28_two_file, 'valkey').dig('spec', 'template', 'spec', 'securityContext')
    r28_2f_etcd_sc = find_dep(r28_two_file, 'etcd').dig('spec', 'template', 'spec', 'securityContext')
    r28_2f_celery_sc = find_dep(r28_two_file, 'celery-worker').dig('spec', 'template', 'spec', 'securityContext')
    r28_2f_ch_env = r28_two_file.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    raise "2-file global podSecurityContext null revert must restore non-root Pod defaults: valkey=#{r28_2f_valkey_sc} etcd=#{r28_2f_etcd_sc} celery=#{r28_2f_celery_sc}" unless r28_2f_valkey_sc['runAsUser'] == 999 &&
      r28_2f_valkey_sc['runAsNonRoot'] == true &&
      r28_2f_etcd_sc['runAsUser'] == 65534 &&
      r28_2f_etcd_sc['runAsNonRoot'] == true &&
      r28_2f_celery_sc['runAsUser'] == 10001 &&
      r28_2f_celery_sc['runAsNonRoot'] == true
    raise "2-file clickhouse.env AWS null revert must restore warehouse credentials: #{r28_2f_ch_env}" unless env_value(r28_2f_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') == 'wh-ak' &&
      env_value(r28_2f_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY') == 'wh-sk' &&
      !r28_2f_ch_env.any? { |e| e['name'].start_with?('AWS_') }

    r28_ch_env_names = r28_env_null.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env').map { |e| e['name'] }
    r28_ch_xml = r28_env_null.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "clickhouse.env blank AWS clear + KAFKA_HOSTS:null must omit AWS creds & KAFKA_HOSTS and enable IRSA in <warehouse>: #{r28_ch_env_names}" if %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN KAFKA_HOSTS].any? { |k| r28_ch_env_names.include?(k) } ||
      xml_text(r28_ch_xml, '//s3/warehouse/use_environment_credentials') != 'true' ||
      !r28_ch_env_names.include?('WAREHOUSE_CLICKHOUSE_S3_REGION')
    r28_web_env = container_env(find_dep(r28_env_null, 'web'))
    r28_web_names = r28_web_env.map { |e| e['name'] }
    r28_plg_names = container_env(find_dep(r28_env_null, 'plugins')).map { |e| e['name'] }
    r28_phl_names = container_env(find_dep(r28_env_null, 'personhog-leader')).map { |e| e['name'] }
    raise "workload env/secretEnv null unsetting mismatch: web=#{r28_web_names}" if %w[GRANIAN_WORKERS POSTHOG_SKIP_MIGRATION_CHECKS OIDC_RSA_PRIVATE_KEY USE_LOCAL_SETUP].any? { |k| r28_web_names.include?(k) } ||
      r28_plg_names.include?('NODE_OPTIONS') ||
      r28_phl_names.include?('POD_IP') ||
      !r28_web_env.include?({ 'name' => 'FOO_MIX', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CUSTOM_FOO' } } })

    raise 'rustfs.enabled=false must auto-default USE_LOCAL_SETUP=false without explicit override' unless env_value(container_env(find_dep(r28_ext_rf_auto, 'web')), 'USE_LOCAL_SETUP') == 'false'

    r28_ord_names = container_env(find_dep(r28_order_pv, 'web')).map { |e| e['name'] }
    raise "orderedEnvEntry must emit ZZZ_BASE before AAA_DEP: #{r28_ord_names}" unless r28_ord_names.index('ZZZ_BASE') < r28_ord_names.index('AAA_DEP') &&
      env_value(container_env(find_dep(r28_order_pv, 'web')), 'LIT_DOLLAR') == '$$ESCAPED'
    r28_pg_pvc = r28_order_pv.find { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'name') == 'tools-posthog-arch-postgres-db' }
    r28_ch_sc = r28_order_pv.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'dataVolumeClaimSpec', 'storageClassName')
    r28_kf_sc = r28_order_pv.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.dig('spec', 'storage', 'volumes', 0, 'class')
    raise "storageClass '-' must render empty string for static PV binding: pg=#{r28_pg_pvc.dig('spec', 'storageClassName').inspect} ch=#{r28_ch_sc.inspect} kf=#{r28_kf_sc.inspect}" unless r28_pg_pvc.dig('spec', 'storageClassName') == '' && r28_ch_sc == '' && r28_kf_sc == ''
    raise 'remoteUrlAllowHosts=.* must warn in NOTES.txt' unless r28_wild_notes.include?('unrestricted ClickHouse url()/s3() egress')

    # Round-29 fixes: mergeDict/compactDict pruning nested maps emptied by 2-file null reverts (preventing HTTP 422 affinity), extraConfig.prometheus 2-file null reverts, etcd-defrag & scopedJobPod runtime/dns parity, and global: null schema.
    r29_prune_2f, r29_prom_off_2f, r29_prom_bool_2f, r29_jobs_global = parallel_map([
      -> {
        render_layers(
          {
            'clickhouse' => {
              'settings' => {
                'extraConfig' => { 'logger' => { 'level' => 'debug' } },
                'extraUsersConfig' => { 'profiles' => { 'default' => { 'max_threads' => 4 } } }
              }
            },
            'keeper' => { 'extraConfig' => { 'coordination_settings' => { 'raft_logs_level' => 'debug' } } },
            'kafka' => {
              'brokers' => {
                'nodeSelector' => {},
                'jvmOptions' => { '-XX' => { 'MaxGCPauseMillis' => '20' } },
                'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => [{ 'matchExpressions' => [{ 'key' => 'k', 'operator' => 'In', 'values' => ['v'] }] }] } } }
              }
            },
            'workloads' => {
              'plugins' => { 'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => [{ 'matchExpressions' => [{ 'key' => 'k', 'operator' => 'In', 'values' => ['v'] }] }] } } } },
              'capture' => { 'securityContext' => { 'capabilities' => { 'drop' => ['NET_RAW'] } } },
              'web' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 5, 'behavior' => { 'scaleDown' => { 'stabilizationWindowSeconds' => 100 } } } }
            }
          },
          {
            'clickhouse' => {
              'settings' => {
                'extraConfig' => { 'logger' => { 'level' => nil } },
                'extraUsersConfig' => { 'profiles' => { 'default' => { 'max_threads' => nil } } }
              }
            },
            'keeper' => { 'extraConfig' => { 'coordination_settings' => { 'raft_logs_level' => nil } } },
            'kafka' => {
              'brokers' => {
                'jvmOptions' => { '-XX' => { 'MaxGCPauseMillis' => nil } },
                'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => nil } } }
              }
            },
            'workloads' => {
              'plugins' => { 'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => nil } } } },
              'capture' => { 'securityContext' => { 'capabilities' => { 'drop' => nil } } },
              'web' => { 'autoscaling' => { 'behavior' => { 'scaleDown' => { 'stabilizationWindowSeconds' => nil } } } }
            }
          }
        )
      },
      -> {
        render_layers(
          {
            'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 9364 } } } },
            'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 9365 } } }
          },
          {
            'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => nil } } } },
            'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => nil } } }
          }
        )
      },
      -> {
        render_layers(
          {
            'metrics' => { 'exporters' => { 'enabled' => true } },
            'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'metrics' => false, 'events' => false, 'asynchronous_metrics' => false } } } }
          },
          {
            'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'metrics' => nil, 'events' => nil, 'asynchronous_metrics' => nil } } } }
          }
        )
      },
      -> {
        render({
          'global' => nil,
          'etcd' => {
            'defrag' => {
              'enabled' => true,
              'runtimeClassName' => 'gvisor',
              'dnsPolicy' => 'None',
              'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] }
            }
          },
          'rustfs' => {
            'lifecycle' => {
              'runtimeClassName' => 'kata',
              'dnsPolicy' => 'ClusterFirst',
              'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '3' }] }
            }
          }
        })
      }
    ], threads: 4, &:call)

    r29_plg_aff = find_dep(r29_prune_2f, 'plugins').dig('spec', 'template', 'spec', 'affinity')
    r29_brk_pod = r29_prune_2f.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.dig('spec', 'template', 'pod')
    r29_hpa_spec = r29_prune_2f.find { |d| d['kind'] == 'HorizontalPodAutoscaler' }.fetch('spec')
    r29_ch_set = r29_prune_2f.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings') || {}
    r29_kp_set = r29_prune_2f.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings') || {}
    r29_cap_sc = find_dep(r29_prune_2f, 'capture').dig('spec', 'template', 'spec', 'containers', 0, 'securityContext')
    raise "2-file null leaf pruning failed: plg_aff=#{r29_plg_aff} brk_aff=#{r29_brk_pod['affinity']} hpa=#{r29_hpa_spec['behavior']} ch=#{r29_ch_set} kp=#{r29_kp_set} cap=#{r29_cap_sc}" unless r29_plg_aff&.keys == ['podAntiAffinity'] &&
      r29_brk_pod.dig('affinity')&.keys == ['podAntiAffinity'] &&
      !r29_prune_2f.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.fetch('spec').key?('jvmOptions') &&
      !r29_hpa_spec.key?('behavior') &&
      !r29_ch_set.key?('extraConfig') &&
      !r29_ch_set.key?('extraUsersConfig') &&
      !r29_kp_set.key?('extraConfig') &&
      !r29_cap_sc.key?('capabilities')

    raise '2-file extraConfig.prometheus.port: null must not enable ClickHouse/Keeper exporters when global exporters are off' if (r29_prom_off_2f.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      (r29_prom_off_2f.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig') || {}).key?('prometheus') ||
      r29_prom_off_2f.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' }

    r29_prom_cfg = r29_prom_bool_2f.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus')
    raise "2-file extraConfig.prometheus boolean null revert must restore defaults: #{r29_prom_cfg}" unless r29_prom_cfg == {
      'asynchronous_metrics' => true, 'endpoint' => '/metrics', 'events' => true, 'metrics' => true, 'port' => 9363
    }

    r29_cj_spec = r29_jobs_global.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec')
    r29_lc_spec = r29_jobs_global.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template', 'spec')
    raise "etcd-defrag/rustfs-lifecycle runtime+dns mismatch: cj=#{r29_cj_spec.slice('runtimeClassName', 'dnsPolicy', 'dnsConfig')} lc=#{r29_lc_spec.slice('runtimeClassName', 'dnsPolicy', 'dnsConfig')}" unless r29_cj_spec['runtimeClassName'] == 'gvisor' &&
      r29_cj_spec['dnsPolicy'] == 'None' &&
      r29_cj_spec['dnsConfig'] == { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] } &&
      r29_lc_spec['runtimeClassName'] == 'kata' &&
      r29_lc_spec['dnsPolicy'] == 'ClusterFirst' &&
      r29_lc_spec['dnsConfig'] == { 'options' => [{ 'name' => 'ndots', 'value' => '3' }] }

    # Round-30 fixes: features.dataWarehouse.enabled=false omits warehouse.{env,secretEnv,envFrom} on migration Job & short-circuits stale USE_LOCAL_SETUP; 2-file fsGroupChangePolicy: null restores OnRootMismatch.
    r30_dw_off_docs, r30_dw_off_notes, r30_fsgp_2f = parallel_map([
      -> {
        render({
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.test', 'useWorkloadIdentity' => true } },
          'warehouse' => {
            'existingSecret' => 'dw-sec',
            'env' => { 'DATAWAREHOUSE_BUCKET' => 'prod-dw', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'dw.example.test' },
            'secretEnv' => { 'AWS_ACCESS_KEY_ID' => 'DW_AK', 'USE_LOCAL_SETUP' => 'STALE_SECRET_KEY' },
            'envFrom' => [{ 'secretRef' => { 'name' => 'dw-envfrom-sec' } }]
          }
        })
      },
      -> {
        render_notes({
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'warehouse' => { 'secretEnv' => { 'USE_LOCAL_SETUP' => 'STALE_SECRET_KEY' } }
        })
      },
      -> {
        render_layers(
          { 'podSecurityContext' => { 'fsGroupChangePolicy' => 'Always' } },
          { 'podSecurityContext' => { 'fsGroupChangePolicy' => nil } }
        )
      }
    ], threads: 3, &:call)

    r30_mig_inits = r30_dw_off_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers')
    %w[migrate-postgres migrate-clickhouse migrate-persons-async].each do |step|
      ctr = r30_mig_inits.find { |c| c['name'] == step }
      raise "dataWarehouse=false must omit warehouse.envFrom on #{step}: #{ctr['envFrom']}" unless ctr['envFrom'].nil?
      raise "dataWarehouse=false must omit warehouse.{env,secretEnv} on #{step}" if ctr.fetch('env').any? { |e| e['name'] == 'AWS_ACCESS_KEY_ID' || e['value'] == 'prod-dw' }
    end
    raise 'dataWarehouse=false must omit external DW warning in NOTES.txt' if r30_dw_off_notes.include?('External Data Warehouse is enabled')
    r30_etcd_sc = find_dep(r30_fsgp_2f, 'etcd').dig('spec', 'template', 'spec', 'securityContext')
    r30_rf_sc = find_dep(r30_fsgp_2f, 'rustfs-storage').dig('spec', 'template', 'spec', 'securityContext')
    raise "2-file global fsGroupChangePolicy: null must preserve OnRootMismatch: etcd=#{r30_etcd_sc} rustfs=#{r30_rf_sc}" unless r30_etcd_sc['fsGroupChangePolicy'] == 'OnRootMismatch' &&
      r30_rf_sc['fsGroupChangePolicy'] == 'OnRootMismatch'

    # Round-31 fixes: no @TOKEN@ expansion in user env overrides, single-pass expandValue (no cascading re-expansion), K8s millibyte/+/trailing-dot quantities, 2-file nodeSelector/dnsConfig null-leaf inheritance, plus imagePullSecrets / custom HPA metrics / PVC 63-char bypass coverage.
    r31_tokens_qty, r31_ns_dns_2f, r31_pvc_hpa = parallel_map([
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext' },
          'redis' => { 'enabled' => false, 'external' => { 'urlSecretKey' => 'EXT_REDIS_URL' } },
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal', 'user' => 'pguser@SITE_URL@' } },
          'rustfs' => { 'accessKey' => 'ak@PG_HOST@' },
          'clickhouse' => { 'resources' => { 'limits' => { 'memory' => '1395864371200m' } } },
          'workloads' => {
            'web' => { 'env' => { 'USER_TOK_1' => '@REDIS_URL@', 'USER_TOK_2' => 'pre-@SITE_URL@' } },
            'valkey' => { 'resources' => { 'limits' => { 'memory' => '1.Gi' } } },
            'ingestion-analytics-processor' => { 'resources' => { 'limits' => { 'memory' => '+2Gi' } } },
            'plugins' => { 'resources' => { 'limits' => { 'memory' => '512000000000m' } } }
          },
          'migration' => { 'env' => { 'MIG_TOK' => '@REDIS_URL@' } }
        })
      },
      -> {
        render_layers(
          {
            'workloads' => {
              'web' => { 'nodeSelector' => { 'pool' => 'app' } },
              'capture' => { 'nodeSelector' => {} },
              'etcd' => {
                'nodeSelector' => { 'pool' => 'etcd' },
                'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '3' }] }
              }
            },
            'etcd' => {
              'defrag' => {
                'enabled' => true,
                'nodeSelector' => { 'pool' => 'ops' },
                'dnsConfig' => { 'options' => [{ 'name' => 'ndots', 'value' => '2' }] }
              }
            }
          },
          {
            'workloads' => { 'web' => { 'nodeSelector' => { 'pool' => nil } } },
            'etcd' => { 'defrag' => { 'nodeSelector' => { 'pool' => nil }, 'dnsConfig' => { 'options' => nil } } }
          }
        )
      },
      -> {
        render({
          'imagePullSecrets' => [{ 'name' => 'regcred' }],
          'etcd' => { 'defrag' => { 'enabled' => true } },
          'persistence' => {
            'postgres-db' => { 'existingClaim' => 'pg-pvc' },
            'redis' => { 'existingClaim' => 'rd-pvc' },
            'etcd' => { 'existingClaim' => 'et-pvc' },
            'rustfs-storage' => { 'existingClaim' => 'rf-pvc' }
          },
          'workloads' => {
            'web' => {
              'autoscaling' => {
                'enabled' => true,
                'minReplicas' => 2,
                'maxReplicas' => 6,
                'metrics' => [{ 'type' => 'Pods', 'pods' => { 'metric' => { 'name' => 'http_rps' }, 'target' => { 'type' => 'AverageValue', 'averageValue' => '100' } } }]
              }
            }
          }
        }, release: 'a' * 31, namespace: 'n' * 20)
      }
    ], threads: 3, &:call)

    r31_web_env = container_env(find_dep(r31_tokens_qty, 'web'))
    r31_rf_env = container_env(find_dep(r31_tokens_qty, 'rustfs-storage'))
    r31_mig_pg_env = r31_tokens_qty.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.fetch('env')
    raise 'user env overrides must keep literal @TOKEN@ strings without expansion or secretKeyRef rewrite' unless r31_web_env.include?({ 'name' => 'USER_TOK_1', 'value' => '@REDIS_URL@' }) &&
      env_value(r31_web_env, 'USER_TOK_2') == 'pre-@SITE_URL@' &&
      r31_mig_pg_env.include?({ 'name' => 'MIG_TOK', 'value' => '@REDIS_URL@' })
    raise 'single-pass expandValue must not cascade-expand rustfs.accessKey or postgres.external.user' unless env_value(r31_rf_env, 'RUSTFS_ACCESS_KEY') == 'ak@PG_HOST@' &&
      env_value(r31_web_env, 'OBJECT_STORAGE_ACCESS_KEY_ID') == 'ak@PG_HOST@' &&
      env_value(r31_web_env, 'PGUSER') == 'pguser@SITE_URL@'
    raise 'parseMemoryBytes must accept K8s millibyte, trailing-dot, and +-prefixed quantities' unless find_dep(r31_tokens_qty, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, 'args').last(2) == %w[--maxmemory 768mb] &&
      env_value(container_env(find_dep(r31_tokens_qty, 'ingestion-analytics-processor')), 'NODE_OPTIONS') == '--max-old-space-size=1228' &&
      env_value(container_env(find_dep(r31_tokens_qty, 'plugins')), 'NODE_OPTIONS') == '--max-old-space-size=292'
    raise 'replay-capture must set RUST_LOG=info,rdkafka=warn matching sibling capture services' unless env_value(container_env(find_dep(default_docs, 'replay-capture')), 'RUST_LOG') == 'info,rdkafka=warn'

    r31_web_ns = find_dep(r31_ns_dns_2f, 'web').dig('spec', 'template', 'spec', 'nodeSelector')
    r31_cap_ns = find_dep(r31_ns_dns_2f, 'capture').dig('spec', 'template', 'spec', 'nodeSelector')
    r31_cj_spec = r31_ns_dns_2f.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec')
    raise "2-file null-leaf nodeSelector/dnsConfig revert must inherit global while {} still clears: web=#{r31_web_ns} cap=#{r31_cap_ns} cj=#{r31_cj_spec.slice('nodeSelector', 'dnsConfig')}" unless r31_web_ns == { 'kubernetes.io/os' => 'linux' } &&
      r31_cap_ns == {} &&
      r31_cj_spec['nodeSelector'] == { 'kubernetes.io/os' => 'linux' } &&
      !r31_cj_spec.key?('dnsConfig')

    r31_hpa_metrics = r31_pvc_hpa.find { |d| d['kind'] == 'HorizontalPodAutoscaler' }.dig('spec', 'metrics')
    raise "custom HPA metrics without CPU/mem must omit fallback CPU target: #{r31_hpa_metrics}" unless r31_hpa_metrics.length == 1 && r31_hpa_metrics.first['type'] == 'Pods'
    raise 'imagePullSecrets must propagate to Deployments, CronJob, ClickHouseCluster, KeeperCluster, and KafkaNodePools' unless find_dep(r31_pvc_hpa, 'web', release: 'a' * 31).dig('spec', 'template', 'spec', 'imagePullSecrets') == [{ 'name' => 'regcred' }] &&
      r31_pvc_hpa.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'imagePullSecrets') == [{ 'name' => 'regcred' }] &&
      r31_pvc_hpa.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'imagePullSecrets') == [{ 'name' => 'regcred' }] &&
      r31_pvc_hpa.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'podTemplate', 'imagePullSecrets') == [{ 'name' => 'regcred' }] &&
      r31_pvc_hpa.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.dig('spec', 'template', 'pod', 'imagePullSecrets') == [{ 'name' => 'regcred' }]

    # Round-32 fixes: PDB CRD/mutual-exclusion hygiene, omit empty env on migrate-cyclotron & ClickHouseCluster, ClickHouse Prometheus port conflict check, and whitespace trim consistency.
    r32_hygiene, r32_large_pdb, r32_ws_notes = parallel_map([
      -> {
        render({
          'auth' => { 'existingSecret' => '   ' },
          'clickhouse' => {
            'existingStateSecret' => '   ',
            'resources' => { 'limits' => { 'memory' => '   ' } },
            'podDisruptionBudget' => { 'minAvailable' => nil, 'maxUnavailable' => '50%' },
            'env' => {
              'KAFKA_HOSTS' => nil,
              'CLICKHOUSE_API_PASSWORD' => nil,
              'CLICKHOUSE_APP_PASSWORD' => nil,
              'CLICKHOUSE_BILLING_PASSWORD' => nil,
              'CLICKHOUSE_DICT_READER_PASSWORD' => nil,
              'CLICKHOUSE_SIGNALS_PASSWORD' => nil
            }
          },
          'keeper' => { 'podDisruptionBudget' => { 'maxUnavailable' => '50%' } },
          'kafka' => { 'podDisruptionBudget' => { 'minAvailable' => nil, 'maxUnavailable' => 0 } },
          'persistence' => { 'postgres-db' => { 'existingClaim' => '   ', 'size' => ' 20Gi ' } },
          'migration' => {
            'envFrom' => [{ 'secretRef' => { 'name' => 'cyc-ext' } }],
            'secretEnv' => { 'CYCLOTRON_NODE_DATABASE_URL' => nil }
          },
          'workloads' => {
            'web' => {
              'resources' => { 'limits' => { 'memory' => '   ' } },
              'podDisruptionBudget' => { 'minAvailable' => ' 50% ', 'unhealthyPodEvictionPolicy' => '   ' }
            },
            'capture' => { 'podDisruptionBudget' => { 'minAvailable' => 0 } }
          }
        })
      },
      -> {
        render_layers(
          YAML.safe_load_file(File.join(PosthogTestHelper::CHART, 'examples/values.large.yaml'), aliases: true),
          {
            'clickhouse' => { 'podDisruptionBudget' => { 'minAvailable' => nil, 'maxUnavailable' => 1 } },
            'rustfs' => {
              'enabled' => false,
              'external' => {
                'endpoint' => 'https://s3.us-east-1.amazonaws.com',
                'accessKey' => '  AKIA123  ',
                'existingSecret' => 's3-ext'
              }
            },
            'features' => { 'dataWarehouse' => { 'enabled' => false } }
          }
        )
      },
      -> {
        render_notes({ 'auth' => { 'existingSecret' => '   ' }, 'clickhouse' => { 'existingStateSecret' => '   ' } }, fast_secrets: false)
      }
    ], threads: 3, &:call)

    r32_cyc = r32_hygiene.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-cyclotron' }
    r32_ch = r32_hygiene.find { |d| d['kind'] == 'ClickHouseCluster' }
    r32_ch_users_xml = r32_hygiene.find { |d| d['kind'] == 'ConfigMap' && d.dig('data', 'clickhouse--users.xml') }.dig('data', 'clickhouse--users.xml')
    r32_pg_pvc = r32_hygiene.find { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'postgres-db' }
    r32_web_pdb = r32_hygiene.find { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'web' }.fetch('spec')
    r32_cap_pdb = r32_hygiene.find { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'capture' }.fetch('spec')
    raise "empty env must be omitted (not null) on migrate-cyclotron & ClickHouseCluster: cyc=#{r32_cyc['env'].inspect} ch=#{r32_ch.dig('spec', 'containerTemplate', 'env').inspect}" if r32_cyc.key?('env') || r32_ch.dig('spec', 'containerTemplate').key?('env')
    raise "whitespace-only existingSecret/existingStateSecret/existingClaim/size must fall back and trim cleanly" unless r32_hygiene.count { |d| d['kind'] == 'Secret' } == 2 &&
      r32_pg_pvc&.dig('spec', 'resources', 'requests', 'storage') == '20Gi' &&
      !find_dep(r32_hygiene, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'resources').key?('limits') &&
      r32_ch_users_xml.include?('<max_memory_usage>2576980378</max_memory_usage>') &&
      r32_ws_notes.include?('WARNING: Generated Secrets are enabled')
    raise "PDB strings must be trimmed while preserving integer 0: web=#{r32_web_pdb} cap=#{r32_cap_pdb}" unless r32_web_pdb['minAvailable'] == '50%' &&
      r32_web_pdb['unhealthyPodEvictionPolicy'] == 'AlwaysAllow' &&
      r32_cap_pdb['minAvailable'] == 0
    raise "Kafka maxUnavailable=0, ClickHouse/Keeper percentage PDBs, and trimmed external accessKey must render cleanly" unless r32_hygiene.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'template', 'podDisruptionBudget') == { 'maxUnavailable' => 0 } &&
      r32_ch.dig('spec', 'podDisruptionBudget') == { 'maxUnavailable' => '50%' } &&
      r32_hygiene.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'podDisruptionBudget') == { 'maxUnavailable' => '50%' } &&
      r32_large_pdb.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podDisruptionBudget') == { 'maxUnavailable' => 1 } &&
      env_value(container_env(find_dep(r32_large_pdb, 'web')), 'OBJECT_STORAGE_ACCESS_KEY_ID') == 'AKIA123'

    # Round-33 fixes: ClickHouse/Keeper PDB blank-string & trim parity, storage/etcd-defrag/kafka.rack/ingress/serviceAccountName trimming, HTTPRoute hostname dedupe, and empty Cruise Control config omission.
    r33_trim, r33_large_blank = parallel_map([
      -> {
        render({
          'clickhouse' => {
            'serviceAccountName' => '   ',
            'podDisruptionBudget' => { 'minAvailable' => ' 50% ', 'maxUnavailable' => '   ', 'policy' => ' Enabled ' },
            'storage' => { 'size' => ' 120Gi ', 'storageClass' => '   ' }
          },
          'keeper' => { 'podDisruptionBudget' => { 'minAvailable' => 0, 'maxUnavailable' => '' } },
          'kafka' => {
            'brokers' => {
              'replicas' => 2,
              'storage' => { 'size' => ' 60Gi ', 'storageClass' => '   ', 'extraVolumes' => [{ 'id' => 1, 'size' => ' 100Gi ', 'storageClass' => ' - ' }] }
            },
            'rack' => { 'topologyKey' => '   ' },
            'cruiseControl' => { 'enabled' => true }
          },
          'etcd' => { 'defrag' => { 'enabled' => true, 'schedule' => '   ', 'timeZone' => '   ' } },
          'ingress' => { 'enabled' => true, 'className' => '   ', 'tlsSecretName' => '   ' },
          'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => ['PostHog.Example.Test', 'posthog.example.test'] },
          'migration' => { 'serviceAccountName' => '   ' },
          'workloads' => { 'web' => { 'serviceAccountName' => '   ' }, 'capture' => { 'serviceAccountName' => nil } }
        })
      },
      -> {
        render_layers(
          YAML.safe_load_file(File.join(PosthogTestHelper::CHART, 'examples/values.large.yaml'), aliases: true).merge('workloads' => { 'web' => { 'serviceAccountName' => 'custom-web-sa' } }),
          {
            'clickhouse' => { 'podDisruptionBudget' => { 'minAvailable' => '', 'maxUnavailable' => 1 } },
            'workloads' => { 'web' => { 'serviceAccountName' => nil } },
            'kafka' => {
              'rack' => { 'topologyKey' => 'topology.kubernetes.io/zone' },
              'cruiseControl' => { 'config' => { 'sample.store.topic.replication.factor' => nil } }
            }
          }
        )
      }
    ], threads: 2, &:call)

    r33_ch = r33_trim.find { |d| d['kind'] == 'ClickHouseCluster' }
    r33_kp = r33_trim.find { |d| d['kind'] == 'KeeperCluster' }
    r33_kf = r33_trim.find { |d| d['kind'] == 'Kafka' }
    r33_brk_vols = r33_trim.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('spec', 'roles') == ['broker'] }.dig('spec', 'storage', 'volumes')
    r33_cj = r33_trim.find { |d| d['kind'] == 'CronJob' }.fetch('spec')
    r33_ing = r33_trim.find { |d| d['kind'] == 'Ingress' }.fetch('spec')
    r33_hr = r33_trim.find { |d| d['kind'] == 'HTTPRoute' }.fetch('spec')
    r33_rbs = r33_trim.select { |d| d['kind'] == 'RoleBinding' }.flat_map { |r| r['subjects'].map { |s| s['name'] } }
    r33_large_rbs = r33_large_blank.select { |d| d['kind'] == 'RoleBinding' }.flat_map { |r| r['subjects'].map { |s| s['name'] } }
    r33_mig_sa = r33_trim.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'serviceAccountName')
    raise "ClickHouse/Keeper PDB blank-string & trim parity failed: ch=#{r33_ch.dig('spec', 'podDisruptionBudget')} kp=#{r33_kp.dig('spec', 'podDisruptionBudget')}" unless r33_ch.dig('spec', 'podDisruptionBudget') == { 'minAvailable' => '50%', 'policy' => 'Enabled' } &&
      r33_kp.dig('spec', 'podDisruptionBudget') == { 'minAvailable' => 0 } &&
      r33_large_blank.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podDisruptionBudget') == { 'maxUnavailable' => 1 }
    raise "Storage size/storageClass trimming failed: ch=#{r33_ch.dig('spec', 'dataVolumeClaimSpec')} kf=#{r33_brk_vols}" unless r33_ch.dig('spec', 'dataVolumeClaimSpec', 'resources', 'requests', 'storage') == '120Gi' &&
      !r33_ch.dig('spec', 'dataVolumeClaimSpec').key?('storageClassName') &&
      r33_brk_vols[0]['size'] == '60Gi' && !r33_brk_vols[0].key?('class') &&
      r33_brk_vols[1]['size'] == '100Gi' && r33_brk_vols[1]['class'] == ''
    raise "Whitespace rack/defrag/ingress/serviceAccountName/HTTPRoute/CC checks failed" unless !r33_kf.dig('spec', 'kafka').key?('rack') &&
      r33_kf.dig('spec', 'cruiseControl', 'config')&.key?('hard.goals') &&
      !r33_large_blank.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'cruiseControl').key?('config') &&
      r33_cj['schedule'] == '0 3 * * 0' && !r33_cj.key?('timeZone') &&
      !r33_ing.key?('ingressClassName') && !r33_ing.key?('tls') &&
      r33_hr['hostnames'] == ['posthog.example.test'] &&
      !r33_ch.dig('spec', 'podTemplate').key?('serviceAccountName') &&
      r33_mig_sa == "#{default_release}-migration" &&
      find_dep(r33_trim, 'web').dig('spec', 'template', 'spec', 'serviceAccountName') == "#{default_release}-app-storage" &&
      (r33_rbs + r33_large_rbs).none? { |n| n.strip.empty? || n == '<nil>' || n == 'custom-web-sa' }

    # Round-37 fixes: blank seccompProfile.type pruning, whitespace optional-string trimming, and relaxed schema/guardrails.
    r37_docs = render({
      'clusterDomain' => 'cluster.local.',
      'priorityClassName' => '   ',
      'podSecurityContext' => { 'seccompProfile' => { 'type' => '   ' } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['{$TRUSTED_PROXIES}'], 'service' => { 'type' => '   ', 'ipFamilyPolicy' => '   ' } },
      'postgres' => { 'shmSizeLimit' => '   ' },
      'redis' => { 'maxmemoryPolicy' => '   ' },
      'temporal' => { 'defaultNamespaceRetention' => '   ' },
      'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['  http://etcd.internal:2379  '] } },
      'rustfs' => {
        'lifecycle' => { 'expirationDays' => { 'customBucket' => 30 } },
        'external' => { 'buckets' => { 'extraBucket' => 'my-extra' } }
      },
      'metrics' => { 'serviceMonitor' => { 'enabled' => true, 'interval' => '   ', 'scrapeTimeout' => '   ' } },
      'clickhouse' => {
        'nodeHostnameKey' => '   ',
        'topologyZoneKey' => '   ',
        'priorityClassName' => '   ',
        'settings' => { 'backgroundPoolSize' => nil, 'textLogLevel' => nil, 'extraConfig' => { 'prometheus' => true } }
      },
      'keeper' => { 'extraConfig' => { 'prometheus' => 'on' } },
      'kafka' => { 'exporter' => { 'enabled' => true, 'topicRegex' => '   ', 'groupRegex' => '   ' } },
      'workloads' => {
        'web' => {
          'podSecurityContext' => { 'seccompProfile' => { 'type' => '' } },
          'runtimeClassName' => '   ',
          'dnsPolicy' => '   ',
          'lifecycle' => { 'preStop' => { 'sleep' => {}, 'exec' => { 'command' => ['sleep', '10'] } } }
        },
        'capture' => { 'lifecycle' => { 'preStop' => { 'sleep' => {} } } },
        'browserless' => { 'shmSizeLimit' => '   ' },
        'caddy-proxy' => { 'tmpSizeLimit' => '   ' }
      }
    })
    r37_web_spec = find_dep(r37_docs, 'web').dig('spec', 'template', 'spec')
    r37_cap_c = find_dep(r37_docs, 'capture').dig('spec', 'template', 'spec', 'containers', 0)
    r37_pg_dshm = find_dep(r37_docs, 'postgres-db').dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }
    r37_rd_args = find_dep(r37_docs, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    r37_ch_cr = r37_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    r37_ch_pod = r37_ch_cr.dig('spec', 'podTemplate')
    r37_kf_exp = r37_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafkaExporter')
    r37_kafka_svc = r37_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'kafka' }
    r37_topo = JSON.parse(r37_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--topology.json'))
    r37_cymbal_url = env_value(container_env(find_dep(r37_docs, 'ingestion-error-tracking')), 'ERROR_TRACKING_CYMBAL_BASE_URL')
    r37_caddy = r37_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    raise 'Caddyfile :8081 missing remote_ip {$TRUSTED_PROXIES} in warehouse matchers' unless r37_caddy.include?("@warehouse-https {\n\t\tremote_ip {$TRUSTED_PROXIES}\n\t\theader_regexp X-Forwarded-Proto (?i)^\\s*https(?:\\s*,|\\s*$)") &&
      r37_caddy.include?("@warehouse-ui-https {\n\t\tremote_ip {$TRUSTED_PROXIES}\n\t\theader_regexp X-Forwarded-Proto (?i)^\\s*https(?:\\s*,|\\s*$)")
    r37_sm_ep = r37_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-web' }.dig('spec', 'endpoints', 0)
    raise "Round-37 seccomp/whitespace/lifecycle/prometheus checks failed: web_sc=#{r37_web_spec['securityContext']} web_lc=#{r37_web_spec.dig('containers', 0, 'lifecycle')} cap_lc=#{r37_cap_c['lifecycle']} ch_prom=#{r37_ch_cr.dig('spec', 'settings', 'extraConfig', 'prometheus')}" unless !(r37_web_spec['securityContext'] || {}).key?('seccompProfile') &&
      r37_web_spec.dig('containers', 0, 'lifecycle') == { 'preStop' => { 'exec' => { 'command' => ['sleep', '10'] } } } &&
      !r37_cap_c.key?('lifecycle') &&
      r37_ch_cr.dig('spec', 'settings', 'extraConfig', 'prometheus', 'port') == 9363 &&
      !r37_web_spec.key?('priorityClassName') && !r37_web_spec.key?('runtimeClassName') && !r37_web_spec.key?('dnsPolicy') &&
      r37_pg_dshm.dig('emptyDir', 'sizeLimit') == '512Mi' &&
      r37_rd_args.include?('volatile-lru') &&
      !find_dep(r37_docs, 'browserless').dig('spec', 'template', 'spec', 'volumes').to_a.any? { |v| v['name'] == 'dshm' } &&
      !find_dep(r37_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'volumes').to_a.any? { |v| v['name'] == 'tmp' } &&
      !r37_ch_pod.key?('nodeHostnameKey') && !r37_ch_pod.key?('topologyZoneKey') && !r37_ch_pod.key?('priorityClassName') &&
      r37_kf_exp['topicRegex'] == '.*' && r37_kf_exp['groupRegex'] == '.*' &&
      !r37_sm_ep.key?('interval') && !r37_sm_ep.key?('scrapeTimeout') &&
      r37_kafka_svc.dig('spec', 'externalName').end_with?('.svc.cluster.local') &&
      r37_ch_cr.dig('spec', 'clusterDomain') == 'cluster.local' &&
      r37_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'clusterDomain') == 'cluster.local' &&
      r37_topo['api_url'] == 'https://kubernetes.default.svc.cluster.local' &&
      r37_topo['hosts'].all? { |h| h.end_with?('.svc.cluster.local:8123') } &&
      r37_cymbal_url.end_with?('.svc.cluster.local:3302') &&
      env_value(container_env(find_dep(r37_docs, 'temporal')), 'DEFAULT_NAMESPACE_RETENTION') == '72h' &&
      env_value(container_env(find_dep(r37_docs, 'personhog-leader')), 'ETCD_ENDPOINTS') == 'http://etcd.internal:2379'

    # Round-38 fixes: external PG envFrom without existingSecret, lifecycle 2-file revert, USE_LOCAL_SETUP truthy/secretEnv,
    # ClickHouse S3 atomic credential scope, trimmed external buckets in allow_hosts, externalTrafficPolicy trim, and external DW note.
    r38_pg_envfrom, r38_dw_yes, r38_dw_secret, r38_ch_sts, r38_ch_irsa, r38_ext_trim, r38_dw_note = parallel_map([
      -> {
        render({
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal' } },
          'caddy-proxy' => { 'service' => { 'type' => 'LoadBalancer', 'externalTrafficPolicy' => ' Local ' } },
          'workloads' => {
            'web' => {
              'envFrom' => [{ 'secretRef' => { 'name' => 'pg-envfrom' } }],
              'lifecycle' => { 'preStop' => { 'exec' => nil } }
            }
          }
        }, fast_secrets: false)
      },
      -> { render({ 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'yes' } } }) },
      -> { render({ 'warehouse' => { 'secretEnv' => { 'USE_LOCAL_SETUP' => 'DW_LOCAL' } }, 'workloads' => { 'web' => { 'env' => { 'USE_LOCAL_SETUP' => '' } } } }) },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.example.test/',
              'AWS_ACCESS_KEY_ID' => 'sts-ak',
              'AWS_SECRET_ACCESS_KEY' => 'sts-sk',
              'AWS_SESSION_TOKEN' => 'sts-tok'
            }
          },
          'clickhouse' => {
            'env' => { 'AWS_ACCESS_KEY_ID' => 'ch-ak', 'AWS_SECRET_ACCESS_KEY' => 'ch-sk' }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.example.test/',
              'AWS_ACCESS_KEY_ID' => 'wh-ak',
              'AWS_SECRET_ACCESS_KEY' => 'wh-sk'
            }
          },
          'clickhouse' => {
            'env' => { 'AWS_ACCESS_KEY_ID' => '' },
            'settings' => { 's3UseEnvironmentCredentials' => true }
          }
        })
      },
      -> {
        render({
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'rustfs' => {
            'enabled' => false,
            'external' => {
              'endpoint' => 'https://s3.example.test',
              'useWorkloadIdentity' => true,
              'buckets' => { 'general' => ' my-bucket ', 'aiBlobs' => ' my-ai ', 'replay' => ' my-replay ' }
            }
          }
        })
      },
      -> {
        render_notes({
          'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false' } },
          'clickhouse' => { 'settings' => { 'remoteUrlAllowHosts' => ['^wh\\.s3\\.example\\.test$'] } }
        })
      }
    ], threads: 6, &:call)

    r38_rt_sec = r38_pg_envfrom.find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == 'arch-runtime' }.fetch('data')
    r38_web_env = container_env(find_dep(r38_pg_envfrom, 'web'))
    r38_temp_env = container_env(find_dep(r38_pg_envfrom, 'temporal'))
    r38_mig_inits = r38_pg_envfrom.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers')
    r38_cyc_init = r38_mig_inits.find { |c| c['name'] == 'migrate-cyclotron' }
    r38_bc_init = r38_mig_inits.find { |c| c['name'] == 'migrate-behavioral-cohorts' }
    r38_pp_init = r38_mig_inits.find { |c| c['name'] == 'postgres-patches' }
    raise "postgres.enabled=false without existingSecret must omit PG keys from generated Secret and container env (for envFrom): sec=#{r38_rt_sec.keys}" if %w[POSTGRES_PASSWORD DATABASE_URL CYCLOTRON_NODE_DATABASE_URL].any? { |k| r38_rt_sec.key?(k) } ||
      r38_web_env.any? { |e| %w[DATABASE_URL PGPASSWORD].include?(e['name']) } ||
      r38_temp_env.any? { |e| e['name'] == 'POSTGRES_PWD' } ||
      r38_cyc_init.key?('env') ||
      r38_bc_init.key?('env') ||
      r38_pp_init.fetch('env').any? { |e| e['name'] == 'DATABASE_URL' }
    raise 'lifecycle.preStop.exec: null 2-file revert must preserve default sleep:5 preStop' unless find_dep(r38_pg_envfrom, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'lifecycle') == { 'preStop' => { 'sleep' => { 'seconds' => 5 } } }
    raise 'externalTrafficPolicy string with spaces must pass schema and trim' unless r38_pg_envfrom.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'externalTrafficPolicy') == 'Local'

    r38_dw_yes_env = container_env(find_dep(r38_dw_yes, 'web'))
    raise 'USE_LOCAL_SETUP=yes must normalize to true and retain local DW vars + :8081' unless env_value(r38_dw_yes_env, 'USE_LOCAL_SETUP') == 'true' &&
      env_value(r38_dw_yes_env, 'DATAWAREHOUSE_BUCKET') == 'data-warehouse' &&
      r38_dw_yes.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }
    r38_dw_sec_web = container_env(find_dep(r38_dw_secret, 'web'))
    r38_dw_sec_cw = container_env(find_dep(r38_dw_secret, 'celery-worker'))
    raise 'empty USE_LOCAL_SETUP="" and secretEnv.USE_LOCAL_SETUP must not inject local DW vars or :8081' if env_value(r38_dw_sec_web, 'USE_LOCAL_SETUP') != 'false' ||
      r38_dw_sec_web.any? { |e| e['name'] == 'DATAWAREHOUSE_BUCKET' } ||
      r38_dw_sec_cw.any? { |e| e['name'] == 'DATAWAREHOUSE_BUCKET' } ||
      r38_dw_sec_cw.find { |e| e['name'] == 'USE_LOCAL_SETUP' }.dig('valueFrom', 'secretKeyRef', 'key') != 'DW_LOCAL' ||
      r38_dw_secret.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r38_sts_env = r38_ch_sts.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r38_sts_xml = r38_ch_sts.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'ClickHouse S3 credential override must not inherit warehouse AWS_SESSION_TOKEN' if r38_sts_env.any? { |e| %w[AWS_SESSION_TOKEN WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY].include?(e['name']) } ||
      r38_sts_xml.include?('session_token') ||
      env_value(r38_sts_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') != 'ch-ak'
    r38_irsa_env = r38_ch_irsa.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r38_irsa_xml = r38_ch_irsa.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'ClickHouse AWS_ACCESS_KEY_ID="" must switch atomically to IRSA without inheriting AWS_SECRET_ACCESS_KEY' if r38_irsa_env.any? { |e| %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY].include?(e['name']) } ||
      !r38_irsa_xml.include?('<use_environment_credentials>true</use_environment_credentials>') ||
      r38_irsa_xml.include?('<use_environment_credentials>false</use_environment_credentials>')
    r38_trim_xml = r38_ext_trim.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise 'external rustfs bucket names must be trimmed in ClickHouse <remote_url_allow_hosts>' unless r38_trim_xml.include?('^my-bucket\\.s3\\.example\\.test$') &&
      r38_trim_xml.include?('^my-ai\\.s3\\.example\\.test$') &&
      r38_trim_xml.include?('^my-replay\\.s3\\.example\\.test$')
    raise 'NOTES.txt must emit external DW hint when USE_LOCAL_SETUP=false without warehouse env/envFrom' unless r38_dw_note.include?('External Data Warehouse (USE_LOCAL_SETUP=false) is enabled without warehouse.env')

    # Round-39 fixes: ClickHouse merge-pool lower bound, image trimming/checks, padded external ports,
    # ClickHouse XML blank ratio/textLogLevel/allow_hosts nulls, strategy trim, nodePort vs allocateLoadBalancerNodePorts,
    # DW/AWS $ovUnsets, kafka.config minISR NOTES warning, Caddy default-placeholder CIDR, and rustfs=false Secret hygiene.
    r39_byo_ports, r39_dw_unsets, r39_ch_lb, r39_lb_np, r39_kf_notes = parallel_map([
      -> {
        render({
          'images' => {
            'capture' => { 'digest' => '   ' },
            'clickhouse' => { 'digest' => '   ' }
          },
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal', 'port' => ' 05432 ' } },
          'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.internal', 'port' => ' 06380 ', 'tls' => true, 'sslCertReqs' => '   ' } },
          'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.internal', 'port' => '   ' } },
          'temporal' => { 'enabled' => false, 'external' => { 'host' => 'temporal.internal', 'port' => ' 07244 ' } },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.ext', 'existingSecret' => 's3-ext', 'accessKey' => 'ak' } },
          'workloads' => { 'web' => { 'strategy' => { 'type' => '   ' } } }
        }, fast_secrets: false)
      },
      -> {
        render({
          'warehouse' => { 'env' => { 'AWS_REGION' => 'us-east-1' } },
          'workloads' => {
            'web' => {
              'env' => {
                'AWS_DEFAULT_REGION' => nil,
                'DATAWAREHOUSE_BUCKET' => nil,
                'DATAWAREHOUSE_LOCAL_ACCESS_KEY' => nil,
                'DATAWAREHOUSE_LOCAL_ACCESS_SECRET' => nil,
                'DATAWAREHOUSE_LOCAL_BUCKET_REGION' => nil
              }
            }
          }
        })
      },
      -> {
        render({
          'caddy-proxy' => {
            'trustedProxyCIDRs' => ['{$TRUSTED_PROXY_CIDRS:private_ranges}'],
            'service' => { 'type' => 'NodePort', 'nodePort' => '   ' }
          },
          'clickhouse' => {
            'settings' => {
              'backgroundPoolSize' => ' 04 ',
              'maxMemoryUsage' => '',
              'markCacheSize' => ' 268435456 ',
              'maxServerMemoryUsageToRamRatio' => '',
              'textLogLevel' => '   ',
              'remoteUrlAllowHosts' => [' ^a$ ', nil, '   ']
            }
          }
        })
      },
      -> {
        render({
          'caddy-proxy' => {
            'service' => { 'type' => 'LoadBalancer', 'nodePort' => '030080' }
          }
        })
      },
      -> {
        render_notes({
          'kafka' => {
            'brokers' => { 'replicas' => 3 },
            'replicationFactor' => 3,
            'minInSyncReplicas' => 1,
            'config' => { 'min.insync.replicas' => 3 }
          }
        })
      }
    ], threads: 5, &:call)

    r39_cap_img = find_dep(r39_byo_ports, 'capture').dig('spec', 'template', 'spec', 'containers', 0, 'image')
    r39_ch_img = r39_byo_ports.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'image')
    r39_web_env = container_env(find_dep(r39_byo_ports, 'web'))
    r39_plg_env = container_env(find_dep(r39_byo_ports, 'plugins'))
    r39_tp_mig_env = r39_byo_ports.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                  .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-postgres' }.fetch('env')
    r39_rt_sec = r39_byo_ports.find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == 'arch-runtime' }.fetch('data')
    raise "whitespace digest fallback / external ports / strategy / rustfs Secret failed" if r39_cap_img.include?('@') ||
      r39_ch_img['tag'].include?('@') ||
      !env_value(r39_web_env, 'REDIS_URL').include?(':6380/0?ssl_cert_reqs=required') ||
      env_value(r39_plg_env, 'CDP_VALKEY_PORT') != '6379' ||
      env_value(r39_tp_mig_env, 'PGPORT') != '5432' ||
      env_value(r39_web_env, 'TEMPORAL_PORT') != '7244' ||
      find_dep(r39_byo_ports, 'web').dig('spec', 'strategy', 'type') != 'RollingUpdate' ||
      r39_rt_sec.key?('OBJECT_STORAGE_SECRET_ACCESS_KEY')

    r39_dw_env_names = container_env(find_dep(r39_dw_unsets, 'web')).map { |e| e['name'] }
    %w[AWS_DEFAULT_REGION DATAWAREHOUSE_BUCKET DATAWAREHOUSE_LOCAL_ACCESS_KEY DATAWAREHOUSE_LOCAL_ACCESS_SECRET DATAWAREHOUSE_LOCAL_BUCKET_REGION].each do |k|
      raise "null override for #{k} was re-injected on web" if r39_dw_env_names.include?(k)
    end

    r39_ch_xml = r39_ch_lb.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r39_usr_xml = r39_ch_lb.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--users.xml')
    raise "ClickHouse server.xml edge cases failed: #{r39_ch_xml}" unless xml_text(r39_ch_xml, '//max_server_memory_usage_to_ram_ratio') == '0.8' &&
      xml_text(r39_ch_xml, '//text_log/level') == 'warning' &&
      xml_texts(r39_ch_xml, '//remote_url_allow_hosts/host_regexp') == ['^a$'] &&
      xml_text(r39_ch_xml, '//background_pool_size') == '4' &&
      xml_text(r39_ch_xml, '//merge_tree/number_of_free_entries_in_pool_to_lower_max_size_of_merge') == '7' &&
      xml_text(r39_ch_xml, '//mark_cache_size') == '268435456' &&
      xml_text(r39_usr_xml, '//profiles/default/max_memory_usage') == '5153960755' &&
      xml_text(ctx[:default_srv_xml_str], '//merge_tree/number_of_free_entries_in_pool_to_lower_max_size_of_merge') == '8'
    raise 'blank nodePort must be omitted' if r39_ch_lb.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports', 0).key?('nodePort')
    raise 'LoadBalancer explicit nodePort=30080 missing' unless r39_lb_np.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports', 0, 'nodePort') == 30080
    raise 'Caddyfile default placeholder CIDR missing' unless r39_ch_lb.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile').include?('{$TRUSTED_PROXY_CIDRS:private_ranges}')
    raise 'NOTES.txt missing min.insync.replicas == replicationFactor warning' unless r39_kf_notes.include?('minInSyncReplicas equals kafka.replicationFactor (3)')

    # PostHog E2E audit fixes: capture 10 MiB Kafka producer cap & AI_MAX_EVENT_BYTES, ingestion-error-tracking GeoIP, postgres-patches UID omission, and default resource headroom.
    %w[capture capture-ai replay-capture].each do |cap|
      cap_env = container_env(find_dep(default_docs, cap))
      raise "#{cap} must align producer limit (10485760) with Kafka broker and set AI_MAX_EVENT_BYTES=8388608" unless env_value(cap_env, 'KAFKA_INGESTION_PRODUCER_MESSAGE_MAX_BYTES') == '10485760' &&
        env_value(cap_env, 'AI_MAX_EVENT_BYTES') == '8388608'
    end

    et_pod = find_dep(default_docs, 'ingestion-error-tracking').dig('spec', 'template', 'spec')
    et_copy = Array(et_pod['initContainers']).find { |c| c['name'] == 'copy-image-assets' }
    et_geoip_mount = et_pod.dig('containers', 0, 'volumeMounts').find { |m| m['name'] == 'geoip' }
    raise 'ingestion-error-tracking must enable copy-image-assets and read-only /share geoip mount' unless et_copy &&
      et_geoip_mount == { 'name' => 'geoip', 'mountPath' => '/share', 'readOnly' => true }

    expected_resources = {
      'celery-beat' => { 'requests' => { 'cpu' => '100m', 'memory' => '1536Mi' }, 'limits' => { 'memory' => '3Gi' } },
      'web' => { 'requests' => { 'cpu' => '500m', 'memory' => '4Gi' }, 'limits' => { 'memory' => '8Gi' } },
      'celery-worker' => { 'requests' => { 'cpu' => '500m', 'memory' => '3Gi' }, 'limits' => { 'memory' => '6Gi' } },
      'warehouse-load-worker' => { 'requests' => { 'cpu' => '500m', 'memory' => '2Gi' }, 'limits' => { 'memory' => '6Gi' } }
    }
    expected_resources.each do |comp, expect_res|
      actual_res = find_dep(default_docs, comp).dig('spec', 'template', 'spec', 'containers', 0, 'resources')
      raise "#{comp} default resources mismatch: #{actual_res}" unless actual_res == expect_res
    end

    default_keeper = default_docs.find { |d| d['kind'] == 'KeeperCluster' }
    default_kafka = default_docs.find { |d| d['kind'] == 'Kafka' }
    default_ctrl_pool = default_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-controller' }
    default_broker_pool = default_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
    raise 'keeper default resources mismatch' unless default_keeper.dig('spec', 'containerTemplate', 'resources') == { 'requests' => { 'cpu' => '100m', 'memory' => '512Mi' }, 'limits' => { 'memory' => '1536Mi' } }
    raise 'kafka controllers default resources mismatch' unless default_ctrl_pool.dig('spec', 'resources') == { 'requests' => { 'cpu' => '100m', 'memory' => '768Mi' }, 'limits' => { 'memory' => '1536Mi' } }
    raise 'kafka brokers default resources mismatch' unless default_broker_pool.dig('spec', 'resources') == { 'requests' => { 'cpu' => '500m', 'memory' => '2Gi' }, 'limits' => { 'memory' => '4Gi' } }
    raise 'kafka topicOperator default resources mismatch' unless default_kafka.dig('spec', 'entityOperator', 'topicOperator', 'resources') == { 'requests' => { 'cpu' => '50m', 'memory' => '256Mi' }, 'limits' => { 'memory' => '512Mi' } }

    omit_uid_mig_job = render({ 'security' => { 'omitFixedUidGid' => true } }).find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    omit_ev_def_sc = omit_uid_mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'postgres-patches' }.dig('securityContext') || {}
    raise "omitFixedUidGid=true must omit fixed runAsUser/runAsGroup on postgres-patches: #{omit_ev_def_sc}" if omit_ev_def_sc.key?('runAsUser') || omit_ev_def_sc.key?('runAsGroup')

    # Round-40 fixes: OIDC_RSA_PRIVATE_KEY on migration profile (for initial OAuth seeding), consistent OPT_OUT_CAPTURE='true' across all Django profiles/Jobs (with null-unset), RustFS stdout logging (RUSTFS_OBS_LOG_DIRECTORY=''), and 2-file / non-map affinity guards restoring podAntiAffinity.
    r40_mig_pg_env = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.fetch('env')
    r40_ts_env = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec', 'containers', 0, 'env')
    raise 'migrate-postgres must receive OIDC_RSA_PRIVATE_KEY via secretKeyRef' unless r40_mig_pg_env.any? { |e| e['name'] == 'OIDC_RSA_PRIVATE_KEY' && e.dig('valueFrom', 'secretKeyRef', 'key') == 'OIDC_RSA_PRIVATE_KEY' }
    raise 'temporal-schedules must NOT receive OIDC_RSA_PRIVATE_KEY' if r40_ts_env.any? { |e| e['name'] == 'OIDC_RSA_PRIVATE_KEY' }
    %w[celery-worker celery-beat temporal-django-worker temporal-worker-llma-evals warehouse-load-worker].each do |w|
      raise "#{w} must NOT receive OIDC_RSA_PRIVATE_KEY" if container_env(find_dep(default_docs, w)).any? { |e| e['name'] == 'OIDC_RSA_PRIVATE_KEY' }
    end
    %w[web celery-worker celery-beat temporal-django-worker temporal-worker-llma-evals warehouse-load-worker].each do |w|
      raise "#{w} must set OPT_OUT_CAPTURE=true" unless env_value(container_env(find_dep(default_docs, w)), 'OPT_OUT_CAPTURE') == 'true'
    end
    raise "migrate-postgres and temporal-schedules must set OPT_OUT_CAPTURE=true" unless env_value(r40_mig_pg_env, 'OPT_OUT_CAPTURE') == 'true' && env_value(r40_ts_env, 'OPT_OUT_CAPTURE') == 'true'
    raise 'rustfs-storage must set RUSTFS_OBS_LOG_DIRECTORY="" for stdout logging' unless env_value(container_env(find_dep(default_docs, 'rustfs-storage')), 'RUSTFS_OBS_LOG_DIRECTORY') == ''

    r40_opt_unset, r40_aff_revert, r40_aff_clear, r40_aff_nonmap = parallel_map([
      -> { render({ 'workloads' => { 'web' => { 'env' => { 'OPT_OUT_CAPTURE' => nil } } } }) },
      -> {
        render_layers(
          {
            'workloads' => {
              'web' => { 'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => [{ 'matchExpressions' => [{ 'key' => 'pool', 'operator' => 'In', 'values' => ['app'] }] }] } } } }
            },
            'kafka' => {
              'brokers' => { 'affinity' => { 'nodeAffinity' => { 'requiredDuringSchedulingIgnoredDuringExecution' => { 'nodeSelectorTerms' => [{ 'matchExpressions' => [{ 'key' => 'pool', 'operator' => 'In', 'values' => ['kafka'] }] }] } } } }
            }
          },
          {
            'workloads' => { 'web' => { 'affinity' => { 'nodeAffinity' => nil } } },
            'kafka' => { 'brokers' => { 'affinity' => { 'nodeAffinity' => nil } } }
          }
        )
      },
      -> {
        render_layers(
          { 'workloads' => { 'web' => { 'replicas' => 2 } } },
          {
            'workloads' => { 'web' => { 'affinity' => {} } },
            'kafka' => { 'brokers' => { 'affinity' => {} } }
          }
        )
      },
      -> {
        render({
          'workloads' => {
            'web' => { 'affinity' => 'bogus' },
            'capture' => { 'affinity' => false }
          },
          'kafka' => {
            'brokers' => { 'affinity' => 'bogus' },
            'controllers' => { 'affinity' => [] }
          }
        })
      }
    ], threads: 4, &:call)

    raise 'OPT_OUT_CAPTURE: null must unset OPT_OUT_CAPTURE on web' if container_env(find_dep(r40_opt_unset, 'web')).any? { |e| e['name'] == 'OPT_OUT_CAPTURE' }
    r40_rev_web_aff = find_dep(r40_aff_revert, 'web').dig('spec', 'template', 'spec', 'affinity')
    r40_rev_brk_aff = r40_aff_revert.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'affinity')
    raise "2-file affinity null-leaf revert must restore default podAntiAffinity: web=#{r40_rev_web_aff} brk=#{r40_rev_brk_aff}" unless r40_rev_web_aff&.key?('podAntiAffinity') &&
      r40_rev_brk_aff&.key?('podAntiAffinity') &&
      r40_rev_brk_aff.dig('nodeAffinity', 'requiredDuringSchedulingIgnoredDuringExecution', 'nodeSelectorTerms') == [{ 'matchExpressions' => [{ 'key' => 'kubernetes.io/os', 'operator' => 'In', 'values' => ['linux'] }] }]
    r40_clr_web_aff = find_dep(r40_aff_clear, 'web').dig('spec', 'template', 'spec', 'affinity')
    r40_clr_brk_aff = r40_aff_clear.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'affinity')
    raise "explicit affinity: {} overlay must clear podAntiAffinity: web=#{r40_clr_web_aff} brk=#{r40_clr_brk_aff}" unless r40_clr_web_aff.nil? &&
      r40_clr_brk_aff&.key?('nodeAffinity') && !r40_clr_brk_aff.key?('podAntiAffinity')
    r40_nm_web_aff = find_dep(r40_aff_nonmap, 'web').dig('spec', 'template', 'spec', 'affinity')
    r40_nm_cap_aff = find_dep(r40_aff_nonmap, 'capture').dig('spec', 'template', 'spec', 'affinity')
    r40_nm_brk_aff = r40_aff_nonmap.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'affinity')
    r40_nm_ctl_aff = r40_aff_nonmap.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-controller' }.dig('spec', 'template', 'pod', 'affinity')
    raise "non-map affinity values must fall back cleanly to default podAntiAffinity: web=#{r40_nm_web_aff} cap=#{r40_nm_cap_aff} brk=#{r40_nm_brk_aff} ctl=#{r40_nm_ctl_aff}" unless r40_nm_web_aff&.key?('podAntiAffinity') &&
      r40_nm_cap_aff&.key?('podAntiAffinity') &&
      r40_nm_brk_aff&.key?('podAntiAffinity') &&
      r40_nm_ctl_aff&.key?('podAntiAffinity')

    # Round-41 fixes: Caddy RustFS presigned POST routing (/posthog & /posthog/), KafkaNodePool securityContext: {}
    # when fsGroup:null/omitFixedUidGid:true accompanies seccompProfile:null, and NOTES.txt feature-flags envFrom.
    default_cf = ctx[:caddyfile]
    raise 'Caddyfile must proxy POST multipart/form-data to /posthog and /posthog/ on bundled RustFS while blocking GET /posthog/' unless default_cf.include?("@rustfs-presigned-post {\n\t\tmethod POST\n\t\tpath /posthog /posthog/\n\t\theader_regexp Content-Type (?i)^multipart/form-data(?:\\s*;|$)\n\t}") &&
      default_cf.include?("\timport posthog_proxy @rustfs-presigned-post rustfs-storage:19000\n") &&
      default_cf.include?('not path /data-warehouse/ /posthog/ /ai-blobs/')
    ext_cf = r38_ext_trim.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    raise 'Caddyfile must omit RustFS presigned POST matcher when rustfs.enabled=false' if ext_cf.include?('@rustfs-presigned-post') ||
      ext_cf.include?('rustfs-storage:19000')

    r41_fsg_null, r41_omit_ids, r41_ff_envfrom_notes, r41_ff_warn_notes = parallel_map([
      -> { render({ 'podSecurityContext' => { 'seccompProfile' => nil, 'fsGroup' => nil } }) },
      -> { render({ 'security' => { 'omitFixedUidGid' => true }, 'podSecurityContext' => { 'seccompProfile' => nil } }) },
      -> {
        render_notes({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'redis' => { 'enabled' => false, 'external' => { 'host' => 'ext-r.internal', 'tls' => true, 'urlSecretKey' => 'R_URL' } },
          'valkey' => { 'enabled' => false, 'external' => { 'host' => 'ext-v.internal', 'tls' => true, 'passwordSecretKey' => 'V_PW' } },
          'workloads' => { 'feature-flags' => { 'envFrom' => [{ 'configMapRef' => { 'name' => 'ff-cookieless-env' } }] } }
        })
      },
      -> {
        render_notes({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'redis' => { 'enabled' => false, 'external' => { 'host' => 'ext-r.internal', 'tls' => true, 'urlSecretKey' => 'R_URL' } },
          'valkey' => { 'enabled' => false, 'external' => { 'host' => 'ext-v.internal', 'tls' => true, 'passwordSecretKey' => 'V_PW' } }
        })
      }
    ], threads: 4, &:call)

    [
      ['fsGroup=null + seccompProfile=null', r41_fsg_null],
      ['omitFixedUidGid=true + seccompProfile=null', r41_omit_ids]
    ].each do |label, docs|
      %w[kafka-controller kafka-broker].each do |pool|
        pod_tpl = docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == pool }.dig('spec', 'template', 'pod')
        raise "#{label} #{pool} must emit explicit empty securityContext: #{pod_tpl}" unless pod_tpl.key?('securityContext') && pod_tpl['securityContext'] == {}
      end
      eo_pod = docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'entityOperator', 'template', 'pod') || {}
      raise "#{label} stateless entityOperator must omit empty securityContext: #{eo_pod}" if eo_pod.key?('securityContext')
    end

    raise "feature-flags envFrom must suppress NOTES cookieless warning:\n#{r41_ff_envfrom_notes}" if r41_ff_envfrom_notes.include?('feature-flags eagerly dials')
    raise "NOTES cookieless warning must mention secretEnv/envFrom:\n#{r41_ff_warn_notes}" unless r41_ff_warn_notes.include?('WARNING: feature-flags eagerly dials') &&
      r41_ff_warn_notes.include?('(or secretEnv/envFrom)')

    # Parallel negative validation checks (essential guards only).
    assert_errors([
      { values: { 'image' => { 'repository' => nil } }, error: 'requires a non-empty repository' },
      { values: { 'image' => { 'tag' => '   ', 'digest' => '' } }, error: 'Set a tag or digest for image posthog' },
      { values: { 'images' => { 'clickhouse' => { 'repository' => nil } } }, error: 'Operator image configuration requires a non-empty repository' },
      { values: { 'images' => { 'clickhouse' => { 'tag' => '   ', 'digest' => '   ' } } }, error: 'Set a tag or digest for image ghcr.io/posthog/clickhouse-posthog' },
      { values: { 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal', 'databaseUrlSecretKey' => 'DB_URI' } } }, error: 'postgres.external.databaseUrlSecretKey requires auth.existingSecret or postgres.external.existingSecret' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true } } } }, error: 'workloads.web.autoscaling.maxReplicas is required' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.internal', 'useWorkloadIdentity' => true } }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'yes' } } }, error: 'requires DATAWAREHOUSE_BUCKET, DATAWAREHOUSE_BUCKET_DOMAIN, BUCKET_URL, and BUCKET_PATH' },
      { values: { 'kafka' => { 'brokers' => { 'storage' => { 'size' => '   ' } } } }, error: 'Kafka storage PVC size must be a non-empty Kubernetes quantity' },
      { values: { 'kafka' => { 'brokers' => { 'storage' => { 'extraVolumes' => [{ 'size' => '50Gi' }] } } } }, error: 'extraVolumes entries require a positive integer id' },
      { values: { 'kafka' => { 'config' => { 'min.insync.replicas' => 2 } } }, error: 'kafka.minInSyncReplicas cannot exceed kafka.replicationFactor' },
      { values: { 'kafka' => { 'replicationFactor' => 1, 'minInSyncReplicas' => 2, 'config' => { 'min.insync.replicas' => 1 } } }, error: 'kafka.minInSyncReplicas cannot exceed kafka.replicationFactor' },
      { values: { 'metrics' => { 'exporters' => { 'enabled' => true } }, 'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 'bad' } } } } }, error: 'port must be an integer 0..65535' },
      { values: { 'metrics' => { 'exporters' => { 'enabled' => true } }, 'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => '999999999999999999999' } } } }, error: 'port must be an integer 0..65535' },
      { values: { 'siteUrl' => 'https://:8443' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://user:pass@example.com' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://example.com?' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => '://bad' }, error: 'siteUrl is required' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://:2379'] } } }, error: 'etcd.external.endpoints entries must be valid http:// URLs' },
      { values: { 'features' => { 'dataWarehouse' => { 'enabled' => false } }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://:9000', 'useWorkloadIdentity' => true } } }, error: 'rustfs.external.endpoint to be a valid http(s):// URL' },
      { values: { 'clusterDomain' => nil }, error: "missing property 'clusterDomain'" },
      { values: { 'postgres' => { 'enabled' => nil } }, error: "missing property 'enabled'" },
      { values: { 'persistence' => { 'postgres' => { 'size' => '50Gi' } } }, error: 'Unknown persistence.postgres' },
      { values: { 'persistence' => { 'postgres-db' => nil } }, error: 'persistence.postgres-db is required' },
      { values: { 'persistence' => { 'postgres-db' => { 'size' => nil } } }, error: 'persistence.postgres-db.size is required' },
      { values: { 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'warehouseHttpRedirect' => { 'enabled' => true } } }, error: 'warehouseHttpRedirect.parentRefs' },
      { values: { 'workloads' => { 'web' => { 'env' => { 'CYC_A' => '$(CYC_B)', 'CYC_B' => '$(CYC_A)' } } } }, error: 'Cyclic environment reference' },
      { values: { 'workloads' => { 'bogus-svc' => { 'replicas' => 1 } } }, error: 'Unknown workload' },
      { values: { 'clickhouse' => { 'resources' => { 'limits' => { 'memory' => '++2Gi' } } } }, error: 'Unsupported ClickHouse memory quantity' },
      { values: {}, release: 'a' * 31, namespace: 'n' * 20, error: 'PVC name must fit in 63 characters' },
      { values: { 'gitops' => { 'requireExternalSecrets' => true }, 'auth' => { 'existingSecret' => '   ' }, 'clickhouse' => { 'existingStateSecret' => '   ' } }, error: 'gitops.requireExternalSecrets=true requires both' },
      { values: { 'persistence' => { 'postgres-db' => { 'size' => '   ' } } }, error: 'persistence.postgres-db.size is required' },
      { values: { 'rustfs' => { 'accessKey' => '   ' } }, error: 'rustfs.accessKey must be at least 3 characters' },
      { values: { 'clickhouse' => { 'storage' => { 'size' => '   ' } } }, error: 'Storage PVC size must be a non-empty Kubernetes quantity' },
      { values: { 'keeper' => { 'storage' => { 'size' => '   ' } } }, error: 'Storage PVC size must be a non-empty Kubernetes quantity' }
    ], threads: 4)
  end
end
