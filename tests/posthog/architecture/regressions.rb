# Domain 4a: Edge-case, guardrail-relaxation, and Round 13–21 regressions.
require 'json'

module ArchitectureRegressions
  def self.run(ctx)
    default_docs = ctx[:default_docs]
    caddyfile = ctx[:caddyfile]
    ch_probe_cmd = ctx[:ch_probe_cmd]
    billing_grants = ctx[:billing_grants]
    signals_grants = ctx[:signals_grants]
    ext_docs = ctx[:ext_docs]

    # Round-13 bug fixes: HPA minReplicas=0 (with non-Resource External metric), ClickHouse/Keeper prometheus null/port=0/invalid, case-insensitive postgres.config, PDB dual-field guard + string quoting, schema null unsets, disabled data-service guard.
    ext_hpa_metric = [{ 'type' => 'External', 'external' => { 'metric' => { 'name' => 'queue_depth' }, 'target' => { 'type' => 'AverageValue', 'averageValue' => '5' } } }]
    min0_docs = render({ 'workloads' => { 'web' => { 'replicas' => 2, 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 1, 'metrics' => ext_hpa_metric } } } })
    raise 'HPA minReplicas=0 must not fall back to replicas=2 or create PDB' unless min0_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' }.dig('spec', 'minReplicas') == 0 &&
      !min0_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }

    prom_off_docs = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 0 } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => nil } }
    })
    raise 'keeper prometheus=null and ch prometheus.port=0 must omit metrics Service/ports/ServiceMonitors and CH <prometheus>' if prom_off_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' } ||
      prom_off_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').any? { |p| p['name'] == 'metrics' } ||
      prom_off_docs.any? { |d| d['kind'] == 'ServiceMonitor' && %w[arch-clickhouse arch-clickhouse-keeper].include?(d.dig('metadata', 'name')) } ||
      prom_off_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<prometheus>')
    prom_null_fields = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => nil, 'endpoint' => nil } } }
    })
    kp_prom_cfg = prom_null_fields.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus')
    raise "keeper prometheus port/endpoint=null must retain defaults 9363 /metrics: #{kp_prom_cfg}" unless kp_prom_cfg['port'] == 9363 && kp_prom_cfg['endpoint'] == '/metrics'

    pg_case_args = find_dep(render({ 'postgres' => { 'config' => { 'MAX_CONNECTIONS' => 500, 'Shared_Buffers' => '768MB' } } }), 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "uppercase postgres.config MAX_CONNECTIONS/Shared_Buffers must normalize and override defaults: #{pg_case_args}" unless pg_case_args.include?('max_connections=500') && pg_case_args.count { |a| a.start_with?('max_connections=') } == 1 && pg_case_args.include?('shared_buffers=768MB') && pg_case_args.count { |a| a.start_with?('shared_buffers=') } == 1

    quote_docs = render({
      'caddy-proxy' => { 'service' => { 'type' => 'LoadBalancer', 'externalTrafficPolicy' => 'Local' } },
      'workloads' => {
        'web' => { 'replicas' => 2, 'tolerations' => nil, 'podDisruptionBudget' => { 'unhealthyPodEvictionPolicy' => 'true' } },
        'postgres-db' => { 'podDisruptionBudget' => { 'enabled' => false } }
      },
      'kafka' => { 'topicConfig' => { 'retention.ms' => '86400000' }, 'topicConfigs' => { 'clickhouse_events_json' => { 'retention.ms' => nil } } }
    })
    raise 'unhealthyPodEvictionPolicy must stay quoted String' unless quote_docs.find { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }.dig('spec', 'unhealthyPodEvictionPolicy') == 'true'
    raise 'kafka.topicConfigs null must unset inherited topicConfig key' if (quote_docs.find { |d| d['kind'] == 'KafkaTopic' && d.dig('metadata', 'name') == 'clickhouse-events-json' }.dig('spec', 'config') || {}).key?('retention.ms')
    render({ 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.int' } }, 'workloads' => { 'postgres-db' => { 'podDisruptionBudget' => { 'maxUnavailable' => 1 } } } })

    # Round-14 fixes: Caddyfile secondary IP header stripping, personhog-leader strategy.type=null stays Recreate,
    # ClickHouse/Keeper prometheus.port=0 & endpoint="" normalization, ClickHouse readinessProbe async_load_databases guard,
    # DATAWAREHOUSE_BUCKET_DOMAIN uppercase/whitespace normalization, and expanded billing/signals system.* revokes.
    %w[Client-IP X-Client-IP X-Cluster-Client-IP X-Forwarded Forwarded-For Fastly-Client-IP X-Original-Forwarded-For].each do |hdr|
      raise "Caddyfile (posthog_client_ip) must strip #{hdr}" unless caddyfile.include?("header_up -#{hdr}")
    end

    phl_null_strat = find_dep(render({ 'workloads' => { 'personhog-leader' => { 'strategy' => { 'type' => nil } } } }), 'personhog-leader')
    raise "personhog-leader strategy.type=null must stay Recreate, got #{phl_null_strat.dig('spec', 'strategy')}" unless phl_null_strat.dig('spec', 'strategy') == { 'type' => 'Recreate' }

    prom0_both = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 0 } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 0 } } }
    })
    raise 'prometheus.port=0 must omit prometheus from ClickHouseCluster and KeeperCluster extraConfig (no ephemeral port 0 bind)' if prom0_both.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig')&.key?('prometheus') ||
      prom0_both.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig')&.key?('prometheus')

    prom_empty_ep = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'endpoint' => '' } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'endpoint' => '' } } }
    })
    raise 'empty prometheus.endpoint must resolve to /metrics on ClickHouse and Keeper' unless prom_empty_ep.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'endpoint') == '/metrics' &&
      prom_empty_ep.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'endpoint') == '/metrics'

    raise 'ClickHouse readinessProbe must guard against system.asynchronous_loader pending DB loads' unless ch_probe_cmd.include?('system.asynchronous_loader')

    wh_upper_xml = render({
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false', 'DATAWAREHOUSE_BUCKET' => 'b', 'DATAWAREHOUSE_BUCKET_DOMAIN' => ' HTTPS://WH.S3.amazonaws.com/prefix?x=1', 'BUCKET_URL' => 's3://b/p', 'BUCKET_PATH' => 'p' } }
    }).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "DATAWAREHOUSE_BUCKET_DOMAIN uppercase/whitespace normalization failed: #{wh_upper_xml}" unless wh_upper_xml.include?('^wh\\.s3\\.amazonaws\\.com$') && !wh_upper_xml.include?('^https$')

    %w[opentelemetry_span_log mutations distributed_ddl_queue zookeeper users grants named_collections].each do |tbl|
      raise "billing missing REVOKE SELECT ON system.#{tbl}" unless billing_grants.include?("REVOKE SELECT ON system.#{tbl}")
      raise "signals missing REVOKE SELECT ON system.#{tbl}" unless signals_grants.include?("REVOKE SELECT ON system.#{tbl}")
    end

    # Round-15 fixes: USE_LOCAL_SETUP normalization, CRD null-map stripping, prometheusConfig port/endpoint normalization,
    # case-insensitive/anchored S3 URLs, IPv4-mapped IPv6 CIDR, and empty strategy.type default.
    wh_false_docs = render({
      'warehouse' => {
        'env' => {
          'USE_LOCAL_SETUP' => 'False',
          'DATAWAREHOUSE_BUCKET' => 'wh-b',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'wh-b.s3.us-east-1.amazonaws.com',
          'BUCKET_URL' => 's3://wh-b/dlt',
          'BUCKET_PATH' => 'dlt'
        }
      }
    })
    wh_false_cm = wh_false_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    raise 'USE_LOCAL_SETUP="False" must disable Caddy :8081, normalize web env to "false", and include DATAWAREHOUSE_BUCKET_DOMAIN in ClickHouse allowlist' unless !wh_false_cm['Caddyfile'].include?(':8081') &&
      wh_false_cm['clickhouse--server.xml'].include?('^wh-b\\.s3\\.us-east-1\\.amazonaws\\.com$') &&
      env_value(container_env(find_dep(wh_false_docs, 'web')), 'USE_LOCAL_SETUP') == 'false'

    crd_null_docs = render({
      'clickhouse' => {
        'podDisruptionBudget' => { 'minAvailable' => nil },
        'settings' => { 'extraUsersConfig' => { 'profiles' => { 'default' => { 'max_execution_time' => nil } } } }
      },
      'keeper' => { 'podDisruptionBudget' => { 'minAvailable' => nil } },
      'kafka' => {
        'podDisruptionBudget' => { 'maxUnavailable' => nil },
        'brokers' => { 'replicas' => 2, 'jvmOptions' => { '-Xms' => nil, '-Xmx' => '2g' } },
        'cruiseControl' => { 'enabled' => true, 'brokerCapacity' => { 'cpu' => nil, 'inboundNetwork' => '100MiB/s' } }
      },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['::ffff:10.0.0.0/104'] },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'timeouts' => { 'request' => nil, 'backendRequest' => '30s' } }
    })
    raise 'ClickHouseCluster must omit null podDisruptionBudget and strip null extraUsersConfig keys' if crd_null_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec').key?('podDisruptionBudget') ||
      crd_null_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraUsersConfig', 'profiles', 'default')&.key?('max_execution_time')
    raise 'KeeperCluster must omit null podDisruptionBudget' if crd_null_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec').key?('podDisruptionBudget')
    raise 'Kafka must omit null podDisruptionBudget and strip null brokerCapacity/jvmOptions keys' if crd_null_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka').key?('template') ||
      crd_null_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'cruiseControl', 'brokerCapacity').key?('cpu') ||
      crd_null_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'jvmOptions').key?('-Xms')
    raise 'HTTPRoute must strip null timeout keys' if crd_null_docs.find { |d| d['kind'] == 'HTTPRoute' }.dig('spec', 'rules', 1, 'timeouts').key?('request')

    prom_norm_docs = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => ' 9364 ', 'endpoint' => '   ' } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => '09365', 'endpoint' => ' /kp-m ' } } }
    })
    raise 'prometheusConfig must normalize string port and trimmed endpoint in ClickHouse/Keeper CRs' unless prom_norm_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus') == { 'asynchronous_metrics' => true, 'endpoint' => '/metrics', 'events' => true, 'metrics' => true, 'port' => 9364 } &&
      prom_norm_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'port') == 9365 &&
      prom_norm_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'endpoint') == '/kp-m' &&
      prom_norm_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-clickhouse' }.dig('spec', 'endpoints', 0, 'path') == '/metrics' &&
      prom_norm_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-clickhouse-keeper' }.dig('spec', 'endpoints', 0, 'path') == '/kp-m'

    render({ 'features' => { 'dataWarehouse' => { 'enabled' => false } }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'HTTPS://S3.US-EAST-1.AMAZONAWS.COM/', 'useWorkloadIdentity' => true } } })
    render({ 'warehouse' => { 'env' => { 'AWS_REGION' => 'us-east-1', 'AWS_ACCESS_KEY_ID' => 'ak', 'AWS_SECRET_ACCESS_KEY' => 'sk', 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'HTTPS://wh.s3.us-east-1.amazonaws.com/' } } })
    raise 'empty web strategy.type must default to RollingUpdate' unless find_dep(render({ 'workloads' => { 'web' => { 'strategy' => { 'type' => '' } } } }), 'web').dig('spec', 'strategy', 'type') == 'RollingUpdate'

    # Round-16 fixes: kafka.entityOperator/topicOperator.resources null -> {}, null autoscaling/PDB/strategy, IPv6 etcd/temporal, kafka.config null-unset + replica.fetch.max.bytes auto-alignment.
    eo_res_null = render({ 'kafka' => { 'entityOperator' => { 'topicOperator' => { 'resources' => nil } } } })
    raise 'topicOperator.resources: nil must render topicOperator: {}' unless eo_res_null.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'entityOperator', 'topicOperator') == {}
    render({ 'workloads' => { 'postgres-db' => { 'autoscaling' => nil, 'podDisruptionBudget' => nil, 'strategy' => nil }, 'web' => { 'autoscaling' => nil, 'podDisruptionBudget' => nil, 'strategy' => nil } } })
    render({ 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://[2001:db8::1]:2379'] } } })
    render({ 'temporal' => { 'enabled' => false, 'external' => { 'host' => '[2001:db8::1]' } } })

    kf_cfg_docs = render({
      'kafka' => {
        'brokers' => { 'replicas' => 2 },
        'config' => { 'log.retention.ms' => nil, 'message.max.bytes' => 20_971_520 },
        'cruiseControl' => { 'enabled' => true, 'config' => { 'hard.goals' => nil } }
      }
    })
    kf_cfg_cr = kf_cfg_docs.find { |d| d['kind'] == 'Kafka' }
    raise 'kafka.config null must unset log.retention.ms and raise replica.fetch.max.bytes to match message.max.bytes' if kf_cfg_cr.dig('spec', 'kafka', 'config').key?('log.retention.ms') ||
      kf_cfg_cr.dig('spec', 'kafka', 'config', 'replica.fetch.max.bytes') != 20_971_520 ||
      kf_cfg_cr.dig('spec', 'cruiseControl', 'config').key?('hard.goals')
    kf_explicit_fetch = render({ 'kafka' => { 'config' => { 'message.max.bytes' => 20_971_520, 'replica.fetch.max.bytes' => 33_554_432 } } })
    raise 'explicit replica.fetch.max.bytes must be preserved' unless kf_explicit_fetch.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'replica.fetch.max.bytes') == 33_554_432

    # Round-17 fixes: mountedAssets chart-volume check, NodePort/LoadBalancer valid combinations, clusterDomain, decimal leading-zero kafka message.max.bytes.
    redis_custom_assets = render({
      'workloads' => {
        'redis' => {
          'extraVolumes' => [{ 'name' => 'assets', 'configMap' => { 'name' => 'my-cm' } }],
          'extraVolumeMounts' => [{ 'name' => 'assets', 'mountPath' => '/etc/ssl/ca.crt', 'subPath' => 'ca.crt' }]
        }
      }
    })
    raise 'redis custom extraVolume named assets with subPath must render cleanly' unless find_dep(redis_custom_assets, 'redis')
    redis_caddy_docs_a = render({
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] },
      'workloads' => {
        'redis' => {
          'extraVolumes' => [{ 'name' => 'assets', 'configMap' => { 'name' => 'my-cm' } }],
          'extraVolumeMounts' => [{ 'name' => 'assets', 'mountPath' => '/etc/custom/Caddyfile', 'subPath' => 'Caddyfile' }]
        }
      }
    })
    redis_caddy_docs_b = render({
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['172.16.0.0/12'] },
      'workloads' => {
        'redis' => {
          'extraVolumes' => [{ 'name' => 'assets', 'configMap' => { 'name' => 'my-cm' } }],
          'extraVolumeMounts' => [{ 'name' => 'assets', 'mountPath' => '/etc/custom/Caddyfile', 'subPath' => 'Caddyfile' }]
        }
      }
    })
    redis_caddy_a = find_dep(redis_caddy_docs_a, 'redis').dig('spec', 'template', 'metadata', 'annotations', 'checksum/config')
    redis_caddy_b = find_dep(redis_caddy_docs_b, 'redis').dig('spec', 'template', 'metadata', 'annotations', 'checksum/config')
    caddy_chk_a = find_dep(redis_caddy_docs_a, 'caddy-proxy').dig('spec', 'template', 'metadata', 'annotations', 'checksum/config')
    caddy_chk_b = find_dep(redis_caddy_docs_b, 'caddy-proxy').dig('spec', 'template', 'metadata', 'annotations', 'checksum/config')
    raise 'redis custom extraVolume named assets with subPath=Caddyfile must not hash chart Caddyfile (while caddy-proxy checksum must change)' unless redis_caddy_a == redis_caddy_b && caddy_chk_a != caddy_chk_b

    render({ 'caddy-proxy' => { 'service' => { 'type' => 'NodePort', 'externalTrafficPolicy' => 'Local' } } })
    render({ 'caddy-proxy' => { 'service' => { 'type' => 'LoadBalancer', 'loadBalancerClass' => 'service.k8s.aws/nlb', 'externalTrafficPolicy' => 'Local' } } })
    render({ 'clusterDomain' => 'custom.corp' })

    kf_lead_zero = render({ 'kafka' => { 'config' => { 'message.max.bytes' => '070000000' } } })
    raise 'leading-zero kafka message.max.bytes must parse as base-10 70000000 (not octal)' unless kf_lead_zero.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'replica.fetch.max.bytes') == 70_000_000
    kf_lead_zero_8 = render({ 'kafka' => { 'config' => { 'message.max.bytes' => '080000000' } } })
    raise 'leading-zero 080000000 must parse as base-10 80000000' unless kf_lead_zero_8.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'replica.fetch.max.bytes') == 80_000_000
    kf_all_zero = render({ 'kafka' => { 'config' => { 'message.max.bytes' => '000' } } })
    raise 'message.max.bytes=000 must keep default replica.fetch.max.bytes 10485760' unless kf_all_zero.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'replica.fetch.max.bytes') == 10_485_760

    # Round-18 fixes: unset fsGroup drops orphaned fsGroupChangePolicy & switches runtime-secrets to 0444 (292),
    # rustfs.lifecycle.expirationDays null-key normalization, workloads.*.affinity cleaned, and copy-image-assets cp -f.
    [
      { 'podSecurityContext' => { 'fsGroup' => nil } },
      { 'security' => { 'omitFixedUidGid' => true } }
    ].each do |no_fsg_vals|
      no_fsg_docs = render(no_fsg_vals)
      rf_pod = find_dep(no_fsg_docs, 'rustfs-storage').dig('spec', 'template', 'spec')
      et_pod = find_dep(no_fsg_docs, 'etcd').dig('spec', 'template', 'spec')
      rf_vol = rf_pod['volumes'].find { |v| v['name'] == 'runtime-secrets' }
      kf_brk_sc = no_fsg_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'securityContext')
      raise "unset fsGroup must omit fsGroupChangePolicy, omit KafkaNodePool fsGroup, and use defaultMode 0444 (292): #{rf_pod['securityContext']} / #{rf_vol} / #{kf_brk_sc}" if (rf_pod['securityContext'] || {}).key?('fsGroupChangePolicy') ||
        (et_pod['securityContext'] || {}).key?('fsGroupChangePolicy') ||
        (kf_brk_sc || {}).key?('fsGroup') ||
        rf_vol.dig('secret', 'defaultMode') != 292
    end

    lc_def_job = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'name')
    lc_null_job = render({ 'rustfs' => { 'lifecycle' => { 'expirationDays' => { 'replay' => nil } } } }).find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'name')
    raise "rustfs.lifecycle.expirationDays.replay: null must not churn Job name (#{lc_def_job} vs #{lc_null_job})" unless lc_def_job == lc_null_job

    aff_null_web = find_dep(render({ 'workloads' => { 'web' => { 'affinity' => { 'nodeAffinity' => nil } } } }), 'web').dig('spec', 'template', 'spec')
    aff_empty_web = find_dep(render({ 'workloads' => { 'web' => { 'affinity' => {} } } }), 'web').dig('spec', 'template', 'spec')
    raise "affinity with only null subkeys must restore default podAntiAffinity while {} clears it: null=#{aff_null_web['affinity']} empty=#{aff_empty_web['affinity']}" unless aff_null_web.dig('affinity')&.keys == ['podAntiAffinity'] && !aff_empty_web.key?('affinity')

    geoip_cmd = find_dep(default_docs, 'feature-flags').dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'copy-image-assets' }.dig('command', 2)
    raise "copy-image-assets must use cp -f for read-only retry safety: #{geoip_cmd}" unless geoip_cmd.include?('cp -f /code/share/GeoLite2-City.mmdb /share/GeoLite2-City.mmdb')

    # Round-19 simplification & flexibility: scale-to-zero (replicas: 0), relaxed progressDeadlineSeconds & data-service timing,
    # null-unsetting on env/annotations/postgres.config/topicConfig, and lightweight ServiceMonitor discovery parity (reusing shared ext_docs).
    zero_docs = render({
      'workloads' => {
        'web' => { 'replicas' => 0, 'progressDeadlineSeconds' => 30 },
        'celery-beat' => { 'replicas' => 0 },
        'personhog-leader' => { 'replicas' => 0 },
        'postgres-db' => { 'replicas' => 0, 'minReadySeconds' => 3, 'progressDeadlineSeconds' => 45 }
      }
    })
    %w[web celery-beat personhog-leader postgres-db].each do |comp|
      dep = find_dep(zero_docs, comp)
      raise "#{comp} must render replicas: 0 when paused" unless dep.dig('spec', 'replicas') == 0
    end
    raise 'paused web (replicas: 0) must omit default PDB' if zero_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'web' }
    raise 'web progressDeadlineSeconds=30 must be accepted' unless find_dep(zero_docs, 'web').dig('spec', 'progressDeadlineSeconds') == 30
    raise 'postgres-db minReadySeconds/progressDeadlineSeconds must render cleanly' unless find_dep(zero_docs, 'postgres-db').dig('spec', 'minReadySeconds') == 3 &&
      find_dep(zero_docs, 'postgres-db').dig('spec', 'progressDeadlineSeconds') == 45

    hpa_zero_docs = render({ 'workloads' => { 'web' => { 'replicas' => 0, 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 3, 'metrics' => ext_hpa_metric } } } })
    web_hpa_zero = hpa_zero_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'web' }
    raise "HPA inheriting replicas: 0 with External metric must render minReplicas: 0 cleanly, got #{web_hpa_zero}" unless web_hpa_zero && web_hpa_zero.dig('spec', 'minReplicas') == 0

    null_unset_docs = render({
      'podAnnotations' => { 'removed-pod' => nil, 'kept-pod' => 'yes' },
      'deploymentAnnotations' => { 'removed-dep' => nil, 'kept-dep' => 'yes' },
      'postgres' => { 'config' => { 'shared_buffers' => nil, 'work_mem' => '16MB' } },
      'warehouse' => { 'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => nil, 'USE_LOCAL_SETUP' => nil } },
      'migration' => { 'env' => { 'UNSET_MIG_KEY' => nil } },
      'kafka' => { 'topicConfig' => { 'retention.ms' => nil, 'cleanup.policy' => 'delete' } },
      'workloads' => { 'web' => { 'env' => { 'UNSET_WEB_KEY' => nil }, 'podAnnotations' => { 'kept-pod' => nil }, 'deploymentAnnotations' => { 'kept-dep' => nil } } }
    })
    pg_null_args = find_dep(null_unset_docs, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "postgres.config shared_buffers: null must unset -c shared_buffers, got #{pg_null_args}" if pg_null_args.any? { |a| a.start_with?('shared_buffers=') } || !pg_null_args.include?('work_mem=16MB')
    web_null_dep = find_dep(null_unset_docs, 'web')
    raise 'null deploymentAnnotations must be stripped cleanly' if web_null_dep.dig('metadata', 'annotations')
    web_null_pod_ann = web_null_dep.dig('spec', 'template', 'metadata', 'annotations')
    raise "null podAnnotations must be stripped cleanly: #{web_null_pod_ann}" if web_null_pod_ann.key?('removed-pod') || web_null_pod_ann.key?('kept-pod')
    web_null_env = web_null_dep.dig('spec', 'template', 'spec', 'containers', 0, 'env').map { |e| e['name'] }
    raise 'null workloads.web.env key must not be rendered' if web_null_env.include?('UNSET_WEB_KEY')
    mig_null_inits = null_unset_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers')
    raise 'null migration.env key must not be rendered' if mig_null_inits.any? { |c| Array(c['env']).any? { |e| e['name'] == 'UNSET_MIG_KEY' } }
    ch_null_cm = null_unset_docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'arch-assets' }
    raise 'warehouse.env.WAREHOUSE_CLICKHOUSE_S3_ENDPOINT: null must not render <warehouse> S3 block in server.xml' if ch_null_cm.dig('data', 'clickhouse--server.xml').include?('<warehouse>')
    kf_null_topic_cfg = null_unset_docs.find { |d| d['kind'] == 'KafkaTopic' }.dig('spec', 'config')
    raise "kafka.topicConfig null key must be stripped: #{kf_null_topic_cfg}" if kf_null_topic_cfg.key?('retention.ms') || kf_null_topic_cfg['cleanup.policy'] != 'delete'

    sm_components = ext_docs.select { |d| d['kind'] == 'ServiceMonitor' }.map { |d| d.dig('metadata', 'labels', 'app.kubernetes.io/component') }.sort
    raise "lightweight ServiceMonitor discovery mismatch (#{sm_components.size}): #{sm_components}" unless sm_components.size == 48 && (%w[capture cdp-data-warehouse-events cdp-hogflow-scheduler cdp-hogflow-matcher celery-worker clickhouse clickhouse-keeper cymbal-notifications etcd feature-flags ingestion-ai ingestion-analytics-main ingestion-analytics-processor ingestion-heatmaps-consumer ingestion-heatmaps-processor ingestion-warnings-consumer ingestion-warnings-processor recording-rasterizer temporal temporal-django-worker temporal-worker-llma-evals web] - sm_components).empty?

    # Round-20 fixes & guardrail relaxation.
    r20_docs = render({
      'global' => { 'imageRegistry' => 'registry.internal' },
      'siteUrl' => 'https://posthog.example.test:8443',
      'images' => { 'clickhouse' => { 'tag' => '26.9.6', 'digest' => nil } },
      'serviceAccount' => { 'annotations' => { 'drop' => nil, 'keep' => '1' } },
      'ingress' => { 'enabled' => true, 'annotations' => { 'drop' => nil, 'alb.ingress.kubernetes.io/certificate-arn' => 'arn:aws:acm:us-east-1:1:cert/x' } },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'annotations' => { 'drop' => nil, 'keep' => '1' } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['private_ranges'] },
      'warehouse' => { 'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'http://minio.internal:9000/wh/', 'AWS_REGION' => 'us-east-1', 'AWS_ACCESS_KEY_ID' => 'ak', 'AWS_SECRET_ACCESS_KEY' => 'sk' } },
      'migration' => { 'env' => { 'DEPLOYMENT' => 'custom' }, 'secretEnv' => { 'DATABASE_URL' => 'DIRECT_DB_URL', 'DROP_SEC' => nil }, 'jobAnnotations' => { 'drop' => nil, 'team' => 'core' }, 'podLabels' => { 'drop' => nil, 'tier' => 'mig' } },
      'redis' => { 'maxmemoryPolicy' => 'allkeys-random' },
      'clickhouse' => { 'settings' => { 'textLogLevel' => 'none', 'maxConcurrentQueries' => 0, 'maxBytesToMergeAtMaxSpaceInPool' => 0 } },
      'kafka' => { 'config' => { 'offsets.topic.replication.factor' => 1 }, 'topicPartitions' => { 'clickhouse_events_json' => nil } },
      'persistence' => { 'postgres-db' => { 'annotations' => { 'drop' => nil, 'keep' => '1' }, 'labels' => { 'drop' => nil, 'tier' => 'db' } } },
      'metrics' => { 'serviceMonitor' => { 'enabled' => true, 'labels' => { 'drop' => nil, 'release' => 'prom' }, 'annotations' => { 'drop' => nil, 'keep' => '1' } } },
      'workloads' => { 'web' => { 'terminationGracePeriodSeconds' => 0, 'env' => { 'READ_DATABASE_URL' => 'postgres://ro/db', 'DEBUG' => '1' }, 'secretEnv' => { 'DROP_WEB_SEC' => nil }, 'podLabels' => { 'drop' => nil, 'tier' => 'web' } } }
    })
    r20_ing = r20_docs.find { |d| d['kind'] == 'Ingress' }
    raise "Ingress without tlsSecretName/host must default host without port and omit spec.tls: #{r20_ing}" unless r20_ing.dig('spec', 'rules', 0, 'host') == 'posthog.example.test' && !r20_ing['spec'].key?('tls') && !r20_ing.dig('metadata', 'annotations').key?('drop')
    r20_hr = r20_docs.find { |d| d['kind'] == 'HTTPRoute' }
    raise "HTTPRoute must strip custom port from siteUrl default hostname: #{r20_hr.dig('spec', 'hostnames')}" unless r20_hr.dig('spec', 'hostnames') == ['posthog.example.test'] && !r20_hr.dig('metadata', 'annotations').key?('drop')
    r20_caddy = r20_docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'arch-assets' }.dig('data', 'Caddyfile')
    raise 'Caddyfile must allow private_ranges' unless r20_caddy.include?('trusted_proxies static private_ranges')
    r20_xml = r20_docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'arch-assets' }.dig('data', 'clickhouse--server.xml')
    raise 'ClickHouse server.xml must preserve textLogLevel=none and 0-unlimited limits' unless r20_xml.include?('<level>none</level>') && r20_xml.include?('<max_concurrent_queries>0</max_concurrent_queries>') && r20_xml.include?('<max_bytes_to_merge_at_max_space_in_pool>0</max_bytes_to_merge_at_max_space_in_pool>')
    r20_web = find_dep(r20_docs, 'web')
    raise 'web terminationGracePeriodSeconds=0 must be preserved (not coerced to 120)' unless r20_web.dig('spec', 'template', 'spec', 'terminationGracePeriodSeconds') == 0
    raise 'null podLabels/secretEnv keys must be stripped' if r20_web.dig('spec', 'template', 'metadata', 'labels').key?('drop') || container_env(r20_web).any? { |e| e['name'] == 'DROP_WEB_SEC' }
    r20_mig_pg = r20_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }
    raise 'migration must allow DATABASE_URL secretEnv and DEPLOYMENT override' unless r20_mig_pg['env'].include?({ 'name' => 'DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'DIRECT_DB_URL' } } }) && r20_mig_pg['env'].include?({ 'name' => 'DEPLOYMENT', 'value' => 'custom' })
    r20_notes = render_notes({ 'ingress' => { 'enabled' => true, 'warehouseHttp' => nil }, 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'warehouseHttpRedirect' => nil } })
    raise 'NOTES.txt must warn on empty trustedProxyCIDRs even when ingress.enabled=true and handle null warehouseHttp/warehouseHttpRedirect' unless r20_notes.include?('caddy-proxy.trustedProxyCIDRs')
    render({ 'siteUrl' => 'http://posthog.local', 'ingress' => { 'enabled' => true, 'host' => 'origin.internal.example.test' } })

    r20_null_edge_docs = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'accessKey' => nil, 'useWorkloadIdentity' => true } },
      'django' => { 'proxyTrust' => { 'mode' => 'release', 'trustedIPs' => nil } },
      'kafka' => { 'brokers' => { 'replicas' => 3 }, 'replicationFactor' => 3, 'minInSyncReplicas' => 2, 'config' => { 'min.insync.replicas' => nil }, 'topicPartitions' => { 'personhog_updates' => nil } }
    })
    r20_ph_init_env = r20_null_edge_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'personhog-etcd-init' }['env']
    raise "personhog_updates: null must keep PERSONHOG_PARTITIONS=1, got #{r20_ph_init_env}" unless r20_ph_init_env.include?({ 'name' => 'PERSONHOG_PARTITIONS', 'value' => '1' })
    raise 'trustedIPs: null must render TRUSTED_PROXIES="" (not "<nil>")' unless env_value(container_env(find_dep(r20_null_edge_docs, 'web')), 'TRUSTED_PROXIES') == ''
    raise 'kafka.config["min.insync.replicas"]: null must cleanly unset min.insync.replicas from broker config' if r20_null_edge_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config').key?('min.insync.replicas')

    # Round-21 fixes, guardrail relaxation & YAML anchor/httpProbes parity.
    r21_http_docs = render({ 'siteUrl' => 'http://posthog.local:8080' })
    r21_http_caddy = r21_http_docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'arch-assets' }.dig('data', 'Caddyfile')
    raise 'http:// siteUrl must omit :8081 redirect block and keep :8080 /data-warehouse proxy' unless !r21_http_caddy.include?(':8081') && r21_http_caddy.include?('path /data-warehouse/*') && r21_http_caddy.include?('rustfs-storage:19000')
    r21_http_cp_ports = find_dep(r21_http_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0, 'ports').map { |p| p['containerPort'] }
    r21_http_svc_ports = r21_http_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').map { |p| p['port'] }
    raise "http:// siteUrl must omit port 8081 on caddy-proxy Deployment/Service: #{r21_http_cp_ports} / #{r21_http_svc_ports}" unless r21_http_cp_ports == [8080] && r21_http_svc_ports == [80]
    raise 'http:// siteUrl must preserve custom port in DATAWAREHOUSE_BUCKET_DOMAIN' unless env_value(container_env(find_dep(r21_http_docs, 'web')), 'DATAWAREHOUSE_BUCKET_DOMAIN') == 'posthog.local:8080/data-warehouse'
    r21_http_notes = render_notes({ 'siteUrl' => 'http://posthog.local:8080' })
    raise 'http:// siteUrl NOTES.txt must omit :8081 redirect and show HTTP routing' unless !r21_http_notes.include?('8081') && r21_http_notes.include?('Route HTTP')
    r21_http_wh_docs = render({
      'siteUrl' => 'http://posthog.local:8080',
      'ingress' => { 'enabled' => true, 'warehouseHttp' => { 'enabled' => true } },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw-http' }] } }
    })
    raise 'http:// siteUrl must omit warehouse-http Ingress and HTTPRoute cleanly' if r21_http_wh_docs.any? { |d| d.dig('metadata', 'name') == 'arch-warehouse-http' }

    r21_https_port_docs = render({ 'siteUrl' => 'https://posthog.example.test:8443' })
    raise 'https://host:port must strip :port from DATAWAREHOUSE_BUCKET_DOMAIN' unless env_value(container_env(find_dep(r21_https_port_docs, 'web')), 'DATAWAREHOUSE_BUCKET_DOMAIN') == 'posthog.example.test/data-warehouse'
    r21_https_port_caddy = r21_https_port_docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'arch-assets' }.dig('data', 'Caddyfile')
    raise 'https://host:port must keep :8081 redirect to https://host:port' unless r21_https_port_caddy.include?(':8081') && r21_https_port_caddy.include?("handle @warehouse {\n\t\tredir https://posthog.example.test:8443{uri} 307\n\t}")
    raise 'https://host:port must expose port 8081 on caddy-proxy Service' unless r21_https_port_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').map { |p| p['port'] } == [80, 8081]

    r21_null_sections = { 'auth' => nil, 'ingress' => nil, 'httpRoute' => nil, 'caddy-proxy' => nil, 'warehouse' => nil }
    r21_null_raw = render_raw(r21_null_sections)
    r21_null_notes = render_notes(r21_null_sections)
    raise 'nulling optional top-level sections leaked <nil> or <no value>' if [r21_null_raw, r21_null_notes].any? { |s| s.include?('<nil>') || s.include?('<no value>') }

    r21_ext_null_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal', 'port' => nil, 'user' => nil } },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'rd.internal', 'port' => nil } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => 'vk.internal', 'port' => nil } },
      'temporal' => { 'enabled' => false, 'external' => { 'host' => 'tp.internal', 'port' => nil } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.internal', 'region' => nil, 'accessKey' => 'ak', 'buckets' => nil } }
    })
    r21_web_env = container_env(find_dep(r21_ext_null_docs, 'web'))
    r21_pl_env = container_env(find_dep(r21_ext_null_docs, 'plugins'))
    r21_ig_env = container_env(find_dep(r21_ext_null_docs, 'ingestion-ai'))
    r21_rec_env = container_env(find_dep(r21_ext_null_docs, 'recording-api'))
    raise 'null external ports/user/region/buckets must fall back to chart defaults' unless env_value(r21_web_env, 'PGPORT') == '5432' &&
      env_value(r21_web_env, 'PGUSER') == 'posthog' &&
      env_value(r21_web_env, 'REDIS_URL') == 'redis://rd.internal:6379/' &&
      env_value(r21_pl_env, 'CDP_VALKEY_PORT') == '6379' &&
      env_value(r21_web_env, 'TEMPORAL_PORT') == '7233' &&
      env_value(r21_web_env, 'OBJECT_STORAGE_REGION') == 'us-east-1' &&
      env_value(r21_web_env, 'OBJECT_STORAGE_BUCKET') == 'posthog' &&
      env_value(r21_ig_env, 'AI_BLOB_S3_BUCKET') == 'ai-blobs' &&
      env_value(r21_rec_env, 'SESSION_RECORDING_V2_S3_BUCKET') == 'posthog-replay'

    r21_relax_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'nodeSelector' => { 'kubernetes.io/os' => nil, 'pool' => 'app' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => '', 'urlSecretKey' => 'REDIS_URL' } },
      'workloads' => { 'livestream' => { 'replicas' => 2, 'autoscaling' => { 'enabled' => true, 'minReplicas' => 2, 'maxReplicas' => 4 } } }
    })
    raise 'null nodeSelector keys must be stripped' unless find_dep(r21_relax_docs, 'web').dig('spec', 'template', 'spec', 'nodeSelector') == { 'pool' => 'app' }
    r21_ff_env = container_env(find_dep(r21_relax_docs, 'feature-flags'))
    raise 'redis.external.urlSecretKey without host must wire REDIS_URL secretKeyRef and route feature-flags cookieless to bundled valkey' unless r21_ff_env.include?({ 'name' => 'REDIS_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'REDIS_URL' } } }) &&
      env_value(r21_ff_env, 'COOKIELESS_DISABLED') == 'true' &&
      env_value(r21_ff_env, 'COOKIELESS_REDIS_HOST') == 'valkey' &&
      env_value(r21_ff_env, 'COOKIELESS_REDIS_PORT') == '6379'
    r21_bad_redis = r21_relax_docs.select { |d| %w[Deployment Job].include?(d['kind']) }.flat_map do |d|
      pod_spec = d.dig('spec', 'template', 'spec') || {}
      (Array(pod_spec['initContainers']) + Array(pod_spec['containers'])).flat_map do |c|
        Array(c['env']).select { |e| e['value'].to_s.match?(%r{rediss?://:}) }.map { |e| "#{d.dig('metadata', 'name')}/#{c['name']}:#{e['name']}=#{e['value']}" }
      end
    end
    raise "redis.external.urlSecretKey without host leaked hostless Redis URL: #{r21_bad_redis}" unless r21_bad_redis.empty?
    r21_vk_dep = find_dep(r21_relax_docs, 'valkey')
    r21_ls_dep = find_dep(r21_relax_docs, 'livestream')
    raise 'bundled valkey must default to Recreate and stateless livestream must use RollingUpdate with HPA scaling' unless r21_vk_dep.dig('spec', 'strategy', 'type') == 'Recreate' &&
      r21_ls_dep.dig('spec', 'strategy', 'type') == 'RollingUpdate' &&
      r21_relax_docs.any? { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-livestream' }

    leaked_anchors = default_docs.select { |d| %w[Deployment Service].include?(d['kind']) && d.dig('metadata', 'name').to_s.include?('_') }
    raise "YAML anchor keys leaked into manifests: #{leaked_anchors.map { |d| d.dig('metadata', 'name') }}" unless leaked_anchors.empty?
    {
      'capture' => [3000, '/_readiness', '/_readiness', '/_liveness'],
      'feature-flags' => [3001, '/_startup', '/_readiness', '/_liveness'],
      'livestream' => [8080, '/metrics', '/metrics', '/metrics'],
      'personhog-leader' => [9102, '/_readiness', '/_readiness', '/_liveness'],
      'personhog-replica' => [9100, '/_readiness', '/_readiness', '/_liveness'],
      'plugins' => [6738, '/_health', '/_ready', '/_health'],
      'celery-worker' => [8001, '/metrics', '/metrics', '/metrics'],
      'temporal-django-worker' => [8001, '/metrics', '/metrics', '/metrics']
    }.each do |wk, (port, sp, rp, lp)|
      c = find_dep(default_docs, wk).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{wk} probe mismatch: #{c.slice('startupProbe', 'readinessProbe', 'livenessProbe')}" unless c.dig('startupProbe', 'httpGet') == { 'path' => sp, 'port' => port } &&
        c.dig('readinessProbe', 'httpGet') == { 'path' => rp, 'port' => port } &&
        c.dig('livenessProbe', 'httpGet') == { 'path' => lp, 'port' => port }
    end

    # Parallel negative validation checks (essential type/security/host guards only).
    assert_errors([
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => -1, 'maxReplicas' => 2 } } } }, error: '/workloads/web/autoscaling/minReplicas' },
      { values: { 'caddy-proxy' => { 'service' => { 'type' => 'LoadBalancer', 'externalTrafficPolicy' => true } } }, error: '/caddy-proxy/service/externalTrafficPolicy' },
      { values: { 'caddy-proxy' => { 'trustedProxyCIDRs' => ["10.0.0.0/8\n}\nrespond \"pwned\" 200"] } }, error: '/caddy-proxy/trustedProxyCIDRs/0' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'accessKey' => 'ak' } }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'True' } } }, error: 'requires DATAWAREHOUSE_BUCKET, DATAWAREHOUSE_BUCKET_DOMAIN, BUCKET_URL, and BUCKET_PATH' },
      { values: { 'features' => { 'dataWarehouse' => { 'enabled' => false } }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com/bad path', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'features' => { 'dataWarehouse' => { 'enabled' => false } }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://?foo', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8 evil'] } }, error: '/caddy-proxy/trustedProxyCIDRs/0' },
      { values: { 'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8}'] } }, error: '/caddy-proxy/trustedProxyCIDRs/0' },
      { values: { 'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8;respond'] } }, error: '/caddy-proxy/trustedProxyCIDRs/0' },
      { values: { 'caddy-proxy' => { 'trustedProxyCIDRs' => ['private_ranges "x"'] } }, error: '/caddy-proxy/trustedProxyCIDRs/0' },
      { values: { 'workloads' => { 'personhog-leader' => { 'strategy' => { 'type' => 123 } } } }, error: '/workloads/personhog-leader/strategy/type' },
      { values: { 'workloads' => { 'postgres-db' => { 'podDisruptionBudget' => { 'enabled' => 0 } } } }, error: '/workloads/postgres-db/podDisruptionBudget/enabled' },
      { values: { 'workloads' => { 'web' => { 'podDisruptionBudget' => { 'enabled' => 'false' } } } }, error: '/workloads/web/podDisruptionBudget/enabled' },
      { values: { 'workloads' => { 'web' => { 'podDisruptionBudget' => { 'enabled' => 0 } } } }, error: '/workloads/web/podDisruptionBudget/enabled' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => 'false', 'maxReplicas' => 4 } } } }, error: '/workloads/web/autoscaling/enabled' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'managedExternally' => 'false' } } } }, error: '/workloads/web/autoscaling/managedExternally' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 'abc', 'maxReplicas' => 4 } } } }, error: '/workloads/web/autoscaling/minReplicas' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['etcd-0.internal:2379'] } } }, error: 'etcd.external.endpoints entries must be valid http:// URLs' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://a:2379,http://b:2379'] } } }, error: 'etcd.external.endpoints entries must be valid http:// URLs' },
      { values: { 'features' => { 'dataWarehouse' => { 'enabled' => false } }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'publicEndpoint' => 'cdn.example.com', 'useWorkloadIdentity' => true } } }, error: 'rustfs.external.publicEndpoint must be a valid http(s):// URL' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'redis' => { 'enabled' => false, 'external' => { 'host' => 'my-redis.cache.amazonaws.com:6379' } } }, error: 'redis.external.host must be a hostname or IP address without scheme or port' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'my-rds.amazonaws.com:5432' } } }, error: 'postgres.external.host must be a hostname or IP address without scheme or port' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'valkey' => { 'enabled' => false, 'external' => { 'host' => 'http://valkey.ext' } } }, error: 'valkey.external.host must be a hostname or IP address without scheme or port' },
      { values: { 'temporal' => { 'enabled' => false, 'external' => { 'host' => '[2001:db8::1]:7233' } } }, error: 'temporal.external.host must be a hostname or IP address without scheme or port' },
      { values: { 'warehouse' => { 'existingSecret' => 'wh-s', 'secretEnv' => { 'AWS_REGION' => '' } } }, error: '/warehouse/secretEnv/AWS_REGION' },
      { values: { 'migration' => { 'secretEnv' => { 'FOO' => '' } } }, error: '/migration/secretEnv/FOO' },
      { values: { 'workloads' => { 'web' => { 'secretEnv' => { 'FOO' => '' } } } }, error: '/workloads/web/secretEnv/FOO' }
    ], threads: 4)
  end
end
