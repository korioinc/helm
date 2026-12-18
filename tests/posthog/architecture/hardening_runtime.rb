# Domain 3: Runtime hardening, securityContext precedence, probes, appProtocol,
# Node/ClickHouse auto-tuning, IPv6 normalization, and Round 5–12 fixes.
module ArchitectureHardeningRuntime
  def self.run(ctx)
    default_docs = ctx[:default_docs]
    default_notes = ctx[:default_notes]
    caddyfile = ctx[:caddyfile]
    default_srv_xml_str = ctx[:default_srv_xml_str]
    default_job = ctx[:default_job]
    ch_probe_cmd = ctx[:ch_probe_cmd]
    min_web_env = ctx[:min_web_env]
    ext_sm_names = ctx[:ext_sm_names]
    patched_rust_tls_images = ctx[:patched_rust_tls_images]

    # ---------------------------------------------------------------------------
    # Part E: Round-5 Fixes & Architectural Patches
    # ---------------------------------------------------------------------------

    # E1. Redis/Valkey -e probes, etcd native /livez + /readyz probes, celery-worker & temporal-django-worker metrics/probes, celery-beat SA, livestream non-root, Caddyfile /public/m.
    %w[startupProbe readinessProbe livenessProbe].each do |pk|
      raise "redis #{pk} must pass -e to redis-cli" unless find_dep(default_docs, 'redis').dig('spec', 'template', 'spec', 'containers', 0, pk, 'exec', 'command') == %w[redis-cli -e ping]
      raise "valkey #{pk} must pass -e to valkey-cli" unless find_dep(default_docs, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, pk, 'exec', 'command') == %w[valkey-cli -e ping]
    end
    etcd_c = find_dep(default_docs, 'etcd').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'etcd probes must use native /readyz (startup/readiness) and /livez (liveness)' unless etcd_c.dig('startupProbe', 'httpGet') == { 'path' => '/readyz', 'port' => 2379 } &&
      etcd_c.dig('readinessProbe', 'httpGet') == { 'path' => '/readyz', 'port' => 2379 } &&
      etcd_c.dig('livenessProbe', 'httpGet') == { 'path' => '/livez', 'port' => 2379 }
    %w[celery-worker temporal-django-worker].each do |wk|
      wc = find_dep(default_docs, wk).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{wk} missing :8001 metrics port and startup/readiness probes" unless wc['ports'].any? { |p| p['containerPort'] == 8001 } &&
        wc.dig('startupProbe', 'httpGet') == { 'path' => '/metrics', 'port' => 8001 } &&
        wc.dig('readinessProbe', 'httpGet') == { 'path' => '/metrics', 'port' => 8001 }
      raise "Missing ServiceMonitor arch-#{wk}" unless ext_sm_names.include?("arch-#{wk}")
    end
    raise 'celery-beat must use non-storage arch-migration-wait SA' unless find_dep(default_docs, 'celery-beat').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait'
    raise 'livestream must run non-root uid/gid 65534' unless find_dep(default_docs, 'livestream').dig('spec', 'template', 'spec', 'securityContext', 'runAsNonRoot') == true &&
      find_dep(default_docs, 'livestream').dig('spec', 'template', 'spec', 'securityContext', 'runAsUser') == 65534
    raise 'Caddyfile @webhooks missing bare /public/m' unless caddyfile.include?("path /public/m\n")
    raise 'dataWarehouse=false with bundled rustfs must set USE_LOCAL_SETUP=false and omit dead DATAWAREHOUSE_* on runtime web' unless env_value(min_web_env, 'USE_LOCAL_SETUP') == 'false' &&
      !min_web_env.any? { |e| e['name'].start_with?('DATAWAREHOUSE_') }

    # E2. Decoupled metrics.exporters.enabled=true (no ServiceMonitor CRDs), dynamic ClickHouse/Keeper metrics port & path, Operator CR labels, >=5 Keeper table probe, copy-posthog-assets chmod.
    exp_only_docs = render({
      'metrics' => { 'exporters' => { 'enabled' => true }, 'serviceMonitor' => { 'enabled' => false } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 9365, 'endpoint' => '/ch-metrics' } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 9366, 'endpoint' => '/kp-metrics' } } }
    })
    raise 'metrics.exporters.enabled=true with serviceMonitor=false must not emit ServiceMonitor/PodMonitor' if exp_only_docs.any? { |d| %w[ServiceMonitor PodMonitor].include?(d['kind']) }
    raise 'ClickHouse Service must track custom prometheus port 9365' unless exp_only_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').any? { |p| p['name'] == 'metrics' && p['port'] == 9365 }
    kp_exp_svc = exp_only_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' }
    raise 'Service/clickhouse-keeper-metrics must select clickhouse.com/role=clickhouse-keeper on port 9366' unless kp_exp_svc &&
      kp_exp_svc.dig('spec', 'selector', 'clickhouse.com/role') == 'clickhouse-keeper' &&
      kp_exp_svc.dig('spec', 'ports', 0, 'port') == 9366
    raise 'Kafka must enable strimziMetricsReporter when exporters.enabled=true' unless exp_only_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'metricsConfig', 'type') == 'strimziMetricsReporter'
    %w[ClickHouseCluster KeeperCluster Kafka].each do |kind|
      cr = exp_only_docs.find { |d| d['kind'] == kind }
      raise "#{kind} missing standard app.kubernetes.io metadata labels" unless cr.dig('metadata', 'labels', 'app.kubernetes.io/name') == 'posthog' && cr.dig('metadata', 'labels', 'app.kubernetes.io/instance') == 'arch'
    end
    sm_custom_path_docs = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'endpoint' => '/ch-metrics' } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'endpoint' => '/kp-metrics' } } }
    })
    raise 'ClickHouse ServiceMonitor must track custom prometheus.endpoint' unless sm_custom_path_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-clickhouse' }.dig('spec', 'endpoints', 0, 'path') == '/ch-metrics'
    raise 'Keeper ServiceMonitor must track custom prometheus.endpoint' unless sm_custom_path_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-clickhouse-keeper' }.dig('spec', 'endpoints', 0, 'path') == '/kp-metrics'
    raise 'ClickHouse readinessProbe must require >= 5 Keeper tables to prevent fresh install retry deadlock' unless ch_probe_cmd.include?('>= 5')
    copy_assets_script = default_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'args', 0)
    raise 'copy-posthog-assets must clean/chmod /udf /idl children via find -mindepth 1 (never chmod mountpoints) and chmod replica.xml' unless copy_assets_script.include?('find /udf /idl -mindepth 1 -type d -exec chmod u+w {} +') &&
      copy_assets_script.include?('find /udf /idl -mindepth 1 -delete') &&
      copy_assets_script.include?('find /udf /idl -mindepth 1 ! -type l -exec chmod u+w,a+rX {} +') &&
      !copy_assets_script.include?('chmod -R') &&
      copy_assets_script.include?('chmod a+r /replica-config/replica.xml')

    # E3. pythonUrlSecretKey, IPv6 redis.external.host bracketing, rustfs.console.enabled=false, publicEndpoint virtual-hosted allowlist, static warehouse creds + global IRSA, global podSecurityContext on etcd-defrag & copy-posthog-assets, dual Ingress+HTTPRoute NOTES.
    r5_docs = render({
      'images' => patched_rust_tls_images,
      'podSecurityContext' => { 'runAsUser' => 1000, 'runAsGroup' => 1000 },
      'etcd' => { 'defrag' => { 'enabled' => true } },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls.internal', 'tls' => true, 'existingSecret' => 'r-sec', 'urlSecretKey' => 'SHARED_URL', 'pythonUrlSecretKey' => 'PY_URL' } },
      'rustfs' => { 'console' => { 'enabled' => false } },
      'clickhouse' => { 'settings' => { 's3UseEnvironmentCredentials' => true } },
      'warehouse' => {
        'env' => {
          'USE_LOCAL_SETUP' => 'false',
          'DATAWAREHOUSE_BUCKET' => 'wh-b',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'wh-b.s3.us-east-1.amazonaws.com',
          'BUCKET_URL' => 's3://wh-b/dlt',
          'BUCKET_PATH' => 'dlt',
          'AWS_REGION' => 'us-east-1',
          'AWS_ACCESS_KEY_ID' => 'static-ak',
          'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh-b.s3.us-east-1.amazonaws.com/'
        },
        'secretEnv' => { 'AWS_SECRET_ACCESS_KEY' => 'WH_SK' }
      }
    })
    raise 'web must use pythonUrlSecretKey PY_URL' unless container_env(find_dep(r5_docs, 'web')).include?({ 'name' => 'REDIS_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'r-sec', 'key' => 'PY_URL' } } })
    raise 'capture must use urlSecretKey SHARED_URL' unless container_env(find_dep(r5_docs, 'capture')).include?({ 'name' => 'REDIS_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'r-sec', 'key' => 'SHARED_URL' } } })
    rf_no_console_c = find_dep(r5_docs, 'rustfs-storage').dig('spec', 'template', 'spec', 'containers', 0)
    rf_no_console_svc = r5_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'rustfs-storage' }
    raise 'rustfs.console.enabled=false must disable console env and omit port 9001' unless env_value(rf_no_console_c['env'], 'RUSTFS_CONSOLE_ENABLE') == 'false' &&
      !rf_no_console_c['ports'].any? { |p| p['containerPort'] == 9001 } &&
      !rf_no_console_svc.dig('spec', 'ports').any? { |p| p['port'] == 9001 }
    xml_with_doc(r5_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')) do |r5_srv_xml|
      raise 'static warehouse keys with global IRSA must set warehouse use_environment_credentials=false' unless REXML::XPath.first(r5_srv_xml, '//s3/use_environment_credentials')&.text == 'true' &&
        REXML::XPath.first(r5_srv_xml, '//s3/warehouse/use_environment_credentials')&.text == 'false'
    end
    r5_ch_env = r5_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    raise "ClickHouse warehouse S3 must use dedicated WAREHOUSE_CLICKHOUSE_S3_* env vars without global AWS_*: #{r5_ch_env}" unless env_value(r5_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT') == 'https://wh-b.s3.us-east-1.amazonaws.com/' &&
      env_value(r5_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_REGION') == 'us-east-1' &&
      env_value(r5_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') == 'static-ak' &&
      r5_ch_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'WH_SK' } } }) &&
      !r5_ch_env.any? { |e| e['name'].start_with?('AWS_') }
    raise 'global podSecurityContext UID/GID 1000 must propagate to etcd-defrag and copy-posthog-assets' unless r5_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'containers', 0, 'securityContext', 'runAsUser') == 1000 &&
      r5_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext', 'runAsUser') == 1000

    omit_with_global_uid_docs = render({
      'security' => { 'omitFixedUidGid' => true },
      'podSecurityContext' => { 'runAsUser' => 1000, 'runAsGroup' => 1000 },
      'etcd' => { 'defrag' => { 'enabled' => true } }
    })
    omit_defrag_sec = omit_with_global_uid_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'containers', 0, 'securityContext')
    omit_ch_init_sec = omit_with_global_uid_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext')
    raise "omitFixedUidGid=true must strip global runAsUser/runAsGroup on etcd-defrag and copy-posthog-assets: #{omit_defrag_sec} / #{omit_ch_init_sec}" if omit_defrag_sec.key?('runAsUser') ||
      omit_defrag_sec.key?('runAsGroup') ||
      omit_ch_init_sec.key?('runAsUser') ||
      omit_ch_init_sec.key?('runAsGroup')

    ipv6_redis_docs = render({
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'fd00::1', 'port' => 6380 } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.internal.test',
          'publicEndpoint' => 'https://cdn.example.test',
          'forcePathStyle' => false,
          'useWorkloadIdentity' => true,
          'buckets' => { 'general' => 'ph-obj', 'aiBlobs' => 'ph-ai', 'replay' => 'ph-replay' }
        }
      },
      'features' => { 'dataWarehouse' => { 'enabled' => false }, 'aiEvents' => { 'enabled' => false } }
    })
    raise 'IPv6 redis.external.host must be bracketed in REDIS_URL and DATA_WAREHOUSE_REDIS_HOST' unless env_value(container_env(find_dep(ipv6_redis_docs, 'web')), 'REDIS_URL') == 'redis://[fd00::1]:6380/' &&
      env_value(container_env(find_dep(ipv6_redis_docs, 'web')), 'DATA_WAREHOUSE_REDIS_HOST') == '[fd00::1]'
    pub_allow = xml_texts(ipv6_redis_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//remote_url_allow_hosts/host_regexp')
    raise "publicEndpoint virtual-hosted allowlist mismatch: #{pub_allow}" unless pub_allow.include?('^ph-obj\\.cdn\\.example\\.test$') &&
      pub_allow.include?('^ph-replay\\.cdn\\.example\\.test$') &&
      !pub_allow.any? { |p| p.include?('ph-ai') }

    dual_notes = render_notes({
      'rustfs' => { 'console' => { 'enabled' => false } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] },
      'ingress' => { 'enabled' => true, 'host' => 'posthog.example.test', 'tlsSecretName' => 'tls', 'warehouseHttp' => { 'enabled' => false } },
      'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw-http' }] } }
    })
    raise "dual Ingress+HTTPRoute NOTES mismatch:\n#{dual_notes}" unless dual_notes.include?('HTTPS Ingress:') &&
      dual_notes.include?('Gateway API HTTPRoute:') &&
      dual_notes.include?('Warehouse HTTP Redirect HTTPRoute:') &&
      !dual_notes.include?('Route local warehouse HTTP /data-warehouse externally') &&
      !dual_notes.include?('9001:9001')

    # ---------------------------------------------------------------------------
    # Part F: Round-6 Fixes & Architectural Patches
    # ---------------------------------------------------------------------------

    # F1. Null guards (kafka.{cruiseControl,entityOperator}, serviceAccount, optionalResources) and leading-zero quantity schema.
    null_docs = render({
      'serviceAccount' => nil,
      'kafka' => {
        'cruiseControl' => nil,
        'entityOperator' => nil,
        'brokers' => { 'resources' => nil },
        'controllers' => { 'resources' => nil }
      },
      'clickhouse' => { 'resources' => nil },
      'keeper' => { 'resources' => nil },
      'migration' => { 'resources' => nil },
      'postgres' => { 'shmSizeLimit' => '0.5Gi' },
      'workloads' => { 'capture' => { 'resources' => { 'requests' => { 'memory' => '0.5Gi' }, 'limits' => { 'memory' => '1Gi' } } } }
    })
    raise 'clickhouse.resources: null should omit containerTemplate.resources' if null_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate').key?('resources')
    raise 'kafka.brokers.resources: null should omit pool resources' if null_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec').key?('resources')
    raise 'kafka.entityOperator: null must emit topicOperator: {} (never null)' unless null_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'entityOperator', 'topicOperator') == {}
    raise 'postgres.shmSizeLimit 0.5Gi failed' unless find_dep(null_docs, 'postgres-db').dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit') == '0.5Gi'

    # F2. Global podSecurityContext propagation (UID-only fallback & null clearing), ClickHouse/Kafka seccompProfile, global podAnnotations, clickhouse.podAnnotations/extraVolumes/extraVolumeMounts.
    sec_prop_docs = render({
      'podSecurityContext' => { 'runAsUser' => 2000 },
      'podAnnotations' => { 'global.io/team' => 'platform', 'override.io/key' => 'global' },
      'etcd' => { 'defrag' => { 'enabled' => true } },
      'workloads' => {
        'web' => { 'podAnnotations' => { 'override.io/key' => 'web' } },
        'etcd' => { 'nodeSelector' => { 'pool' => 'etcd' }, 'tolerations' => [{ 'key' => 'etcd', 'operator' => 'Exists' }], 'priorityClassName' => 'etcd-prio' }
      },
      'clickhouse' => {
        'podAnnotations' => { 'ch.io/role' => 'analytics', 'override.io/key' => 'ch' },
        'extraVolumes' => [{ 'name' => 'ch-ca', 'configMap' => { 'name' => 'corp-ca' } }],
        'extraVolumeMounts' => [{ 'name' => 'ch-ca', 'mountPath' => '/etc/ssl/corp', 'readOnly' => true }]
      },
      'kafka' => {
        'brokers' => { 'replicas' => 2 },
        'cruiseControl' => { 'enabled' => true },
        'exporter' => { 'enabled' => true }
      }
    })
    sp_web_dep = find_dep(sec_prop_docs, 'web')
    sp_web_wait = sp_web_dep.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-migration' }
    sp_plugins_spec = find_dep(sec_prop_docs, 'plugins').dig('spec', 'template', 'spec')
    sp_plugins_copy = sp_plugins_spec['initContainers'].find { |c| c['name'] == 'copy-image-assets' }
    raise 'global runAsUser=2000 must fall back to runAsGroup=2000 on web wait-for-migration and preserve plugins Pod runAsGroup=10001 on copy-image-assets' unless sp_web_wait.dig('securityContext', 'runAsUser') == 2000 &&
      sp_web_wait.dig('securityContext', 'runAsGroup') == 2000 &&
      sp_plugins_spec.dig('securityContext', 'runAsUser') == 2000 &&
      sp_plugins_spec.dig('securityContext', 'runAsGroup') == 10001 &&
      sp_plugins_copy.dig('securityContext', 'runAsUser') == 2000 &&
      sp_plugins_copy.dig('securityContext', 'runAsGroup') == 10001
    raise 'global podAnnotations must merge beneath workload podAnnotations' unless sp_web_dep.dig('spec', 'template', 'metadata', 'annotations', 'global.io/team') == 'platform' &&
      sp_web_dep.dig('spec', 'template', 'metadata', 'annotations', 'override.io/key') == 'web'

    sp_mig_job = sec_prop_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    raise 'global podAnnotations missing on migration Job' unless sp_mig_job.dig('spec', 'template', 'metadata', 'annotations', 'global.io/team') == 'platform'
    (sp_mig_job.dig('spec', 'template', 'spec', 'initContainers') + sp_mig_job.dig('spec', 'template', 'spec', 'containers')).each do |mc|
      raise "migration/#{mc['name']} did not inherit global runAsUser/runAsGroup=2000: #{mc['securityContext']}" unless mc.dig('securityContext', 'runAsUser') == 2000 && mc.dig('securityContext', 'runAsGroup') == 2000
    end
    sp_lc_job = sec_prop_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
    raise 'rustfs-lifecycle Job did not inherit global podAnnotations or UID/GID 2000' unless sp_lc_job.dig('spec', 'template', 'metadata', 'annotations', 'global.io/team') == 'platform' &&
      sp_lc_job.dig('spec', 'template', 'spec', 'containers', 0, 'securityContext', 'runAsUser') == 2000 &&
      sp_lc_job.dig('spec', 'template', 'spec', 'containers', 0, 'securityContext', 'runAsGroup') == 2000

    sp_ch = sec_prop_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    sp_ch_init_sc = sp_ch.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext')
    raise "ClickHouse copy-posthog-assets missing UID/GID 2000 or seccompProfile: #{sp_ch_init_sc}" unless sp_ch_init_sc['runAsUser'] == 2000 &&
      sp_ch_init_sc['runAsGroup'] == 2000 &&
      sp_ch_init_sc['seccompProfile'] == { 'type' => 'RuntimeDefault' }
    raise 'ClickHouse podAnnotations / extraVolumes / extraVolumeMounts failed' unless sp_ch.dig('spec', 'annotations', 'global.io/team') == 'platform' &&
      sp_ch.dig('spec', 'annotations', 'ch.io/role') == 'analytics' &&
      sp_ch.dig('spec', 'annotations', 'override.io/key') == 'ch' &&
      sp_ch.dig('spec', 'annotations', 'checksum/posthog-assets') &&
      sp_ch.dig('spec', 'podTemplate', 'volumes').any? { |v| v['name'] == 'ch-ca' } &&
      sp_ch.dig('spec', 'containerTemplate', 'volumeMounts').any? { |m| m['name'] == 'ch-ca' && m['mountPath'] == '/etc/ssl/corp' }

    sp_defrag_pod = sec_prop_docs.find { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }.dig('spec', 'jobTemplate', 'spec', 'template')
    raise 'etcd-defrag must inherit global scheduling, podAnnotations, and UID/GID' unless sp_defrag_pod.dig('metadata', 'annotations', 'global.io/team') == 'platform' &&
      sp_defrag_pod.dig('spec', 'nodeSelector') == { 'kubernetes.io/os' => 'linux' } &&
      sp_defrag_pod.dig('spec', 'containers', 0, 'securityContext', 'runAsUser') == 2000 &&
      sp_defrag_pod.dig('spec', 'containers', 0, 'securityContext', 'runAsGroup') == 2000

    sec_prop_docs.select { |d| d['kind'] == 'KafkaNodePool' }.each do |pool|
      raise "KafkaNodePool #{pool.dig('metadata', 'name')} missing seccompProfile RuntimeDefault" unless pool.dig('spec', 'template', 'pod', 'securityContext', 'seccompProfile') == { 'type' => 'RuntimeDefault' }
    end
    sp_kafka = sec_prop_docs.find { |d| d['kind'] == 'Kafka' }
    %w[entityOperator cruiseControl kafkaExporter].each do |helper|
      raise "Kafka #{helper} missing seccompProfile RuntimeDefault" unless sp_kafka.dig('spec', helper, 'template', 'pod', 'securityContext', 'seccompProfile') == { 'type' => 'RuntimeDefault' }
    end

    # Global podSecurityContext null entries strip literal nulls from Pod securityContext while preserving safe non-root UID defaults on USER-root helper/migration containers (OpenShift uses security.omitFixedUidGid: true).
    null_uid_docs = render({
      'podSecurityContext' => { 'runAsUser' => nil, 'runAsGroup' => nil },
      'etcd' => { 'defrag' => { 'enabled' => true } }
    })
    raise 'global runAsUser: null must preserve safe non-root 65534 on etcd-defrag' unless null_uid_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'containers', 0, 'securityContext', 'runAsUser') == 65534
    raise 'global runAsUser: null must preserve safe non-root 65534 on copy-posthog-assets' unless null_uid_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext', 'runAsUser') == 65534
    null_mig_job = null_uid_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    raise 'global runAsUser: null must preserve safe non-root 10001 on migrate-postgres' unless null_mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.dig('securityContext', 'runAsUser') == 10001
    raise 'posthog.mergeDict must strip literal nulls from base podSecurityContext on web and migration Pods' if find_dep(null_uid_docs, 'web').dig('spec', 'template', 'spec', 'securityContext').key?('runAsUser') ||
      null_mig_job.dig('spec', 'template', 'spec', 'securityContext').key?('runAsUser')

    # F3. External PostgreSQL TLS for Temporal, bracketed IPv6 stripping, feature/profile hygiene, and non-root/probe hardening.
    pg_tls_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => {
        'enabled' => false,
        'external' => {
          'host' => 'rds.example.internal',
          'port' => 5432,
          'user' => 'pgadmin',
          'tls' => true,
          'tlsDisableHostVerification' => true,
          'tlsServerName' => 'rds.example.internal',
          'tlsCaFile' => '/etc/ssl/rds-ca.pem'
        }
      },
      'redis' => { 'enabled' => false, 'external' => { 'host' => '[fd00::1]', 'port' => 6379 } }
    })
    pg_tls_temp_env = container_env(find_dep(pg_tls_docs, 'temporal'))
    expected_tls_env = {
      'POSTGRES_TLS_ENABLED' => 'true',
      'POSTGRES_TLS_DISABLE_HOST_VERIFICATION' => 'true',
      'POSTGRES_TLS_SERVER_NAME' => 'rds.example.internal',
      'POSTGRES_TLS_CA_FILE' => '/etc/ssl/rds-ca.pem',
      'SQL_TLS_ENABLED' => 'true',
      'SQL_HOST_VERIFICATION' => 'false',
      'SQL_HOST_NAME' => 'rds.example.internal',
      'SQL_CA' => '/etc/ssl/rds-ca.pem'
    }
    expected_tls_env.each do |k, v|
      raise "temporal missing external PG TLS env #{k}=#{v}, got #{env_value(pg_tls_temp_env, k).inspect}" unless env_value(pg_tls_temp_env, k) == v
    end
    pg_tls_web_env = container_env(find_dep(pg_tls_docs, 'web'))
    raise 'bracketed IPv6 redis.external.host must keep [fd00::1] in both DATA_WAREHOUSE_REDIS_HOST and REDIS_URL' unless env_value(pg_tls_web_env, 'DATA_WAREHOUSE_REDIS_HOST') == '[fd00::1]' &&
      env_value(pg_tls_web_env, 'REDIS_URL') == 'redis://[fd00::1]:6379/'

    raise 'web must strip SESSION_RECORDING_V2_* when sessionReplay is disabled' if min_web_env.any? { |e| e['name'].start_with?('SESSION_RECORDING_V2_') }

    cb_env = container_env(find_dep(default_docs, 'celery-beat'))
    %w[OBJECT_STORAGE_ENDPOINT OBJECT_STORAGE_SECRET_ACCESS_KEY BROWSERLESS_URL DATAWAREHOUSE_BUCKET RECORDING_API_JWT_SECRET CLICKHOUSE_APP_PASSWORD INTERNAL_REQUEST_TOKEN].each do |k|
      raise "celery-beat minimal profile must omit #{k}" if cb_env.any? { |e| e['name'] == k }
    end
    raise 'celery-beat missing read-only ClickHouse dict_reader config' unless env_value(cb_env, 'CLICKHOUSE_DATABASE') == 'posthog' &&
      env_value(cb_env, 'CLICKHOUSE_HOST') == 'clickhouse-query' &&
      env_value(cb_env, 'CLICKHOUSE_SECURE') == 'false' &&
      env_value(cb_env, 'CLICKHOUSE_VERIFY') == 'false' &&
      env_value(cb_env, 'CLICKHOUSE_USER') == 'dict_reader' &&
      cb_env.include?({ 'name' => 'CLICKHOUSE_PASSWORD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CLICKHOUSE_DICT_READER_PASSWORD' } } })
    %w[celery-worker celery-beat temporal-django-worker warehouse-load-worker].each do |dw|
      psc = find_dep(default_docs, dw).dig('spec', 'template', 'spec', 'securityContext')
      raise "#{dw} must run non-root 10001:10001: #{psc}" unless psc['runAsNonRoot'] == true && psc['runAsUser'] == 10001 && psc['runAsGroup'] == 10001
    end
    %w[celery-worker temporal-django-worker].each do |wk|
      lp = find_dep(default_docs, wk).dig('spec', 'template', 'spec', 'containers', 0, 'livenessProbe')
      raise "#{wk} missing conservative /metrics:8001 livenessProbe: #{lp}" unless lp == { 'httpGet' => { 'path' => '/metrics', 'port' => 8001 }, 'periodSeconds' => 30, 'timeoutSeconds' => 5, 'failureThreshold' => 6 }
    end
    cymbal_dep = find_dep(default_docs, 'cymbal')
    cymbal_env = container_env(cymbal_dep)
    raise 'cymbal must omit unused MAXMIND_DB_PATH, PERSONS_URL, and copy-image-assets' if cymbal_env.any? { |e| %w[MAXMIND_DB_PATH PERSONS_URL].include?(e['name']) } ||
      cymbal_dep.dig('spec', 'template', 'spec', 'initContainers').any? { |c| c['name'] == 'copy-image-assets' }
    %w[ingestion-ai ingestion-analytics-processor ingestion-heatmaps-processor ingestion-warnings-processor ingestion-sessionreplay recording-api feature-flags hypercache-server].each do |svc|
      raise "#{svc} must omit unread OBJECT_STORAGE_FORCE_PATH_STYLE" if container_env(find_dep(default_docs, svc)).any? { |e| e['name'] == 'OBJECT_STORAGE_FORCE_PATH_STYLE' }
    end

    # F4. Runtime reliability & hardening: redis --save "", etcd 65534:65534, 5 new ClickHouse system log TTLs, clickhouse-operator-ready password, Rust/Go startupProbes, migration non-root 10001/65534.
    def_redis_args = find_dep(default_docs, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "redis must disable RDB snapshots via --save '': #{def_redis_args}" unless def_redis_args.each_cons(2).any? { |a, b| a == '--save' && b == '' }
    etcd_pod_sc = find_dep(default_docs, 'etcd').dig('spec', 'template', 'spec', 'securityContext')
    raise "etcd must run non-root 65534:65534 with fsGroup 65534: #{etcd_pod_sc}" unless etcd_pod_sc['runAsNonRoot'] == true &&
      etcd_pod_sc['runAsUser'] == 65534 && etcd_pod_sc['runAsGroup'] == 65534 && etcd_pod_sc['fsGroup'] == 65534
    xml_with_doc(default_srv_xml_str) do |default_srv_xml|
      %w[query_metric_log background_schedule_pool_log delta_lake_metadata_log iceberg_metadata_log instrumentation_trace_log].each do |tbl|
        raise "ClickHouse server.xml missing daily partition or TTL on #{tbl}" unless REXML::XPath.first(default_srv_xml, "//#{tbl}/partition_by")&.text == 'toYYYYMMDD(event_date)' &&
          REXML::XPath.first(default_srv_xml, "//#{tbl}/ttl")&.text&.include?('INTERVAL 7 DAY')
      end
    end
    ch_op_ready = default_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'clickhouse-operator-ready' }
    raise 'clickhouse-operator-ready must not receive CLICKHOUSE_APP_PASSWORD (least privilege)' if Array(ch_op_ready['env']).any? { |e| e['name'] == 'CLICKHOUSE_APP_PASSWORD' }
    %w[capture capture-ai capture-logs replay-capture cymbal cymbal-resolution cymbal-notifications livestream personhog-leader].each do |svc|
      raise "#{svc} missing startupProbe" unless find_dep(default_docs, svc).dig('spec', 'template', 'spec', 'containers', 0, 'startupProbe')
    end
    %w[migrate-postgres migrate-clickhouse migrate-persons-async].each do |step|
      sc = default_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == step }.fetch('securityContext')
      raise "#{step} must run non-root 10001:10001: #{sc}" unless sc['runAsNonRoot'] == true && sc['runAsUser'] == 10001 && sc['runAsGroup'] == 10001
    end
    %w[migrate-cyclotron migrate-behavioral-cohorts].each do |step|
      raise "#{step} must run non-root 65534:65534" unless default_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == step }.dig('securityContext', 'runAsUser') == 65534
    end

    # F5. Raw IPv6 postgres.external.host IS allowed when temporal.enabled=false.
    ipv6_pg_no_temp = render({ 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => '[fd00::1]' } }, 'temporal' => { 'enabled' => false, 'external' => { 'host' => 'ext-temp' } } })
    raise 'bracketed IPv6 postgres.external.host must strip brackets in PGHOST' unless env_value(container_env(find_dep(ipv6_pg_no_temp, 'web')), 'PGHOST') == 'fd00::1'

    # ---------------------------------------------------------------------------
    # Part G: Round-7 Fixes & Architectural Patches
    # ---------------------------------------------------------------------------

    # G1. runAsUser: null WITHOUT runAsGroup: null must NEVER emit runAsGroup: 0 (root GID) and must preserve non-root UID/GID defaults on USER-root helper/init containers.
    uid_only_null = render({
      'podSecurityContext' => { 'runAsUser' => nil },
      'etcd' => { 'defrag' => { 'enabled' => true } },
      'workloads' => { 'capture' => { 'podSecurityContext' => { 'runAsUser' => nil } } }
    })
    [
      find_dep(uid_only_null, 'web').dig('spec', 'template', 'spec', 'initContainers', 0, 'securityContext'),
      find_dep(uid_only_null, 'capture').dig('spec', 'template', 'spec', 'initContainers', 0, 'securityContext'),
      uid_only_null.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext'),
      uid_only_null.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'containers', 0, 'securityContext'),
      uid_only_null.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }['securityContext'],
      uid_only_null.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template', 'spec', 'containers', 0, 'securityContext')
    ].each do |sc|
      raise "runAsUser: null emitted root runAsGroup: 0: #{sc}" if sc['runAsGroup'] == 0
      raise "runAsUser: null dropped valid non-root runAsUser: #{sc}" unless sc['runAsUser'].is_a?(Integer) && sc['runAsUser'] > 0
      raise "runAsUser: null dropped valid non-root runAsGroup: #{sc}" unless sc['runAsGroup'].is_a?(Integer) && sc['runAsGroup'] > 0
    end

    # G2. clickhouse.deltaKernelEnabled: null, maxMemoryUsage external spill clamp, backgroundPoolSize mutation pool clamp, s3queue_log & crash_log TTLs.
    ch_r7_docs = render({
      'clickhouse' => {
        'deltaKernelEnabled' => nil,
        'resources' => { 'limits' => { 'memory' => '16Gi' } },
        'settings' => { 'maxMemoryUsage' => 2_147_483_648, 'backgroundPoolSize' => 1 }
      }
    })
    ch_r7_cm = ch_r7_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    xml_with_doc(ch_r7_cm['clickhouse--users.xml']) do |ch_r7_usr|
      raise 'deltaKernelEnabled: null should render allow_delta_kernel_rs=0' unless REXML::XPath.first(ch_r7_usr, '//profiles/default/allow_delta_kernel_rs')&.text == '0'
      raise 'lowered maxMemoryUsage must clamp external spill <= maxMemoryUsage/2' unless REXML::XPath.first(ch_r7_usr, '//profiles/default/max_memory_usage')&.text == '2147483648' &&
        REXML::XPath.first(ch_r7_usr, '//profiles/default/max_bytes_before_external_group_by')&.text == '1073741824' &&
        REXML::XPath.first(ch_r7_usr, '//profiles/default/max_bytes_before_external_sort')&.text == '1073741824'
    end
    xml_with_doc(ch_r7_cm['clickhouse--server.xml']) do |ch_r7_srv|
      raise 'backgroundPoolSize=1 must clamp mutation/optimize/lower-merge free entries' unless REXML::XPath.first(ch_r7_srv, '//merge_tree/number_of_free_entries_in_pool_to_execute_mutation')&.text == '0' &&
        REXML::XPath.first(ch_r7_srv, '//merge_tree/number_of_free_entries_in_pool_to_execute_optimize_entire_partition')&.text == '0' &&
        REXML::XPath.first(ch_r7_srv, '//merge_tree/number_of_free_entries_in_pool_to_lower_max_size_of_merge')&.text == '1'
    end
    xml_with_doc(default_srv_xml_str) do |default_srv_xml|
      %w[s3queue_log crash_log].each do |tbl|
        raise "ClickHouse server.xml missing daily partition or TTL on #{tbl}" unless REXML::XPath.first(default_srv_xml, "//#{tbl}/partition_by")&.text == 'toYYYYMMDD(event_date)' &&
          REXML::XPath.first(default_srv_xml, "//#{tbl}/ttl")&.text&.include?('INTERVAL 7 DAY')
      end
    end

    # G3. Explicit PDB on HPA minReplicas=1, redis/valkey no env: null, celery-beat minReadySeconds=15, default revisionHistoryLimit=3.
    %w[redis valkey].each do |ds|
      c = find_dep(default_docs, ds).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{ds} must omit empty env instead of emitting env: null" if c.key?('env')
    end
    raise 'celery-beat must set minReadySeconds=15' unless find_dep(default_docs, 'celery-beat').dig('spec', 'minReadySeconds') == 15
    raise 'Deployments must default revisionHistoryLimit to 3' unless find_dep(default_docs, 'web').dig('spec', 'revisionHistoryLimit') == 3 &&
      find_dep(default_docs, 'postgres-db').dig('spec', 'revisionHistoryLimit') == 3

    # G4. postgres.external.tls=false must not leak tlsServerName/tlsCaFile; valkey [fd00::1] stays bracketed; deploymentAnnotations, revisionHistoryLimit, keeper/defrag/lifecycle/caddy-proxy overrides.
    r7_ops_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'deploymentAnnotations' => { 'reloader.stakater.com/auto' => 'true', 'team.io/tier' => 'global' },
      'revisionHistoryLimit' => 5,
      'podAnnotations' => { 'global.io/mesh' => 'on' },
      'postgres' => {
        'enabled' => false,
        'external' => { 'host' => 'pg.internal', 'tls' => false, 'tlsServerName' => 'pg.internal', 'tlsCaFile' => '/etc/ssl/ca.pem' }
      },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => '[fd00::1]' } },
      'caddy-proxy' => {
        'service' => { 'type' => 'LoadBalancer', 'externalTrafficPolicy' => 'Local', 'loadBalancerClass' => 'service.k8s.aws/nlb' }
      },
      'keeper' => { 'podAnnotations' => { 'sidecar.istio.io/inject' => 'false' } },
      'etcd' => { 'defrag' => { 'enabled' => true, 'podAnnotations' => { 'sidecar.istio.io/inject' => 'false' } } },
      'rustfs' => {
        'lifecycle' => {
          'podAnnotations' => { 'sidecar.istio.io/inject' => 'false' },
          'nodeSelector' => { 'pool' => 'ops' },
          'tolerations' => [{ 'key' => 'ops', 'operator' => 'Exists' }],
          'priorityClassName' => 'ops-prio'
        }
      },
      'workloads' => {
        'web' => {
          'deploymentAnnotations' => { 'team.io/tier' => 'web' },
          'revisionHistoryLimit' => nil,
          'autoscaling' => { 'enabled' => true, 'minReplicas' => 1, 'maxReplicas' => 4 },
          'podDisruptionBudget' => { 'maxUnavailable' => 1 }
        },
        'etcd' => { 'podAnnotations' => { 'etcd.io/pool' => 'core' } }
      }
    })
    r7_temp_env = container_env(find_dep(r7_ops_docs, 'temporal'))
    %w[POSTGRES_TLS_SERVER_NAME POSTGRES_TLS_CA_FILE SQL_HOST_NAME SQL_CA].each do |k|
      raise "postgres.external.tls=false leaked #{k}=#{env_value(r7_temp_env, k).inspect}" unless env_value(r7_temp_env, k) == ''
    end
    raise 'IPv6 valkey.external.host must expand to redis(s)://[ip]:port/ in CDP_VALKEY_HOST for ioredis' unless env_value(container_env(find_dep(r7_ops_docs, 'plugins')), 'CDP_VALKEY_HOST') == 'redis://[fd00::1]:6379/'
    raise 'explicit PDB on HPA minReplicas=1 must render PodDisruptionBudget' unless r7_ops_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }
    r7_web_dep = find_dep(r7_ops_docs, 'web')
    raise 'deploymentAnnotations merge failed on web' unless r7_web_dep.dig('metadata', 'annotations') == { 'reloader.stakater.com/auto' => 'true', 'team.io/tier' => 'web' }
    raise 'workloads.web.revisionHistoryLimit: null must omit revisionHistoryLimit' if r7_web_dep.fetch('spec').key?('revisionHistoryLimit')
    raise 'global revisionHistoryLimit=5 failed on capture/etcd' unless find_dep(r7_ops_docs, 'capture').dig('spec', 'revisionHistoryLimit') == 5 &&
      find_dep(r7_ops_docs, 'etcd').dig('spec', 'revisionHistoryLimit') == 5 &&
      find_dep(r7_ops_docs, 'etcd').dig('metadata', 'annotations', 'reloader.stakater.com/auto') == 'true'
    raise 'KeeperCluster annotations merge failed' unless r7_ops_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'annotations') == { 'global.io/mesh' => 'on', 'sidecar.istio.io/inject' => 'false' }
    r7_defrag_ann = r7_ops_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'metadata', 'annotations')
    raise "etcd-defrag podAnnotations merge failed: #{r7_defrag_ann}" unless r7_defrag_ann == { 'global.io/mesh' => 'on', 'sidecar.istio.io/inject' => 'false' }
    r7_lc_pod = r7_ops_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template')
    raise 'rustfs-lifecycle podAnnotations/scheduling overrides failed' unless r7_lc_pod.dig('metadata', 'annotations') == { 'global.io/mesh' => 'on', 'sidecar.istio.io/inject' => 'false' } &&
      r7_lc_pod.dig('spec', 'nodeSelector') == { 'pool' => 'ops' } &&
      r7_lc_pod.dig('spec', 'tolerations') == [{ 'key' => 'ops', 'operator' => 'Exists' }] &&
      r7_lc_pod.dig('spec', 'priorityClassName') == 'ops-prio'
    r7_caddy_svc = r7_ops_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }
    raise 'caddy-proxy Service externalTrafficPolicy/loadBalancerClass failed' unless r7_caddy_svc.dig('spec', 'externalTrafficPolicy') == 'Local' &&
      r7_caddy_svc.dig('spec', 'loadBalancerClass') == 'service.k8s.aws/nlb'

    # G5. Unsetting inherited global deploymentAnnotations and podAnnotations via explicit null overrides.
    unset_ann_docs = render({
      'deploymentAnnotations' => { 'reloader.stakater.com/auto' => 'true', 'keep.io/dep' => '1' },
      'podAnnotations' => { 'global.io/mesh' => 'on', 'keep.io/pod' => '1' },
      'etcd' => { 'defrag' => { 'enabled' => true, 'podAnnotations' => { 'global.io/mesh' => nil } } },
      'rustfs' => { 'lifecycle' => { 'podAnnotations' => { 'global.io/mesh' => nil } } },
      'clickhouse' => { 'podAnnotations' => { 'global.io/mesh' => nil } },
      'keeper' => { 'podAnnotations' => { 'global.io/mesh' => nil } },
      'migration' => { 'podAnnotations' => { 'global.io/mesh' => nil } },
      'workloads' => {
        'web' => {
          'deploymentAnnotations' => { 'reloader.stakater.com/auto' => nil },
          'podAnnotations' => { 'global.io/mesh' => nil }
        }
      }
    })
    raise 'null deploymentAnnotations override failed to unset global key' unless find_dep(unset_ann_docs, 'web').dig('metadata', 'annotations') == { 'keep.io/dep' => '1' }
    raise 'null podAnnotations override failed on web' if find_dep(unset_ann_docs, 'web').dig('spec', 'template', 'metadata', 'annotations').key?('global.io/mesh')
    raise 'null podAnnotations override dropped sibling global key on web' unless find_dep(unset_ann_docs, 'web').dig('spec', 'template', 'metadata', 'annotations', 'keep.io/pod') == '1'
    raise 'null podAnnotations override failed on ClickHouseCluster' if unset_ann_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations').key?('global.io/mesh')
    raise 'null podAnnotations override failed on KeeperCluster' unless unset_ann_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'annotations') == { 'keep.io/pod' => '1' }
    raise 'null podAnnotations override failed on migration Job' unless unset_ann_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'metadata', 'annotations') == { 'keep.io/pod' => '1' }
    raise 'null podAnnotations override failed on rustfs-lifecycle Job' unless unset_ann_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template', 'metadata', 'annotations') == { 'keep.io/pod' => '1' }
    raise 'null podAnnotations override failed on etcd-defrag CronJob' unless unset_ann_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'metadata', 'annotations') == { 'keep.io/pod' => '1' }

    # G6. NOTES KafkaTopic rename guidance.
    raise 'NOTES.txt missing KafkaTopic reinstall/rename guidance' unless default_notes.include?('delete leftover KafkaTopics')

    # ---------------------------------------------------------------------------
    # Part H: Round-8..12 Fixes & Architectural Patches
    # ---------------------------------------------------------------------------

    # H1. cymbal-resolution-headless DNS pool, gRPC appProtocol (kubernetes.io/h2c), personhog-leader & personhog-router-leader Downward API POD_NAME, warehouse-load-worker least-privilege profile.
    raise 'cymbal must target cymbal-resolution-headless for DNS endpoint pooling' unless env_value(cymbal_env, 'CYMBAL_REMOTE_RESOLUTION_HOST') == 'cymbal-resolution-headless'
    cym_hl_svc = default_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'cymbal-resolution-headless' }
    raise 'Service/cymbal-resolution-headless must be headless (clusterIP: None) with h2c appProtocol' unless cym_hl_svc &&
      cym_hl_svc.dig('spec', 'clusterIP') == 'None' &&
      cym_hl_svc.dig('spec', 'ports').any? { |p| p['port'] == 50061 && p['appProtocol'] == 'kubernetes.io/h2c' }
    {
      'cymbal-resolution' => 50061,
      'cymbal-resolution-headless' => 50061,
      'ingestion-analytics-processor' => 6739,
      'ingestion-heatmaps-processor' => 6739,
      'ingestion-warnings-processor' => 6739,
      'personhog-identity' => 50055,
      'personhog-leader' => 50053,
      'personhog-replica' => 50051,
      'personhog-router' => 50052,
      'personhog-router-leader' => 50054,
      'temporal' => 7233
    }.each do |svc_name, grpc_port|
      svc = default_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == svc_name }
      port_def = svc&.dig('spec', 'ports')&.find { |p| p['port'] == grpc_port }
      raise "#{svc_name}:#{grpc_port} missing appProtocol=kubernetes.io/h2c: #{port_def}" unless port_def && port_def['appProtocol'] == 'kubernetes.io/h2c'
    end
    %w[personhog-leader personhog-router-leader].each do |svc_name|
      svc_env = container_env(find_dep(default_docs, svc_name))
      raise "#{svc_name} must inject POD_NAME via Downward API metadata.name" unless svc_env.include?({
        'name' => 'POD_NAME',
        'valueFrom' => { 'fieldRef' => { 'fieldPath' => 'metadata.name' } }
      })
    end
    caller_workflow_jwts = %w[
      CDP_LIQUID_VALIDATE_JWT_SECRET WORKFLOWS_CANCEL_JWT_SECRET WORKFLOWS_RESCHEDULE_JWT_SECRET
      WORKFLOWS_STEP_RESUME_JWT_SECRET WORKFLOWS_TRANSACTIONAL_EMAIL_JWT_SECRET
    ]
    verifier_workflow_jwts = %w[
      CONVERSATIONS_TICKETS_JWT_SECRET CUSTOMER_ANALYTICS_ACCOUNTS_JWT_SECRET TASKS_CREATE_JWT_SECRET
      WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET WORKFLOW_CLASSIFY_JWT_SECRET WORKFLOW_MESSAGE_OPT_OUT_JWT_SECRET
      WORKFLOW_SCOUT_RUN_JWT_SECRET WORKFLOW_SLACK_DM_TEAM_MEMBER_JWT_SECRET WORKFLOW_VISION_REQUEST_JWT_SECRET
    ]
    all_workflow_jwts = caller_workflow_jwts + verifier_workflow_jwts
    staging_s3_endpoints = %w[
      DATA_DELETION_STAGING_S3_ENDPOINT DICTIONARY_STAGING_S3_ENDPOINT
      IDENTITY_MATCHING_S3_ENDPOINT NOTEBOOKS_FRAME_STORE_S3_ENDPOINT
    ]

    wh_load_env = container_env(find_dep(default_docs, 'warehouse-load-worker'))
    (
      %w[
        BROWSERLESS_TOKEN HEATMAP_BROWSERLESS_TOKEN BROWSERLESS_CDP_URL RECORDING_API_JWT_SECRET INTERNAL_REQUEST_TOKEN
        LIVESTREAM_AUTHORIZATION_SIGNING_KEYS BATCH_EXPORT_INTERNAL_STAGING_BUCKET BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT BATCH_EXPORT_OBJECT_STORAGE_REGION
        BATCH_EXPORT_WORKFLOWS_API_URL CAPTURE_INTERNAL_URL CAPTURE_AI_INTERNAL_URL CAPTURE_REPLAY_INTERNAL_URL
        METRICS_RECORDING_RULES_INGEST_URL AI_BLOB_S3_BUCKET AI_BLOB_S3_PREFIX
      ] + staging_s3_endpoints + all_workflow_jwts
    ).each do |k|
      raise "warehouse-load-worker must omit unnecessary #{k}" if wh_load_env.any? { |e| e['name'] == k }
    end

    expected_app_urls = {
      'AI_BLOB_S3_BUCKET' => 'ai-blobs',
      'AI_BLOB_S3_PREFIX' => 'aio/',
      'CAPTURE_INTERNAL_URL' => 'http://capture:3000',
      'CAPTURE_AI_INTERNAL_URL' => 'http://capture-ai:3000',
      'CAPTURE_REPLAY_INTERNAL_URL' => 'http://replay-capture:3000',
      'BATCH_EXPORT_INTERNAL_STAGING_BUCKET' => 'posthog',
      'BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT' => 'http://rustfs-storage:19000',
      'BATCH_EXPORT_OBJECT_STORAGE_REGION' => 'us-east-1',
      'BATCH_EXPORT_WORKFLOWS_API_URL' => 'http://plugins:6738',
      'DATA_DELETION_STAGING_S3_ENDPOINT' => 'http://rustfs-storage:19000',
      'DICTIONARY_STAGING_S3_ENDPOINT' => 'http://rustfs-storage:19000',
      'IDENTITY_MATCHING_S3_ENDPOINT' => 'http://rustfs-storage:19000',
      'METRICS_RECORDING_RULES_INGEST_URL' => 'http://capture-logs:4318',
      'NOTEBOOKS_FRAME_STORE_S3_ENDPOINT' => 'http://rustfs-storage:19000'
    }
    %w[web celery-worker temporal-django-worker].each do |w|
      w_env = container_env(find_dep(default_docs, w))
      expected_app_urls.each do |k, v|
        raise "#{w} missing #{k}=#{v}" unless env_value(w_env, k) == v
      end
      caller_workflow_jwts.each do |jk|
        entry = w_env.find { |e| e['name'] == jk }
        raise "#{w} missing caller JWT #{jk} without optional flag: #{entry}" unless entry&.dig('valueFrom', 'secretKeyRef') == { 'name' => 'arch-runtime', 'key' => jk }
      end
    end
    llma_dep = find_dep(default_docs, 'temporal-worker-llma-evals')
    llma_c = llma_dep.dig('spec', 'template', 'spec', 'containers', 0)
    llma_env = llma_c.fetch('env')
    raise 'temporal-worker-llma-evals args/env/scoping mismatch' unless llma_c['args'] == %w[./bin/temporal-django-worker --task-queue llm-analytics-evals-task-queue] &&
      env_value(llma_env, 'TEMPORAL_USE_SINGLE_TASK_QUEUE') == 'true' &&
      env_value(llma_env, 'TEMPORAL_TASK_QUEUE') == 'llm-analytics-evals-task-queue' &&
      env_value(llma_env, 'TEMPORAL_PRELOAD_ALL_DATA_IMPORT_SOURCES') == 'false' &&
      env_value(llma_env, 'AI_BLOB_S3_BUCKET') == 'ai-blobs' &&
      env_value(llma_env, 'AI_BLOB_S3_PREFIX') == 'aio/' &&
      !llma_env.any? { |e| e['name'].start_with?('BROWSERLESS_', 'HEATMAP_BROWSERLESS_') } &&
      !llma_env.any? { |e| (verifier_workflow_jwts + ['OIDC_RSA_PRIVATE_KEY']).include?(e['name']) }
    default_web_env = container_env(find_dep(default_docs, 'web'))
    raise 'local warehouse BUCKET_URL/BUCKET_PATH must align with DATAWAREHOUSE_BUCKET_DOMAIN/<bucket>' unless env_value(default_web_env, 'DATAWAREHOUSE_BUCKET_DOMAIN') == 'posthog.example.test/data-warehouse' &&
      env_value(default_web_env, 'BUCKET_URL') == 's3://data-warehouse/data-warehouse' &&
      env_value(default_web_env, 'BUCKET_PATH') == 'data-warehouse'
    raise 'web Browserless env/secret mismatch' unless env_value(default_web_env, 'BROWSERLESS_CDP_URL') == 'ws://browserless:3000' &&
      env_value(default_web_env, 'HEATMAP_BROWSERLESS_URL') == 'http://browserless:3000' &&
      env_value(default_web_env, 'HEATMAP_BROWSERLESS_SCREENSHOT_COOKIES_ENABLED') == 'false' &&
      default_web_env.include?({ 'name' => 'BROWSERLESS_TOKEN', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'BROWSERLESS_SECRET' } } }) &&
      default_web_env.include?({ 'name' => 'HEATMAP_BROWSERLESS_TOKEN', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'BROWSERLESS_SECRET' } } })
    verifier_workflow_jwts.each do |jk|
      w_entry = default_web_env.find { |e| e['name'] == jk }
      raise "web missing verifier JWT #{jk}: #{w_entry}" unless w_entry&.dig('valueFrom', 'secretKeyRef') == { 'name' => 'arch-runtime', 'key' => jk }
      %w[celery-worker temporal-django-worker].each do |wk|
        raise "#{wk} must omit web-only verifier JWT #{jk}" if container_env(find_dep(default_docs, wk)).any? { |e| e['name'] == jk }
      end
    end
    default_beat_env = container_env(find_dep(default_docs, 'celery-beat'))
    (all_workflow_jwts + staging_s3_endpoints + %w[AI_BLOB_S3_BUCKET AI_BLOB_S3_PREFIX]).each do |k|
      raise "celery-beat minimal profile must omit #{k}" if default_beat_env.any? { |e| e['name'] == k }
    end

    plugins_env = container_env(find_dep(default_docs, 'plugins'))
    raise 'plugins missing CAPTURE_INTERNAL_URL/CAPTURE_AI_INTERNAL_URL/FEATURE_FLAGS_SERVICE_URL' unless env_value(plugins_env, 'CAPTURE_INTERNAL_URL') == 'http://capture:3000/capture' &&
      env_value(plugins_env, 'CAPTURE_AI_INTERNAL_URL') == 'http://capture-ai:3000' &&
      env_value(plugins_env, 'FEATURE_FLAGS_SERVICE_URL') == 'http://feature-flags:3001'
    raise 'plugins missing CDP_EMAIL_TRACKING_URL/TEMPORAL_HOST/TEMPORAL_PORT' unless env_value(plugins_env, 'CDP_EMAIL_TRACKING_URL') == 'https://posthog.example.test' &&
      env_value(plugins_env, 'TEMPORAL_HOST') == 'temporal' &&
      env_value(plugins_env, 'TEMPORAL_PORT') == '7233'
    raise 'plugins missing S3 attachment store or Valkey pools' unless env_value(plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_BUCKET') == 'posthog' &&
      env_value(plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_PREFIX') == 'email-attachments' &&
      env_value(plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == 'http://rustfs-storage:19000' &&
      env_value(plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT') == 'https://posthog.example.test' &&
      env_value(plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_ACCESS_KEY_ID') == 'posthog' &&
      plugins_env.include?({ 'name' => 'CDP_EMAIL_ATTACHMENTS_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY' } } }) &&
      %w[CDP_FREQUENCY_CAP_VALKEY CDP_EMAIL_ATTACHMENTS_VALKEY SES_RATE_LIMITER_VALKEY].all? { |vp|
        env_value(plugins_env, "#{vp}_HOST") == 'valkey' &&
          env_value(plugins_env, "#{vp}_PORT") == '6379' &&
          env_value(plugins_env, "#{vp}_TLS") == 'false'
      }
    all_workflow_jwts.each do |jk|
      p_entry = plugins_env.find { |e| e['name'] == jk }
      raise "plugins missing JWT #{jk} without optional flag: #{p_entry}" unless p_entry&.dig('valueFrom', 'secretKeyRef') == { 'name' => 'arch-runtime', 'key' => jk }
    end
    %w[ingestion-ai ingestion-analytics-processor].each do |svc|
      raise "#{svc} missing CAPTURE_INTERNAL_URL=http://capture:3000/capture" unless env_value(container_env(find_dep(default_docs, svc)), 'CAPTURE_INTERNAL_URL') == 'http://capture:3000/capture'
    end
    analytics_proc_env = container_env(find_dep(default_docs, 'ingestion-analytics-processor'))
    raise 'ingestion-analytics-processor missing ingestion-api/personhog config' unless env_value(analytics_proc_env, 'PLUGIN_SERVER_MODE') == 'ingestion-api' &&
      env_value(analytics_proc_env, 'INGESTION_PIPELINE') == 'analytics' &&
      env_value(analytics_proc_env, 'PERSONHOG_ADDR') == 'personhog-router-leader:50054' &&
      env_value(analytics_proc_env, 'PERSONHOG_IDENTITY_ADDR') == 'personhog-router-leader:50054'
    {
      'ingestion-analytics-main' => %w[events_plugin_ingestion clickhouse-ingestion http://ingestion-analytics-processor:6738],
      'ingestion-analytics-historical' => %w[events_plugin_ingestion_historical clickhouse-ingestion-historical http://ingestion-analytics-processor:6738],
      'ingestion-analytics-overflow' => %w[events_plugin_ingestion_overflow clickhouse-ingestion-overflow http://ingestion-analytics-processor:6738],
      'ingestion-heatmaps-consumer' => %w[heatmaps_ingestion heatmaps_ingestion http://ingestion-heatmaps-processor:6738],
      'ingestion-warnings-consumer' => %w[ingestion-clientwarnings-main-1 ingestion-clientwarnings-main http://ingestion-warnings-processor:6738]
    }.each do |svc, (topic, group, worker_addr)|
      c = find_dep(default_docs, svc).dig('spec', 'template', 'spec', 'containers', 0)
      c_env = c.fetch('env')
      raise "#{svc} missing startupProbe /_liveness:3301 or consumer wiring" unless c.dig('startupProbe', 'httpGet') == { 'path' => '/_liveness', 'port' => 3301 } &&
        env_value(c_env, 'INGESTION_CONSUMER_CONSUME_TOPIC') == topic &&
        env_value(c_env, 'INGESTION_CONSUMER_GROUP_ID') == group &&
        env_value(c_env, 'WORKER_ADDRESSES') == worker_addr &&
        env_value(c_env, 'CONSUMER_PARTITION_BUDGET_EVENTS') == '10000' &&
        env_value(c_env, 'CONSUMER_IN_FLIGHT_EVENTS') == '100000'
    end
    raise 'ingestion-logs missing SITE_URL' unless env_value(container_env(find_dep(default_docs, 'ingestion-logs')), 'SITE_URL') == 'https://posthog.example.test'

    rast_dep = find_dep(default_docs, 'recording-rasterizer')
    rast_pod = rast_dep.dig('spec', 'template', 'spec')
    rast_container = rast_pod.fetch('containers').first
    rast_env = container_env(rast_dep)
    raise 'recording-rasterizer bundled config/volumes/UID/replicas/seccomp mismatch' unless rast_dep.dig('spec', 'replicas') == 0 &&
      rast_pod.dig('securityContext', 'seccompProfile', 'type') == 'RuntimeDefault' &&
      rast_container.dig('securityContext', 'seccompProfile').nil? &&
      env_value(rast_env, 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == 'http://rustfs-storage:19000' &&
      env_value(rast_env, 'RECORDING_API_BASE_URL') == 'http://recording-api:6738' &&
      env_value(rast_env, 'TEMPORAL_TASK_QUEUE') == 'rasterization-task-queue' &&
      env_value(rast_env, 'RASTERIZER_USE_PROXY') == 'false' &&
      env_value(rast_env, 'TMPDIR') == '/tmp' &&
      rast_env.include?({ 'name' => 'TEMPORAL_SECRET_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'SECRET_KEY' } } }) &&
      !rast_env.any? { |e| e['name'] == 'NODE_OPTIONS' } &&
      rast_pod.dig('securityContext', 'runAsUser') == 10001 &&
      rast_pod.fetch('volumes').any? { |v| v['name'] == 'tmp' && v.dig('emptyDir', 'sizeLimit') == '1Gi' } &&
      rast_pod.fetch('volumes').any? { |v| v['name'] == 'dshm' && v.dig('emptyDir', 'sizeLimit') == '512Mi' }
    rast_opt_in_dep = find_dep(render({
      'workloads' => {
        'recording-rasterizer' => {
          'replicas' => 1,
          'securityContext' => {
            'seccompProfile' => {
              'type' => 'Localhost',
              'localhostProfile' => 'profiles/chromium-userns.json'
            }
          },
          'env' => { 'RASTERIZER_USE_PROXY' => 'true', 'HTTPS_PROXY' => 'http://127.0.0.1:4750' }
        }
      }
    }), 'recording-rasterizer')
    rast_opt_in_pod = rast_opt_in_dep.dig('spec', 'template', 'spec')
    rast_opt_in_env = container_env(rast_opt_in_dep)
    raise 'recording-rasterizer opt-in/seccomp/proxy override failed' unless rast_opt_in_dep.dig('spec', 'replicas') == 1 &&
      rast_opt_in_pod.dig('securityContext', 'seccompProfile', 'type') == 'RuntimeDefault' &&
      rast_opt_in_pod.fetch('containers').first.dig('securityContext', 'seccompProfile') == {
        'type' => 'Localhost',
        'localhostProfile' => 'profiles/chromium-userns.json'
      } &&
      env_value(rast_opt_in_env, 'RASTERIZER_USE_PROXY') == 'true' &&
      env_value(rast_opt_in_env, 'HTTPS_PROXY') == 'http://127.0.0.1:4750'

    sched_env = container_env(find_dep(default_docs, 'cdp-hogflow-scheduler'))
    raise 'cdp-hogflow-scheduler config mismatch' unless env_value(sched_env, 'PLUGIN_SERVER_MODE') == 'cdp-hogflow-scheduler' &&
      env_value(sched_env, 'INTERNAL_API_BASE_URL') == 'http://web:8000' &&
      env_value(sched_env, 'NODE_OPTIONS') == '--max-old-space-size=614' &&
      sched_env.include?({ 'name' => 'INTERNAL_API_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'INTERNAL_API_SECRET' } } })

    matcher_env = container_env(find_dep(default_docs, 'cdp-hogflow-matcher'))
    raise 'cdp-hogflow-matcher config mismatch' unless env_value(matcher_env, 'PLUGIN_SERVER_MODE') == 'cdp-hogflow-subscription-matcher' &&
      env_value(matcher_env, 'PERSONHOG_ENABLED') == 'true' &&
      env_value(matcher_env, 'CAPTURE_INTERNAL_URL') == 'http://capture:3000/capture' &&
      env_value(matcher_env, 'NODE_OPTIONS') == '--max-old-space-size=1228' &&
      matcher_env.include?({ 'name' => 'CYCLOTRON_NODE_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CYCLOTRON_NODE_DATABASE_URL' } } })

    cap_logs_dep = find_dep(default_docs, 'capture-logs')
    cap_logs_c = cap_logs_dep.dig('spec', 'template', 'spec', 'containers', 0)
    raise 'capture-logs missing 10 MiB producer cap or /tmp 64Mi emptyDir' unless env_value(cap_logs_c.fetch('env'), 'KAFKA_PRODUCER_MESSAGE_MAX_BYTES') == '10485760' &&
      cap_logs_c.dig('securityContext', 'readOnlyRootFilesystem') == true &&
      cap_logs_dep.dig('spec', 'template', 'spec', 'volumes').any? { |v| v['name'] == 'tmp' && v.dig('emptyDir', 'sizeLimit') == '64Mi' } &&
      cap_logs_c.fetch('volumeMounts').any? { |m| m['name'] == 'tmp' && m['mountPath'] == '/tmp' }

    raise 'browserless missing TIMEOUT=180000' unless env_value(container_env(find_dep(default_docs, 'browserless')), 'TIMEOUT') == '180000'

    capture_block = caddyfile[/@capture\s*\{(.*?)\}/m, 1].to_s
    %w[/track /track/ /track/* /engage /engage/ /engage/*].each do |legacy_path|
      raise "Caddyfile @capture missing legacy SDK route #{legacy_path}" unless capture_block.include?("path #{legacy_path}\n")
    end
    flags_block = caddyfile[/@flags\s*\{(.*?)\}/m, 1].to_s
    %w[/decide /decide/ /decide/*].each do |legacy_path|
      raise "Caddyfile @flags missing legacy SDK route #{legacy_path}" unless flags_block.include?("path #{legacy_path}\n")
    end
    ff_secret_entry = container_env(find_dep(default_docs, 'feature-flags')).find { |e| e['name'] == 'SECRET_KEY' }
    raise "feature-flags missing SECRET_KEY secretKeyRef: #{ff_secret_entry}" unless ff_secret_entry&.dig('valueFrom', 'secretKeyRef', 'key') == 'SECRET_KEY' &&
      !ff_secret_entry.dig('valueFrom', 'secretKeyRef', 'name').to_s.empty?

    ext_batch_docs = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.example.test/',
          'region' => 'eu-west-1',
          'useWorkloadIdentity' => true,
          'buckets' => { 'general' => 'custom-stage' }
        }
      }
    })
    ext_batch_web_env = container_env(find_dep(ext_batch_docs, 'web'))
    raise 'external S3 BATCH_EXPORT_OBJECT_STORAGE_* normalization mismatch' unless env_value(ext_batch_web_env, 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.example.test/' &&
      env_value(ext_batch_web_env, 'BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT') == 'https://s3.example.test' &&
      env_value(ext_batch_web_env, 'BATCH_EXPORT_OBJECT_STORAGE_REGION') == 'eu-west-1' &&
      env_value(ext_batch_web_env, 'BATCH_EXPORT_INTERNAL_STAGING_BUCKET') == 'custom-stage' &&
      env_value(ext_batch_web_env, 'NOTEBOOKS_FRAME_STORE_S3_ENDPOINT') == 'https://s3.example.test' &&
      env_value(ext_batch_web_env, 'IDENTITY_MATCHING_S3_ENDPOINT') == '' &&
      env_value(ext_batch_web_env, 'DICTIONARY_STAGING_S3_ENDPOINT') == '' &&
      env_value(ext_batch_web_env, 'DATA_DELETION_STAGING_S3_ENDPOINT') == ''

    ext_static_s3_docs = render({
      'auth' => { 'existingSecret' => 'ext' },
      'features' => { 'dataWarehouse' => { 'enabled' => false }, 'browserless' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.example.test/',
          'accessKey' => 'static-ak',
          'useWorkloadIdentity' => false
        }
      },
      'workloads' => {
        'plugins' => { 'secretEnv' => { 'WORKFLOWS_CANCEL_JWT_SECRET' => 'CUSTOM_KEY' } }
      }
    })
    ext_static_web_env = container_env(find_dep(ext_static_s3_docs, 'web'))
    staging_s3_endpoints.each do |ep_key|
      raise "external static-cred S3 #{ep_key} must trim trailing slash" unless env_value(ext_static_web_env, ep_key) == 'https://s3.example.test'
    end
    raise 'web must omit BROWSERLESS_*/HEATMAP_BROWSERLESS_* when browserless is disabled' if ext_static_web_env.any? { |e| e['name'].start_with?('BROWSERLESS_', 'HEATMAP_BROWSERLESS_') }
    ext_plugins_env = container_env(find_dep(ext_static_s3_docs, 'plugins'))
    raise 'user secretEnv override under auth.existingSecret must NOT attach optional=true' unless ext_plugins_env.include?({
      'name' => 'WORKFLOWS_CANCEL_JWT_SECRET',
      'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext', 'key' => 'CUSTOM_KEY' } }
    }) && ext_plugins_env.include?({
      'name' => 'WORKFLOWS_RESCHEDULE_JWT_SECRET',
      'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext', 'key' => 'WORKFLOWS_RESCHEDULE_JWT_SECRET', 'optional' => true } }
    })
    raise 'external non-AWS S3 must preserve trimmed path-style endpoints' unless env_value(ext_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == 'https://s3.example.test' &&
      env_value(ext_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT') == 'https://s3.example.test' &&
      env_value(container_env(find_dep(ext_static_s3_docs, 'recording-rasterizer')), 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == 'https://s3.example.test' &&
      env_value(container_env(find_dep(ext_static_s3_docs, 'feature-flags')), 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.example.test' &&
      env_value(container_env(find_dep(ext_static_s3_docs, 'hypercache-server')), 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.example.test' &&
      env_value(container_env(find_dep(ext_static_s3_docs, 'ingestion-ai')), 'AI_BLOB_S3_ENDPOINT') == 'https://s3.example.test'

    ext_aws_static_docs = render({
      'auth' => { 'existingSecret' => 'ext' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'valkey' => {
        'enabled' => false,
        'external' => { 'host' => 'valkey-plain.internal', 'port' => 6380, 'tls' => false, 'passwordSecretKey' => 'VK_PW' }
      },
      'workloads' => {
        'plugins' => {
          'env' => {
            'CDP_FREQUENCY_CAP_VALKEY_HOST' => nil,
            'SES_RATE_LIMITER_VALKEY_PASSWORD' => nil
          }
        }
      },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.ap-northeast-2.amazonaws.com/',
          'publicEndpoint' => 'https://cdn.example.test/',
          'region' => 'ap-northeast-2',
          'forcePathStyle' => false,
          'accessKeySecretKey' => 'S3_ACCESS_KEY',
          'useWorkloadIdentity' => false
        }
      }
    })
    ext_aws_plg_env = container_env(find_dep(ext_aws_static_docs, 'plugins'))
    ext_aws_rast_env = container_env(find_dep(ext_aws_static_docs, 'recording-rasterizer'))
    raise 'AWS virtual-hosted + CDN publicEndpoint / accessKeySecretKey / Valkey pool unset mismatch' unless env_value(ext_aws_plg_env, 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == '' &&
      env_value(ext_aws_plg_env, 'CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT') == 'https://cdn.example.test' &&
      env_value(ext_aws_rast_env, 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_static_docs, 'feature-flags')), 'OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_static_docs, 'hypercache-server')), 'OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_static_docs, 'ingestion-ai')), 'AI_BLOB_S3_ENDPOINT') == '' &&
      ext_aws_plg_env.include?({ 'name' => 'CDP_EMAIL_ATTACHMENTS_S3_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext', 'key' => 'S3_ACCESS_KEY' } } }) &&
      ext_aws_rast_env.include?({ 'name' => 'AWS_ACCESS_KEY_ID', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext', 'key' => 'S3_ACCESS_KEY' } } }) &&
      env_value(ext_aws_plg_env, 'CDP_VALKEY_TLS') == 'false' &&
      %w[CDP_VALKEY_PASSWORD CDP_EMAIL_ATTACHMENTS_VALKEY_PASSWORD].all? { |vk|
        ext_aws_plg_env.include?({ 'name' => vk, 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext', 'key' => 'VK_PW' } } })
      } &&
      !ext_aws_plg_env.any? { |e| %w[CDP_FREQUENCY_CAP_VALKEY_HOST CDP_FREQUENCY_CAP_VALKEY_PASSWORD SES_RATE_LIMITER_VALKEY_PASSWORD].include?(e['name']) }

    ext_aws_path_style_docs = render({
      'auth' => { 'existingSecret' => 'ext' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.cn-north-1.amazonaws.com.cn/',
          'forcePathStyle' => true,
          'accessKey' => 'static-ak',
          'useWorkloadIdentity' => false
        }
      }
    })
    raise 'forcePathStyle=true on AWS S3 must retain trimmed path-style endpoints' unless env_value(container_env(find_dep(ext_aws_path_style_docs, 'plugins')), 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == 'https://s3.cn-north-1.amazonaws.com.cn' &&
      env_value(container_env(find_dep(ext_aws_path_style_docs, 'recording-rasterizer')), 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == 'https://s3.cn-north-1.amazonaws.com.cn' &&
      env_value(container_env(find_dep(ext_aws_path_style_docs, 'feature-flags')), 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.cn-north-1.amazonaws.com.cn' &&
      env_value(container_env(find_dep(ext_aws_path_style_docs, 'hypercache-server')), 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.cn-north-1.amazonaws.com.cn' &&
      env_value(container_env(find_dep(ext_aws_path_style_docs, 'ingestion-ai')), 'AI_BLOB_S3_ENDPOINT') == 'https://s3.cn-north-1.amazonaws.com.cn'

    ext_aws_cn_vh_docs = render({
      'auth' => { 'existingSecret' => 'ext' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.cn-north-1.amazonaws.com.cn/',
          'publicEndpoint' => 'https://s3.cn-north-1.amazonaws.com.cn/',
          'forcePathStyle' => false,
          'accessKey' => 'static-ak',
          'useWorkloadIdentity' => false
        }
      }
    })
    raise 'AWS China virtual-hosted S3 (including AWS publicEndpoint) must collapse to empty string' unless env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'plugins')), 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'plugins')), 'CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'recording-rasterizer')), 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'feature-flags')), 'OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'hypercache-server')), 'OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(container_env(find_dep(ext_aws_cn_vh_docs, 'ingestion-ai')), 'AI_BLOB_S3_ENDPOINT') == ''

    features_off_docs = render({
      'features' => {
        'sessionReplay' => { 'enabled' => false },
        'aiEvents' => { 'enabled' => false },
        'logsMetricsTraces' => { 'enabled' => false }
      }
    })
    %w[web celery-worker temporal-django-worker].each do |w|
      w_env = container_env(find_dep(features_off_docs, w))
      %w[CAPTURE_REPLAY_INTERNAL_URL CAPTURE_AI_INTERNAL_URL METRICS_RECORDING_RULES_INGEST_URL].each do |k|
        raise "#{w} must omit #{k} when backing feature is disabled" if w_env.any? { |e| e['name'] == k }
      end
      raise "#{w} must keep CAPTURE_INTERNAL_URL when optional features are disabled" unless env_value(w_env, 'CAPTURE_INTERNAL_URL') == 'http://capture:3000'
      raise "#{w} must keep BATCH_EXPORT_WORKFLOWS_API_URL when optional features are disabled" unless env_value(w_env, 'BATCH_EXPORT_WORKFLOWS_API_URL') == 'http://plugins:6738'
    end

    # H2. Probes (strict timeoutSeconds < periodSeconds globally, startupProbe on all personhog-* & hypercache-server, etcd defrag headroom, Temporal native grpc probe) and data-service security hardening.
    default_docs.select { |d| d['kind'] == 'Deployment' }.each do |dep|
      c = dep.dig('spec', 'template', 'spec', 'containers', 0)
      %w[startupProbe readinessProbe livenessProbe].each do |pk|
        pr = c[pk]
        next unless pr
        period = pr['periodSeconds'] || 10
        timeout = pr['timeoutSeconds'] || 1
        raise "#{dep.dig('metadata', 'name')}.#{pk} must keep timeoutSeconds (#{timeout}) < periodSeconds (#{period})" unless timeout < period
      end
    end
    %w[
      hypercache-server personhog-changelog-relay personhog-identity personhog-leader
      personhog-publisher personhog-replica personhog-router personhog-router-leader personhog-writer
    ].each do |svc|
      c = find_dep(default_docs, svc).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{svc} missing startupProbe" unless c['startupProbe']
      raise "#{svc} must omit redundant livenessProbe.initialDelaySeconds when startupProbe is present" if c.dig('livenessProbe', 'initialDelaySeconds')
    end
    raise 'etcd readinessProbe/livenessProbe failure budgets must exceed 60s etcd-defrag timeout' unless etcd_c.dig('readinessProbe', 'failureThreshold') >= 7 &&
      etcd_c.dig('livenessProbe', 'failureThreshold') >= 6
    temp_c = find_dep(default_docs, 'temporal').dig('spec', 'template', 'spec', 'containers', 0)
    %w[startupProbe readinessProbe livenessProbe].each do |pk|
      raise "temporal #{pk} must use native grpc WorkflowService probe" unless temp_c.dig(pk, 'grpc') == { 'port' => 7233, 'service' => 'temporal.api.workflowservice.v1.WorkflowService' }
    end
    vk_dep = find_dep(default_docs, 'valkey')
    raise 'valkey must run non-root 999:1000' unless vk_dep.dig('spec', 'template', 'spec', 'securityContext', 'runAsNonRoot') == true &&
      vk_dep.dig('spec', 'template', 'spec', 'securityContext', 'runAsUser') == 999 &&
      vk_dep.dig('spec', 'template', 'spec', 'securityContext', 'runAsGroup') == 1000

    # H3. ClickHouse/Keeper preserve Operator podTemplate.securityContext defaults, Kafka podAnnotations (+ null unset), Strimzi CR labels, nodeSelector: null, topologySpreadConstraints labelSelector: null.
    %w[ClickHouseCluster KeeperCluster].each do |kind|
      cr = default_docs.find { |d| d['kind'] == kind }
      raise "#{kind} must omit podTemplate.securityContext so ClickHouse Operator 0.0.7 built-in PodSecurityContext defaults are preserved" if cr.dig('spec', 'podTemplate').key?('securityContext')
    end
    r8_docs = render({
      'nodeSelector' => nil,
      'podAnnotations' => { 'global.io/mesh' => 'on', 'keep.io/kf' => '1' },
      'etcd' => { 'defrag' => { 'enabled' => true } },
      'workloads' => {
        'web' => {
          'topologySpreadConstraints' => [{ 'maxSkew' => 1, 'topologyKey' => 'topology.kubernetes.io/zone', 'whenUnsatisfiable' => 'ScheduleAnyway', 'labelSelector' => nil }]
        }
      },
      'kafka' => {
        'brokers' => {
          'replicas' => 2,
          'podAnnotations' => { 'global.io/mesh' => nil, 'pool.io/role' => 'broker' },
          'topologySpreadConstraints' => [{ 'maxSkew' => 1, 'topologyKey' => 'topology.kubernetes.io/zone', 'whenUnsatisfiable' => 'ScheduleAnyway', 'labelSelector' => nil }]
        },
        'cruiseControl' => { 'enabled' => true, 'autoRebalance' => true },
        'exporter' => { 'enabled' => true }
      }
    })
    raise 'nodeSelector: null must render {} (not null) on ClickHouseCluster/KeeperCluster/web/etcd-defrag' unless r8_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'nodeSelector') == {} &&
      r8_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'podTemplate', 'nodeSelector') == {} &&
      find_dep(r8_docs, 'web').dig('spec', 'template', 'spec', 'nodeSelector') == {} &&
      r8_docs.find { |d| d['kind'] == 'CronJob' }.dig('spec', 'jobTemplate', 'spec', 'template', 'spec', 'nodeSelector') == {}
    raise 'web topologySpreadConstraints with labelSelector: null must inject default component labelSelector' unless find_dep(r8_docs, 'web').dig('spec', 'template', 'spec', 'topologySpreadConstraints', 0, 'labelSelector') == {
      'matchLabels' => { 'app.kubernetes.io/instance' => 'arch', 'app.kubernetes.io/component' => 'web' }
    }
    r8_broker_pool = r8_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
    r8_ctrl_pool = r8_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-controller' }
    r8_kafka = r8_docs.find { |d| d['kind'] == 'Kafka' }
    raise 'kafka-broker pool podAnnotations merge/null-unset or labelSelector: null injection failed' unless r8_broker_pool.dig('spec', 'template', 'pod', 'metadata', 'annotations') == { 'keep.io/kf' => '1', 'pool.io/role' => 'broker' } &&
      r8_broker_pool.dig('spec', 'template', 'pod', 'topologySpreadConstraints', 0, 'labelSelector') == { 'matchLabels' => { 'strimzi.io/cluster' => 'arch', 'strimzi.io/pool-name' => 'kafka-broker' } }
    raise 'kafka-controller pool and Kafka helper pods must inherit global podAnnotations' unless r8_ctrl_pool.dig('spec', 'template', 'pod', 'metadata', 'annotations') == { 'global.io/mesh' => 'on', 'keep.io/kf' => '1' } &&
      %w[entityOperator cruiseControl kafkaExporter].all? { |h| r8_kafka.dig('spec', h, 'template', 'pod', 'metadata', 'annotations') == { 'global.io/mesh' => 'on', 'keep.io/kf' => '1' } }
    %w[KafkaNodePool KafkaTopic KafkaRebalance].each do |kind|
      cr = r8_docs.find { |d| d['kind'] == kind }
      raise "#{kind} missing standard app.kubernetes.io/{name,instance} labels" unless cr.dig('metadata', 'labels', 'app.kubernetes.io/name') == 'posthog' &&
        cr.dig('metadata', 'labels', 'app.kubernetes.io/instance') == 'arch'
    end

    # H4. Valid HTTPRoute/IPv6 renders & update-posthog-images CLI flag check.
    render({ 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'timeouts' => { 'request' => '0s', 'backendRequest' => '30s' }, 'hostnames' => ['posthog.example.test', '*.posthog.example.test'] }, 'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] } })
    render({ 'redis' => { 'enabled' => false, 'external' => { 'host' => 'fd00::1' } } })
    _out, err, st = Open3.capture3('ruby', File.expand_path('../../../scripts/update-posthog-images.rb', __dir__), '--bogus-flag')
    raise "update-posthog-images.rb must reject unknown CLI flags, got exit=#{st.exitstatus}: #{err}" if st.success? || !err.include?('unexpected arguments')

    # H5. Node.js NODE_OPTIONS auto-tuning, HTTP appProtocol tagging, and ClickHouse/Keeper custom metrics port.
    def_plugins_no = env_value(container_env(find_dep(default_docs, 'plugins')), 'NODE_OPTIONS')
    def_rec_no = env_value(container_env(find_dep(default_docs, 'recording-api')), 'NODE_OPTIONS')
    raise "plugins (4Gi) must auto-derive NODE_OPTIONS=--max-old-space-size=2457, got #{def_plugins_no.inspect}" unless def_plugins_no == '--max-old-space-size=2457'
    raise "recording-api (2Gi) must auto-derive NODE_OPTIONS=--max-old-space-size=1228, got #{def_rec_no.inspect}" unless def_rec_no == '--max-old-space-size=1228'
    node_ov_docs = render({
      'workloads' => {
        'ingestion-analytics-processor' => { 'resources' => { 'limits' => { 'memory' => '16Gi' } } },
        'plugins' => { 'env' => { 'NODE_OPTIONS' => '--max-old-space-size=3072 --dns-result-order=ipv4first' } },
        'recording-api' => { 'env' => { 'NODE_OPTIONS' => '' } },
        'ingestion-logs' => { 'resources' => {} },
        'ingestion-metrics' => { 'resources' => { 'limits' => {} } }
      }
    })
    raise 'ingestion-analytics-processor (16Gi) must lift V8 4GB cap to 9830MB' unless env_value(container_env(find_dep(node_ov_docs, 'ingestion-analytics-processor')), 'NODE_OPTIONS') == '--max-old-space-size=9830'
    raise 'explicit workloads.plugins.env.NODE_OPTIONS must override auto-tuning' unless env_value(container_env(find_dep(node_ov_docs, 'plugins')), 'NODE_OPTIONS') == '--max-old-space-size=3072 --dns-result-order=ipv4first'
    raise 'explicit empty workloads.recording-api.env.NODE_OPTIONS must override auto-tuning' unless env_value(container_env(find_dep(node_ov_docs, 'recording-api')), 'NODE_OPTIONS') == ''
    raise 'ingestion-logs with resources: {} must omit NODE_OPTIONS' if container_env(find_dep(node_ov_docs, 'ingestion-logs')).any? { |e| e['name'] == 'NODE_OPTIONS' }
    raise 'burstable ingestion-metrics with limits: {} must omit NODE_OPTIONS rather than shrinking to requests.memory' if container_env(find_dep(node_ov_docs, 'ingestion-metrics')).any? { |e| e['name'] == 'NODE_OPTIONS' }

    # HTTP vs gRPC vs TCP Service appProtocol tagging.
    {
      'caddy-proxy' => 80,
      'web' => 8000,
      'plugins' => 6738,
      'rustfs-storage' => 19000,
      'temporal' => 9090,
      'clickhouse' => 8123,
      'clickhouse-query' => 8123
    }.each do |svc_name, http_port|
      svc = default_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == svc_name }
      port_def = svc&.dig('spec', 'ports')&.find { |p| p['port'] == http_port }
      raise "#{svc_name}:#{http_port} missing appProtocol=http: #{port_def}" unless port_def && port_def['appProtocol'] == 'http'
    end
    {
      'postgres-db' => 5432,
      'redis' => 6379,
      'valkey' => 6379,
      'etcd' => 2379,
      'clickhouse' => 9000
    }.each do |svc_name, tcp_port|
      svc = default_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == svc_name }
      port_def = svc&.dig('spec', 'ports')&.find { |p| p['port'] == tcp_port }
      raise "#{svc_name}:#{tcp_port} must not set appProtocol: #{port_def}" if port_def.nil? || port_def.key?('appProtocol')
    end

    custom_prom_docs = render({
      'metrics' => { 'exporters' => { 'enabled' => true } },
      'clickhouse' => { 'settings' => { 'extraConfig' => { 'prometheus' => { 'port' => 9364 } } } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 9365 } } }
    })
    ch_mport = custom_prom_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').find { |p| p['name'] == 'metrics' }
    kp_mport = custom_prom_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' }.dig('spec', 'ports').find { |p| p['name'] == 'metrics' }
    raise "Custom ClickHouse/Keeper metrics ports must render with appProtocol=http: #{ch_mport}, #{kp_mport}" unless ch_mport['port'] == 9364 && ch_mport['appProtocol'] == 'http' && kp_mport['port'] == 9365 && kp_mport['appProtocol'] == 'http'

    # H6. Release length cap, Temporal IPv6 normalization, initSecurityContext runAsUser:null GID leak fix, and POSTHOG_SKIP_MIGRATION_CHECKS.
    render({}, release: 'a' * 31)
    temp_v6_bare = render({ 'temporal' => { 'enabled' => false, 'external' => { 'host' => 'fd00::1' } } })
    temp_v6_brkt = render({ 'temporal' => { 'enabled' => false, 'external' => { 'host' => '[fd00::1]' } } })
    raise 'bare IPv6 temporal.external.host must normalize to [fd00::1]' unless env_value(container_env(find_dep(temp_v6_bare, 'web')), 'TEMPORAL_HOST') == '[fd00::1]'
    raise 'bracketed IPv6 temporal.external.host must stay [fd00::1] without double brackets' unless env_value(container_env(find_dep(temp_v6_brkt, 'web')), 'TEMPORAL_HOST') == '[fd00::1]'
    gid_leak_docs = render({
      'podSecurityContext' => { 'runAsUser' => 2000 },
      'workloads' => { 'web' => { 'podSecurityContext' => { 'runAsUser' => nil } } }
    })
    web_wait_sec = find_dep(gid_leak_docs, 'web').dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-migration' }.fetch('securityContext')
    raise "workloads.web.podSecurityContext.runAsUser:null must restore wait-for-migration non-root defaults without inheriting global UID/GID: #{web_wait_sec}" unless web_wait_sec['runAsUser'] == 65534 && web_wait_sec['runAsGroup'] == 65534 && web_wait_sec['runAsNonRoot'] == true
    raise 'POSTHOG_SKIP_MIGRATION_CHECKS must be overridable via workloads.web.env' unless env_value(container_env(find_dep(render({ 'workloads' => { 'web' => { 'env' => { 'POSTHOG_SKIP_MIGRATION_CHECKS' => '0' } } } }), 'web')), 'POSTHOG_SKIP_MIGRATION_CHECKS') == '0'

    # H7. podSecurityContext precedence, seccompProfile normalization, RE2 escaping, integer rendering, probe null-handler preservation, and README BYO snippet.
    global_psc_docs = render({ 'podSecurityContext' => { 'runAsUser' => 2000, 'runAsGroup' => 2000 } })
    plugins_spec = find_dep(global_psc_docs, 'plugins').dig('spec', 'template', 'spec')
    plugins_copy_sc = plugins_spec['initContainers'].find { |c| c['name'] == 'copy-image-assets' }.fetch('securityContext')
    raise "global podSecurityContext must override plugins Pod defaults: pod=#{plugins_spec['securityContext']} init=#{plugins_copy_sc}" unless plugins_spec.dig('securityContext', 'runAsUser') == 2000 &&
      plugins_spec.dig('securityContext', 'runAsGroup') == 2000 &&
      plugins_copy_sc['runAsUser'] == 2000 &&
      plugins_copy_sc['runAsGroup'] == 2000

    global_null_psc_docs = render({ 'podSecurityContext' => { 'runAsUser' => nil, 'runAsGroup' => nil, 'runAsNonRoot' => nil } })
    plugins_null_pod_sc = find_dep(global_null_psc_docs, 'plugins').dig('spec', 'template', 'spec', 'securityContext')
    valkey_null_pod_sc = find_dep(global_null_psc_docs, 'valkey').dig('spec', 'template', 'spec', 'securityContext')
    etcd_null_pod_sc = find_dep(global_null_psc_docs, 'etcd').dig('spec', 'template', 'spec', 'securityContext')
    celery_null_pod_sc = find_dep(global_null_psc_docs, 'celery-worker').dig('spec', 'template', 'spec', 'securityContext')
    raise "global runAsUser/runAsGroup/runAsNonRoot: null must preserve non-root Pod defaults: plugins=#{plugins_null_pod_sc} valkey=#{valkey_null_pod_sc} etcd=#{etcd_null_pod_sc} celery=#{celery_null_pod_sc}" unless plugins_null_pod_sc['runAsUser'] == 10001 &&
      plugins_null_pod_sc['runAsGroup'] == 10001 &&
      plugins_null_pod_sc['runAsNonRoot'] == true &&
      valkey_null_pod_sc['runAsUser'] == 999 &&
      valkey_null_pod_sc['runAsNonRoot'] == true &&
      etcd_null_pod_sc['runAsUser'] == 65534 &&
      etcd_null_pod_sc['runAsNonRoot'] == true &&
      celery_null_pod_sc['runAsUser'] == 10001 &&
      celery_null_pod_sc['runAsNonRoot'] == true

    nonroot_null_docs = render({
      'podSecurityContext' => { 'runAsNonRoot' => false, 'runAsGroup' => 3000 },
      'workloads' => { 'web' => { 'podSecurityContext' => { 'runAsNonRoot' => nil, 'runAsUser' => 2000 } } }
    })
    web_nr_pod_sc = find_dep(nonroot_null_docs, 'web').dig('spec', 'template', 'spec', 'securityContext')
    web_nr_wait_sc = find_dep(nonroot_null_docs, 'web').dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-migration' }.fetch('securityContext')
    raise "workload runAsNonRoot: null must clear global runAsNonRoot: false on Pod and restore non-root default on initContainer: pod=#{web_nr_pod_sc} init=#{web_nr_wait_sc}" if web_nr_pod_sc.key?('runAsNonRoot') || web_nr_wait_sc['runAsNonRoot'] != true
    raise "workload UID override must preserve explicit global runAsGroup=3000 on Pod and initContainer: pod=#{web_nr_pod_sc} init=#{web_nr_wait_sc}" unless web_nr_pod_sc['runAsGroup'] == 3000 &&
      web_nr_wait_sc['runAsUser'] == 2000 &&
      web_nr_wait_sc['runAsGroup'] == 3000

    seccomp_ov_docs = render({
      'podSecurityContext' => { 'seccompProfile' => { 'type' => 'Localhost', 'localhostProfile' => 'profiles/base.json' } },
      'workloads' => {
        'web' => { 'podSecurityContext' => { 'seccompProfile' => { 'type' => 'RuntimeDefault' } } },
        'capture' => { 'podSecurityContext' => { 'seccompProfile' => { 'type' => 'RuntimeDefault', 'localhostProfile' => nil } } }
      }
    })
    raise 'web RuntimeDefault override must drop inherited localhostProfile' unless find_dep(seccomp_ov_docs, 'web').dig('spec', 'template', 'spec', 'securityContext', 'seccompProfile') == { 'type' => 'RuntimeDefault' }
    raise 'capture RuntimeDefault override with localhostProfile: null must emit clean RuntimeDefault' unless find_dep(seccomp_ov_docs, 'capture').dig('spec', 'template', 'spec', 'securityContext', 'seccompProfile') == { 'type' => 'RuntimeDefault' }
    raise 'unmodified plugins Pod must keep global Localhost seccompProfile' unless find_dep(seccomp_ov_docs, 'plugins').dig('spec', 'template', 'spec', 'securityContext', 'seccompProfile') == { 'type' => 'Localhost', 'localhostProfile' => 'profiles/base.json' }
    raise 'ClickHouse initContainer must keep global Localhost seccompProfile' unless seccomp_ov_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'initContainers', 0, 'securityContext', 'seccompProfile') == { 'type' => 'Localhost', 'localhostProfile' => 'profiles/base.json' }
    raise 'Kafka broker pool must keep global Localhost seccompProfile' unless seccomp_ov_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'securityContext', 'seccompProfile') == { 'type' => 'Localhost', 'localhostProfile' => 'profiles/base.json' }

    re2_docs = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3+corp.example.test:9000',
          'forcePathStyle' => false,
          'useWorkloadIdentity' => true,
          'buckets' => { 'general' => 'bucket+a', 'aiBlobs' => 'ai-blobs', 'replay' => 'replay' }
        }
      }
    })
    ch_cfg_xml = re2_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "server.xml must escape RE2 metacharacters with regexQuoteMeta: #{ch_cfg_xml}" unless ch_cfg_xml.include?('^s3\\+corp\\.example\\.test$') &&
      ch_cfg_xml.include?('^bucket\\+a\\.s3\\+corp\\.example\\.test$')

    big_rep_yaml = render_raw({
      'workloads' => { 'web' => { 'replicas' => 1_000_000, 'terminationGracePeriodSeconds' => 1_000_000 } },
      'kafka' => { 'brokers' => { 'replicas' => 1_000_000 } }
    })
    raise 'large integer replicas/terminationGracePeriodSeconds must render as integer, not scientific notation 1e+06' if big_rep_yaml.include?('1e+06')

    probe_null_docs = render({ 'workloads' => { 'caddy-proxy' => { 'readinessProbe' => { 'tcpSocket' => nil, 'periodSeconds' => 20 } } } })
    caddy_rp = find_dep(probe_null_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0, 'readinessProbe')
    raise "caddy-proxy readinessProbe must preserve httpGet when tcpSocket is null: #{caddy_rp}" unless caddy_rp['httpGet'] == { 'path' => '/_caddy/health', 'port' => 8080 } && caddy_rp['periodSeconds'] == 20

    readme = File.read(File.join(PosthogTestHelper::CHART, 'README.md'))
    byo_section = readme.split('## External / Managed Data Stores & Workload Identity (BYO)', 2)[1]
    byo_yaml = byo_section[/```yaml\n(.*?)\n```/m, 1]
    raise 'Could not extract BYO YAML snippet from charts/posthog/README.md' unless byo_yaml
    byo_docs = render(YAML.safe_load(byo_yaml))
    raise 'README.md BYO example must omit bundled postgres-db and rustfs-storage' if byo_docs.any? { |d| d['kind'] == 'Deployment' && %w[postgres-db rustfs-storage].include?(d.dig('metadata', 'labels', 'app.kubernetes.io/component')) }

    # H8. ClickHouse shards=1 replica name, 2-step readinessProbe, wait-for-kafka decoupling, rustfs proxy bypass, and Round-12 runtime fixes.
    ch_s1 = default_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    ch_s1_copy = ch_s1.dig('spec', 'podTemplate', 'initContainers', 0, 'args', 0)
    raise 'ClickHouse shards=1 copy-posthog-assets must always write <posthog_replica_name> so 1->N shard upgrade reloads cleanly' unless ch_s1_copy.include?('<posthog_replica_name>%s</posthog_replica_name>')
    ch_s1_probe = ch_s1.dig('spec', 'containerTemplate', 'readinessProbe', 'exec', 'command', 2)
    raise 'ClickHouse readinessProbe must project all checks at top level, short-circuit Keeper table traversal, and disable query logging' unless ch_s1_probe.include?('set -- $out') && ch_s1_probe.include?('if [ "$1" = "0" ]') && !ch_s1_probe.include?('FROM (SELECT') && ch_s1_probe.scan('SETTINGS log_queries = 0').length == 2

    csec_docs = render({ 'workloads' => { 'web' => { 'securityContext' => { 'seccompProfile' => { 'type' => 'RuntimeDefault', 'localhostProfile' => 'profiles/x.json' } } } } })
    raise 'container securityContext.seccompProfile must drop localhostProfile when type != Localhost' unless find_dep(csec_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'securityContext', 'seccompProfile') == { 'type' => 'RuntimeDefault' }

    hpa_burst_docs = render({ 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 4, 'targetCPUUtilizationPercentage' => 150 } } } })
    raise 'HPA must allow >100% averageUtilization for burstable Pods' unless hpa_burst_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' }.dig('spec', 'metrics', 0, 'resource', 'target', 'averageUtilization') == 150

    mig_job = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    wait_kafka_c = mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-kafka' }
    raise 'wait-for-kafka must not mount clickhouse--topology.json' if (wait_kafka_c['volumeMounts'] || []).any? { |m| m['subPath'] == 'clickhouse--topology.json' }
    init_buckets_src = File.read(File.join(PosthogTestHelper::CHART, 'modules/rustfs/init-buckets.py'))
    raise 'init-buckets.py must clear proxy env vars before creating boto3 S3 client' unless init_buckets_src.include?('"HTTP_PROXY"') && init_buckets_src.include?('os.environ["NO_PROXY"] = "*"')

    # ClickHouse existingStateSecret scalar quoting (e.g. "12345", "true").
    %w[12345 true].each do |scalar_name|
      ch_num_docs = render({ 'clickhouse' => { 'existingStateSecret' => scalar_name } })
      ch_num_cr = ch_num_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
      ext_ref = ch_num_cr.dig('spec', 'externalSecret', 'name')
      pw_ref = ch_num_cr.dig('spec', 'settings', 'defaultUserPassword', 'secret', 'name')
      raise "clickhouse.existingStateSecret=#{scalar_name} must render as String, got #{ext_ref.inspect}/#{pw_ref.inspect}" unless ext_ref == scalar_name && pw_ref == scalar_name
    end

    # runAsUser=0 without runAsNonRoot=true must never synthesize runAsNonRoot=true + runAsUser=0 on initContainers.
    web_root_docs = render({ 'workloads' => { 'web' => { 'podSecurityContext' => { 'runAsUser' => 0 } } } })
    web_root_wait_sc = find_dep(web_root_docs, 'web').dig('spec', 'template', 'spec', 'initContainers', 0, 'securityContext')
    raise "web wait-for-migration must not combine runAsNonRoot=true with runAsUser=0: #{web_root_wait_sc}" unless web_root_wait_sc['runAsUser'] == 0 && !web_root_wait_sc['runAsNonRoot']
    mig_root_docs = render({ 'migration' => { 'podSecurityContext' => { 'runAsUser' => 0 } } })
    mig_root_job = mig_root_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    (mig_root_job.dig('spec', 'template', 'spec', 'initContainers') + mig_root_job.dig('spec', 'template', 'spec', 'containers')).each do |c|
      sc = c['securityContext'] || {}
      raise "migration #{c['name']} must not combine runAsNonRoot=true with runAsUser=0: #{sc}" if sc['runAsUser'] == 0 && sc['runAsNonRoot'] == true
    end
    render({ 'podSecurityContext' => { 'runAsNonRoot' => false, 'runAsUser' => 0 } })

    # User extraVolumeMount named "assets" without subPath must not crash posthog.mountedAssets.
    render({ 'workloads' => { 'browserless' => { 'extraVolumes' => [{ 'name' => 'assets', 'emptyDir' => {} }], 'extraVolumeMounts' => [{ 'name' => 'assets', 'mountPath' => '/mnt/assets' }] } } })

    # External Redis & Valkey bare IPv6 literals use RFC 3986 URL/bracket forms across Node, Rust, and Django.
    ipv6_docs = render({
      'redis' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::1', 'port' => 6379, 'tls' => false, 'urlSecretKey' => '' } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::2', 'port' => 6379, 'tls' => false, 'passwordSecretKey' => '' } }
    })
    env_map = ->(dep_name) { (find_dep(ipv6_docs, dep_name).dig('spec', 'template', 'spec', 'containers', 0, 'env') || []).each_with_object({}) { |e, h| h[e['name']] = e['value'] } }
    pl_env = env_map.call('plugins')
    rec_env = env_map.call('recording-api')
    ff_env = env_map.call('feature-flags')
    web_env = env_map.call('web')
    raise "plugins IPv6 Redis/Valkey wiring wrong: #{pl_env.slice('REDIS_URL', 'CDP_REDIS_HOST', 'CDP_REDIS_PORT', 'CDP_VALKEY_HOST')}" unless pl_env['REDIS_URL'] == 'redis://[2001:db8::1]:6379/' &&
      pl_env['CDP_REDIS_HOST'] == '' && !pl_env.key?('CDP_REDIS_PORT') && pl_env['CDP_VALKEY_HOST'] == 'redis://[2001:db8::2]:6379/'
    raise "recording-api IPv6 Redis wiring wrong: #{rec_env.slice('SESSION_RECORDING_API_REDIS_HOST', 'SESSION_RECORDING_API_REDIS_PORT')}" unless rec_env['SESSION_RECORDING_API_REDIS_HOST'] == 'redis://[2001:db8::1]:6379/' &&
      !rec_env.key?('SESSION_RECORDING_API_REDIS_PORT')
    raise "feature-flags IPv6 cookieless host must be bracketed: #{ff_env.slice('COOKIELESS_REDIS_HOST', 'COOKIELESS_DISABLED')}" unless ff_env['COOKIELESS_REDIS_HOST'] == '[2001:db8::1]' && !ff_env.key?('COOKIELESS_DISABLED')
    raise "web IPv6 must bracket both REDIS_URL and DATA_WAREHOUSE_REDIS_HOST for redis-py: #{web_env.slice('REDIS_URL', 'DATA_WAREHOUSE_REDIS_HOST')}" unless web_env['REDIS_URL'] == 'redis://[2001:db8::1]:6379/' && web_env['DATA_WAREHOUSE_REDIS_HOST'] == '[2001:db8::1]'

    # rustfs-lifecycle Job activeDeadlineSeconds is decoupled from migration.timeoutSeconds.
    lc_t1 = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
    lc_t2 = render({ 'migration' => { 'timeoutSeconds' => 7200 } }).find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
    raise 'rustfs-lifecycle Job name and activeDeadlineSeconds must stay invariant when migration.timeoutSeconds changes' unless lc_t1.dig('metadata', 'name') == lc_t2.dig('metadata', 'name') &&
      lc_t1.dig('spec', 'activeDeadlineSeconds') == 1500 && lc_t2.dig('spec', 'activeDeadlineSeconds') == 1500

    # ClickHouse remote_url_allow_hosts lowercases uppercase hosts and skips virtual-hosted bucket regexes for IPv4 endpoints.
    upper_s3_xml = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://S3.US-EAST-1.amazonaws.com', 'forcePathStyle' => false, 'useWorkloadIdentity' => true } }
    }).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "server.xml must lowercase uppercase S3 host: #{upper_s3_xml}" unless upper_s3_xml.include?('^s3\\.us-east-1\\.amazonaws\\.com$') && !upper_s3_xml.include?('US-EAST-1')
    ipv4_s3_xml = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://192.0.2.10:9000', 'forcePathStyle' => false, 'useWorkloadIdentity' => true } }
    }).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "server.xml must not synthesize virtual-hosted IPv4 regexes: #{ipv4_s3_xml}" unless ipv4_s3_xml.include?('^192\\.0\\.2\\.10$') && !ipv4_s3_xml.include?('^posthog\\.192\\.0\\.2\\.10$')

    # personhog-etcd-init mounts ConfigMap script, guards non-object JSON, logs partial fatal HTTP errors, and closes HTTPError responses.
    ph_etcd_ctr = mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'personhog-etcd-init' }
    raise "personhog-etcd-init must run mounted script from assets ConfigMap: #{ph_etcd_ctr}" unless ph_etcd_ctr['command'] == ['python', '/opt/posthog/personhog-etcd-init.py'] &&
      ph_etcd_ctr.fetch('volumeMounts').any? { |m| m['name'] == 'assets' && m['subPath'] == 'personhog--etcd-init.py' }
    ph_etcd_src = ctx[:default_cm].fetch('personhog--etcd-init.py')
    raise 'personhog-etcd-init must guard non-object JSON, log partial fatal errors, and close HTTPError' unless ph_etcd_src.include?('isinstance(current, dict)') &&
      ph_etcd_src.include?('partial fatal errors') && ph_etcd_src.include?('error.close()')
    ph_chk_out, ph_chk_err, ph_chk_st = Open3.capture3('python3', '-c', 'import ast, sys; ast.parse(sys.stdin.read())', stdin_data: ph_etcd_src)
    raise "personhog-etcd-init Python syntax error: #{ph_chk_out}#{ph_chk_err}" unless ph_chk_st.success?

    # metrics.exporters.enabled=false + serviceMonitor.enabled=true omits ClickHouse/Keeper/Kafka exporter monitors (keeping app/etcd/temporal and kafkaExporter monitors), and PDB maxUnavailable=0 stays 0.
    no_exp_sm_docs = render({
      'metrics' => { 'exporters' => { 'enabled' => false }, 'serviceMonitor' => { 'enabled' => true } },
      'kafka' => { 'exporter' => { 'enabled' => true } },
      'workloads' => { 'web' => { 'replicas' => 2, 'podDisruptionBudget' => { 'maxUnavailable' => 0 } } }
    })
    no_exp_sms = no_exp_sm_docs.select { |d| d['kind'] == 'ServiceMonitor' }.map { |d| d.dig('metadata', 'name') }
    no_exp_pms = no_exp_sm_docs.select { |d| d['kind'] == 'PodMonitor' }.map { |d| d.dig('metadata', 'name') }
    raise "exporters.enabled=false must omit clickhouse/keeper ServiceMonitors and kafka PodMonitor: sms=#{no_exp_sms} pms=#{no_exp_pms}" if no_exp_sms.include?('arch-clickhouse') ||
      no_exp_sms.include?('arch-clickhouse-keeper') ||
      no_exp_pms.include?('arch-kafka') ||
      !no_exp_sms.include?('arch-web') ||
      !no_exp_pms.include?('arch-kafka-exporter')
    web_pdb0 = no_exp_sm_docs.find { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }
    raise "PDB maxUnavailable=0 must not be overwritten to 1: #{web_pdb0}" unless web_pdb0&.dig('spec', 'maxUnavailable') == 0

    # Round-5 self-hosted fixes: cymbal-notifications, cdp-data-warehouse-events, 10 MiB Node producer caps, Caddyfile :8081/:8080 route hygiene, AWS IRSA region + regionless S3 allowlist.
    cn_dep = find_dep(default_docs, 'cymbal-notifications')
    cn_env = container_env(cn_dep)
    raise 'cymbal-notifications SA/env/secret mismatch' unless cn_dep.dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait' &&
      env_value(cn_env, 'CYMBAL_MODE') == 'notifications' &&
      env_value(cn_env, 'TEMPORAL_NAMESPACE') == 'default' &&
      env_value(cn_env, 'TEMPORAL_INSECURE') == 'true' &&
      env_value(cn_env, 'TEMPORAL_HOST') == 'temporal' &&
      env_value(cn_env, 'TEMPORAL_PORT') == '7233' &&
      env_value(cn_env, 'ERROR_TRACKING_LIFECYCLE_TASK_QUEUE') == 'general-purpose-task-queue' &&
      env_value(cn_env, 'ERROR_TRACKING_NOTIFICATIONS_RATE_LIMIT_REDIS_URL') == 'redis://redis:6379/' &&
      cn_env.include?({ 'name' => 'TEMPORAL_SECRET_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'SECRET_KEY' } } })

    ext_rd_cn_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.ext', 'tls' => true, 'urlSecretKey' => 'EXT_REDIS_URL' } }
    })
    ext_cn_env = container_env(find_dep(ext_rd_cn_docs, 'cymbal-notifications'))
    raise 'cymbal-notifications external Redis urlSecretKey mismatch' unless ext_cn_env.include?({
      'name' => 'ERROR_TRACKING_NOTIFICATIONS_RATE_LIMIT_REDIS_URL',
      'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'EXT_REDIS_URL' } }
    })

    dw_cdp_dep = find_dep(default_docs, 'cdp-data-warehouse-events')
    dw_cdp_env = container_env(dw_cdp_dep)
    raise 'cdp-data-warehouse-events env/secret mismatch' unless dw_cdp_dep.dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait' &&
      env_value(dw_cdp_env, 'PLUGIN_SERVER_MODE') == 'cdp-data-warehouse-events' &&
      env_value(dw_cdp_env, 'CAPTURE_INTERNAL_URL') == 'http://capture:3000/capture' &&
      env_value(dw_cdp_env, 'INTERNAL_API_BASE_URL') == 'http://web:8000' &&
      dw_cdp_env.include?({ 'name' => 'CYCLOTRON_NODE_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CYCLOTRON_NODE_DATABASE_URL' } } }) &&
      dw_cdp_env.include?({ 'name' => 'INTERNAL_API_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'INTERNAL_API_SECRET' } } })

    node_producer_expectations = {
      'ingestion-ai' => %w[KAFKA_INGESTION_DOWNSTREAM_PRODUCER_MESSAGE_MAX_BYTES KAFKA_INGESTION_UPSTREAM_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-analytics-processor' => %w[KAFKA_INGESTION_DOWNSTREAM_PRODUCER_MESSAGE_MAX_BYTES KAFKA_INGESTION_UPSTREAM_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-heatmaps-processor' => %w[KAFKA_INGESTION_DOWNSTREAM_PRODUCER_MESSAGE_MAX_BYTES KAFKA_INGESTION_UPSTREAM_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-warnings-processor' => %w[KAFKA_INGESTION_DOWNSTREAM_PRODUCER_MESSAGE_MAX_BYTES KAFKA_INGESTION_UPSTREAM_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-error-tracking' => %w[KAFKA_INGESTION_DOWNSTREAM_PRODUCER_MESSAGE_MAX_BYTES KAFKA_INGESTION_UPSTREAM_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-logs' => %w[KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_LOGS_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-traces' => %w[KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_LOGS_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-metrics' => %w[KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_METRICS_PRODUCER_MESSAGE_MAX_BYTES],
      'ingestion-sessionreplay' => %w[KAFKA_INGESTION_SESSIONREPLAY_PRODUCER_MESSAGE_MAX_BYTES],
      'plugins' => %w[KAFKA_WAREHOUSE_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_CYCLOTRON_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES],
      'cdp-hogflow-matcher' => %w[KAFKA_WAREHOUSE_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_CYCLOTRON_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES],
      'cdp-data-warehouse-events' => %w[KAFKA_WAREHOUSE_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_CYCLOTRON_PRODUCER_MESSAGE_MAX_BYTES KAFKA_WARPSTREAM_INGESTION_PRODUCER_MESSAGE_MAX_BYTES]
    }
    node_producer_expectations.each do |svc, keys|
      svc_env = container_env(find_dep(default_docs, svc))
      keys.each do |k|
        raise "#{svc} missing 10 MiB producer cap #{k}=10485760" unless env_value(svc_env, k) == '10485760'
      end
    end

    raise 'Caddyfile :8081 must fail closed without @warehouse-https/@warehouse-ui-https when trustedProxyCIDRs is empty' unless !caddyfile.include?('@warehouse-https') &&
      !caddyfile.include?('@warehouse-ui-https') &&
      caddyfile.include?("@warehouse {\n\t\tpath /data-warehouse/*\n\t\tnot path /data-warehouse/\n\t}")
    raise 'Caddyfile @hypercache must NOT proxy bare GET /surveys without token/api_key' if caddyfile.match?(%r(@hypercache \{\n[^}]*path /surveys))
    %w[@hypercache-surveys-token @hypercache-surveys-apikey @hypercache-surveys-method].each do |matcher|
      raise "Caddyfile missing #{matcher}" unless caddyfile.include?(matcher) && caddyfile.include?("import posthog_proxy #{matcher} hypercache-server:3002")
    end
    raise 'Caddyfile @rustfs-storage must exclude bare bucket roots /data-warehouse/, /posthog/, /ai-blobs/' unless caddyfile.include?("not path /data-warehouse/ /posthog/ /ai-blobs/") &&
      !caddyfile.match?(%r(@rustfs-storage \{\n[^}]*\tpath /data-warehouse\n)) &&
      !caddyfile.match?(%r(@rustfs-storage \{\n[^}]*\tpath /posthog\n)) &&
      !caddyfile.match?(%r(@rustfs-storage \{\n[^}]*\tpath /ai-blobs\n))

    irsa_nodw_docs = render({
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.ap-northeast-2.amazonaws.com',
          'region' => 'ap-northeast-2',
          'forcePathStyle' => false,
          'useWorkloadIdentity' => true
        }
      }
    })
    irsa_nodw_web = container_env(find_dep(irsa_nodw_docs, 'web'))
    raise 'IRSA non-warehouse Django pods must receive AWS_REGION and AWS_DEFAULT_REGION' unless env_value(irsa_nodw_web, 'AWS_REGION') == 'ap-northeast-2' &&
      env_value(irsa_nodw_web, 'AWS_DEFAULT_REGION') == 'ap-northeast-2'
    %w[cymbal cymbal-resolution recording-rasterizer].each do |svc|
      raise "#{svc} missing AWS_REGION" unless env_value(container_env(find_dep(irsa_nodw_docs, svc)), 'AWS_REGION') == 'ap-northeast-2'
    end
    irsa_nodw_xml = irsa_nodw_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "ClickHouse remote_url_allow_hosts must include both regional and global AWS virtual-hosted bucket regexes: #{irsa_nodw_xml}" unless irsa_nodw_xml.include?('^posthog\\.s3\\.ap-northeast-2\\.amazonaws\\.com$') &&
      irsa_nodw_xml.include?('^posthog\\.s3\\.amazonaws\\.com$') &&
      irsa_nodw_xml.include?('^ai-blobs\\.s3\\.amazonaws\\.com$') &&
      irsa_nodw_xml.include?('^posthog-replay\\.s3\\.amazonaws\\.com$')
    cn_allow_xml = ext_aws_cn_vh_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "AWS China virtual-hosted allowlist missing global .amazonaws.com.cn regex: #{cn_allow_xml}" unless cn_allow_xml.include?('^posthog\\.s3\\.cn-north-1\\.amazonaws\\.com\\.cn$') &&
      cn_allow_xml.include?('^posthog\\.s3\\.amazonaws\\.com\\.cn$')

    # Round-6 self-hosted & external-store fixes: PG TLS default serverName, external Temporal namespace/mTLS,
    # static S3 AWS_REGION, aiEvents=false plugins capability groups, IPv6 TLS Valkey, and Caddy :8081 remote_ip guard.
    r6_pg_temp_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal', 'tls' => true } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::9', 'port' => 6380, 'tls' => true } },
      'temporal' => {
        'enabled' => true
      },
      'features' => { 'aiEvents' => { 'enabled' => false } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['private_ranges', '10.0.0.0/8'] },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.eu-west-1.amazonaws.com', 'region' => 'eu-west-1', 'accessKey' => 'minioaccess', 'useWorkloadIdentity' => false } }
    })
    r6_temp_env = container_env(find_dep(r6_pg_temp_docs, 'temporal'))
    raise 'postgres.external.tls=true without tlsServerName must default POSTGRES_TLS_SERVER_NAME and SQL_HOST_NAME to postgres.external.host' unless env_value(r6_temp_env, 'POSTGRES_TLS_SERVER_NAME') == 'pg.internal' &&
      env_value(r6_temp_env, 'SQL_HOST_NAME') == 'pg.internal' &&
      env_value(r6_temp_env, 'SQL_HOST_VERIFICATION') == 'true'
    r6_plugins_env = container_env(find_dep(r6_pg_temp_docs, 'plugins'))
    raise 'IPv6 TLS Valkey must use rediss://[ip]:port/ and features.aiEvents.enabled=false must scope plugins NODEJS_CAPABILITY_GROUPS' unless env_value(r6_plugins_env, 'CDP_VALKEY_HOST') == 'rediss://[2001:db8::9]:6380/' &&
      env_value(r6_plugins_env, 'NODEJS_CAPABILITY_GROUPS') == 'cdp_workflows,realtime_cohorts'
    r6_web_env = container_env(find_dep(r6_pg_temp_docs, 'web'))
    r6_beat_env = container_env(find_dep(r6_pg_temp_docs, 'celery-beat'))
    raise 'static S3 external store must set AWS_REGION and AWS_DEFAULT_REGION on non-beat Django pods' unless env_value(r6_web_env, 'AWS_REGION') == 'eu-west-1' &&
      env_value(r6_web_env, 'AWS_DEFAULT_REGION') == 'eu-west-1' &&
      !r6_beat_env.any? { |e| %w[AWS_REGION AWS_DEFAULT_REGION].include?(e['name']) }
    r6_caddy = render({ 'caddy-proxy' => { 'trustedProxyCIDRs' => ['private_ranges', '10.0.0.0/8'] } }).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    raise 'Caddyfile :8081 missing remote_ip guard when trustedProxyCIDRs set' unless r6_caddy.include?("@warehouse-https {\n\t\tremote_ip private_ranges 10.0.0.0/8\n\t\theader_regexp X-Forwarded-Proto (?i)^\\s*https(?:\\s*,|\\s*$)") &&
      r6_caddy.include?("@warehouse-ui-https {\n\t\tremote_ip private_ranges 10.0.0.0/8\n\t\theader_regexp X-Forwarded-Proto (?i)^\\s*https(?:\\s*,|\\s*$)")

    r6_ext_temp_docs = render({
      'temporal' => {
        'enabled' => false,
        'external' => {
          'host' => 'my-ns.tmprl.cloud',
          'port' => 7233,
          'namespace' => 'my-ns.acct',
          'tls' => true,
          'existingSecret' => 'temporal-tls-sec',
          'clientRootCaSecretKey' => 'CA_PEM',
          'clientCertSecretKey' => 'CERT_PEM',
          'clientKeySecretKey' => 'KEY_PEM'
        }
      }
    }, fast_secrets: false)
    raise 'external temporal must omit bundled temporal Deployment' if r6_ext_temp_docs.any? { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal' }
    r6_cn_env = container_env(find_dep(r6_ext_temp_docs, 'cymbal-notifications'))
    raise 'cymbal-notifications external Temporal TLS/namespace mismatch' unless env_value(r6_cn_env, 'TEMPORAL_NAMESPACE') == 'my-ns.acct' &&
      env_value(r6_cn_env, 'TEMPORAL_INSECURE') == 'false' &&
      !r6_cn_env.any? { |e| e['name'] == 'TEMPORAL_CLIENT_ROOT_CA' } &&
      r6_cn_env.include?({ 'name' => 'TEMPORAL_CLIENT_CERT', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'temporal-tls-sec', 'key' => 'CERT_PEM' } } }) &&
      r6_cn_env.include?({ 'name' => 'TEMPORAL_CLIENT_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'temporal-tls-sec', 'key' => 'KEY_PEM' } } })
    %w[web temporal-django-worker temporal-worker-llma-evals plugins recording-rasterizer].each do |svc|
      s_env = container_env(find_dep(r6_ext_temp_docs, svc))
      raise "#{svc} missing TEMPORAL_NAMESPACE=my-ns.acct" unless env_value(s_env, 'TEMPORAL_NAMESPACE') == 'my-ns.acct'
      [%w[TEMPORAL_CLIENT_ROOT_CA CA_PEM], %w[TEMPORAL_CLIENT_CERT CERT_PEM], %w[TEMPORAL_CLIENT_KEY KEY_PEM]].each do |env_k, sec_k|
        raise "#{svc} missing external Temporal #{env_k}" unless s_env.include?({ 'name' => env_k, 'valueFrom' => { 'secretKeyRef' => { 'name' => 'temporal-tls-sec', 'key' => sec_k } } })
      end
    end
    r6_ts_env = r6_ext_temp_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec', 'containers', 0, 'env')
    raise 'temporal-schedules Job missing external Temporal namespace and mTLS secret refs' unless env_value(r6_ts_env, 'TEMPORAL_NAMESPACE') == 'my-ns.acct' &&
      r6_ts_env.include?({ 'name' => 'TEMPORAL_CLIENT_CERT', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'temporal-tls-sec', 'key' => 'CERT_PEM' } } })

    # Round-7: livestream CORS/proxy/auth/Redis wiring, runtime secret signing key, external NOTES, and AWS global/dualstack/FIPS S3 allow_hosts.
    r7_ls_cfg = YAML.safe_load(ctx[:default_cm].fetch('livestream.yaml'))
    raise "default livestream.yaml mismatch: #{r7_ls_cfg}" unless r7_ls_cfg['cors_allow_origins'] == ['https://posthog.example.test'] &&
      r7_ls_cfg['is_behind_proxy'] == true &&
      r7_ls_cfg['trust_all_proxies'] == true &&
      !r7_ls_cfg.key?('trusted_proxies') &&
      r7_ls_cfg.dig('jwt', 'authorization_url') == 'http://web:8000/api/livestream/authorize/' &&
      r7_ls_cfg['redis'] == { 'address' => 'redis', 'port' => '6379', 'tls' => false, 'use_pub_sub' => true, 'subscriber_aware' => true }
    rt_name = "#{default_release}-runtime"
    r7_sec = ctx[:default_docs].find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == rt_name }
    raise "#{rt_name} Secret missing LIVESTREAM_AUTHORIZATION_SIGNING_KEYS" unless r7_sec && !r7_sec.dig('data', 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS').to_s.empty?
    %w[web livestream].each do |svc|
      raise "#{svc} missing LIVESTREAM_AUTHORIZATION_SIGNING_KEYS secretRef" unless container_env(find_dep(ctx[:default_docs], svc)).include?({
        'name' => 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS',
        'valueFrom' => { 'secretKeyRef' => { 'name' => rt_name, 'key' => 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS' } }
      })
    end
    raise 'web must unset LIVESTREAM_AUTHORIZATION_SIGNING_KEYS when features.livestream.enabled=false' if ctx[:min_web_env].any? { |e| e['name'] == 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS' }

    r7_ext_ls_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'siteUrl' => 'HTTPS://PostHog.Example.Test:8443/',
      'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => [' 10.0.0.1 ', '   ', '[2001:db8::1]', '::ffff:192.0.2.1'] } },
      'redis' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::5', 'port' => 6380, 'tls' => true } }
    })
    r7_ext_ls_cfg = YAML.safe_load(r7_ext_ls_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'livestream.yaml'))
    raise "explicit proxyTrust/external IPv6 Redis livestream.yaml mismatch: #{r7_ext_ls_cfg}" unless r7_ext_ls_cfg['cors_allow_origins'] == ['https://posthog.example.test:8443'] &&
      r7_ext_ls_cfg['is_behind_proxy'] == true &&
      r7_ext_ls_cfg['trust_all_proxies'] == false &&
      r7_ext_ls_cfg['trusted_proxies'] == ['10.0.0.1/32', '2001:db8::1/128', '::ffff:192.0.2.1/128'] &&
      env_value(container_env(find_dep(r7_ext_ls_docs, 'web')), 'TRUSTED_PROXIES') == '10.0.0.1,2001:db8::1,::ffff:192.0.2.1' &&
      r7_ext_ls_cfg['redis'] == { 'address' => '[2001:db8::5]', 'port' => '6380', 'tls' => true, 'use_pub_sub' => true, 'subscriber_aware' => true }
    %w[web livestream].each do |svc|
      raise "#{svc} must mark LIVESTREAM_AUTHORIZATION_SIGNING_KEYS optional when auth.existingSecret is set" unless container_env(find_dep(r7_ext_ls_docs, svc)).include?({
        'name' => 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS',
        'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'LIVESTREAM_AUTHORIZATION_SIGNING_KEYS', 'optional' => true } }
      })
    end

    r7_auth_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'urlSecretKey' => 'REDIS_URL' } },
      'temporal' => {
        'enabled' => false,
        'external' => {
          'host' => 'ns.tmprl.cloud',
          'tls' => true,
          'clientRootCaSecretKey' => 'CA',
          'clientCertSecretKey' => 'CERT',
          'clientKeySecretKey' => 'KEY'
        }
      }
    }
    r7_auth_redis_docs = render(r7_auth_vals)
    r7_auth_ls_cfg = YAML.safe_load(r7_auth_redis_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'livestream.yaml'))
    raise "authenticated external Redis must omit redis block from livestream.yaml: #{r7_auth_ls_cfg['redis']}" if r7_auth_ls_cfg.key?('redis')
    r7_notes = render_notes(r7_auth_vals)
    raise 'NOTES.txt missing external livestream Redis AUTH or Temporal search-attribute/CA notes' unless r7_notes.include?('Upstream livestream does not support Redis AUTH/passwords') &&
      r7_notes.include?('PostHogTeamId') &&
      r7_notes.include?('TEMPORAL_CLIENT_ROOT_CA')

    [
      ['https://s3.amazonaws.com', 'us-east-1', ['^posthog\\.s3\\.amazonaws\\.com$', '^posthog\\.s3\\.us-east-1\\.amazonaws\\.com$']],
      ['https://s3.dualstack.ap-northeast-2.amazonaws.com', 'ap-northeast-2', ['^posthog\\.s3\\.dualstack\\.ap-northeast-2\\.amazonaws\\.com$', '^posthog\\.s3\\.amazonaws\\.com$', '^posthog\\.s3\\.ap-northeast-2\\.amazonaws\\.com$']],
      ['https://s3-fips.us-east-1.amazonaws.com', 'us-east-1', ['^posthog\\.s3-fips\\.us-east-1\\.amazonaws\\.com$', '^posthog\\.s3\\.amazonaws\\.com$', '^posthog\\.s3\\.us-east-1\\.amazonaws\\.com$']],
      ['https://s3.dualstack.cn-north-1.amazonaws.com.cn', 'cn-north-1', ['^posthog\\.s3\\.dualstack\\.cn-north-1\\.amazonaws\\.com\\.cn$', '^posthog\\.s3\\.amazonaws\\.com\\.cn$', '^posthog\\.s3\\.cn-north-1\\.amazonaws\\.com\\.cn$']]
    ].each do |ep, region, expected_patterns|
      s3_docs = render({
        'auth' => { 'existingSecret' => 'ext-sec' },
        'features' => { 'dataWarehouse' => { 'enabled' => false } },
        'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => ep, 'region' => region, 'useWorkloadIdentity' => true } }
      })
      allow = xml_texts(s3_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//remote_url_allow_hosts/host_regexp')
      expected_patterns.each do |pat|
        raise "AWS endpoint #{ep} missing ClickHouse allow_hosts #{pat}: #{allow}" unless allow.include?(pat)
      end
    end

    # feature-flags and personhog-leader PostgreSQL secretEnv overrides must route to postgres.external.existingSecret when distinct from auth.existingSecret.
    r6_pg_ov_docs = render({
      'auth' => { 'existingSecret' => 'auth-sec' },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal', 'existingSecret' => 'pg-sec' } },
      'workloads' => {
        'feature-flags' => { 'secretEnv' => { 'READ_DATABASE_URL' => 'FF_RO_URL' } },
        'personhog-leader' => { 'secretEnv' => { 'FALLBACK_DATABASE_URL' => 'PH_FB_URL' } }
      }
    })
    raise 'feature-flags READ_DATABASE_URL override must route to postgres.external.existingSecret' unless container_env(find_dep(r6_pg_ov_docs, 'feature-flags')).include?({ 'name' => 'READ_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-sec', 'key' => 'FF_RO_URL' } } })
    raise 'personhog-leader FALLBACK_DATABASE_URL override must route to postgres.external.existingSecret' unless container_env(find_dep(r6_pg_ov_docs, 'personhog-leader')).include?({ 'name' => 'FALLBACK_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-sec', 'key' => 'PH_FB_URL' } } })

    # Round-8 self-hosted fixes: IRSA Session Replay empty creds override Node 'any' default, replicas: null preserves module default 0,
    # SITE_URL on ingestion-general & ingestion-error-tracking, httpRoute.hostnames null guard, HPA minReplicas=0+Resource guard, and postgres-patches set -u guard.
    r8_irsa_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => {
        'enabled' => false,
        'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'region' => 'us-east-1', 'useWorkloadIdentity' => true }
      },
      'workloads' => {
        'recording-api' => { 'env' => { 'SESSION_RECORDING_V2_S3_ACCESS_KEY_ID' => 'custom-ak', 'SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY' => nil } }
      }
    })
    r8_sr_env = container_env(find_dep(r8_irsa_docs, 'ingestion-sessionreplay'))
    %w[SESSION_RECORDING_V2_S3_ACCESS_KEY_ID SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY].each do |k|
      raise "useWorkloadIdentity=true must set #{k}=\"\" on ingestion-sessionreplay to override Node 'any' default, got #{r8_sr_env.find { |e| e['name'] == k }}" unless r8_sr_env.include?({ 'name' => k, 'value' => '' })
    end
    r8_rec_env = container_env(find_dep(render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'useWorkloadIdentity' => true } }
    }), 'recording-api'))
    %w[SESSION_RECORDING_V2_S3_ACCESS_KEY_ID SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY].each do |k|
      raise "useWorkloadIdentity=true must set #{k}=\"\" on recording-api, got #{r8_rec_env.find { |e| e['name'] == k }}" unless r8_rec_env.include?({ 'name' => k, 'value' => '' })
    end
    r8_rec_ov_env = container_env(find_dep(r8_irsa_docs, 'recording-api'))
    raise 'workloads.recording-api.env overrides under useWorkloadIdentity must still apply/unset' unless env_value(r8_rec_ov_env, 'SESSION_RECORDING_V2_S3_ACCESS_KEY_ID') == 'custom-ak' &&
      !r8_rec_ov_env.any? { |e| e['name'] == 'SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY' }
    {
      'web' => %w[OBJECT_STORAGE_ACCESS_KEY_ID OBJECT_STORAGE_SECRET_ACCESS_KEY SESSION_RECORDING_V2_S3_ACCESS_KEY_ID SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY],
      'plugins' => %w[CDP_EMAIL_ATTACHMENTS_S3_ACCESS_KEY_ID CDP_EMAIL_ATTACHMENTS_S3_SECRET_ACCESS_KEY],
      'ingestion-ai' => %w[AI_BLOB_S3_ACCESS_KEY_ID AI_BLOB_S3_SECRET_ACCESS_KEY],
      'recording-rasterizer' => %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY],
      'feature-flags' => %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY],
      'hypercache-server' => %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY],
      'cymbal' => %w[OBJECT_STORAGE_ACCESS_KEY_ID OBJECT_STORAGE_SECRET_ACCESS_KEY]
    }.each do |svc, omitted_keys|
      svc_env = container_env(find_dep(r8_irsa_docs, svc))
      omitted_keys.each do |k|
        raise "useWorkloadIdentity=true must still omit #{k} on #{svc}" if svc_env.any? { |e| e['name'] == k }
      end
    end

    r8_null_rep_docs = render({ 'workloads' => { 'recording-rasterizer' => { 'replicas' => nil }, 'web' => { 'replicas' => nil } } })
    raise 'recording-rasterizer.replicas: null must restore module default 0' unless find_dep(r8_null_rep_docs, 'recording-rasterizer').dig('spec', 'replicas') == 0
    raise 'web.replicas: null must render default 1' unless find_dep(r8_null_rep_docs, 'web').dig('spec', 'replicas') == 1
    r8_layered_rep_docs = render_layers(
      { 'workloads' => { 'recording-rasterizer' => { 'replicas' => 2 } } },
      { 'workloads' => { 'recording-rasterizer' => { 'replicas' => nil } } }
    )
    raise '2-layer recording-rasterizer.replicas=2 -> nil must restore module default 0' unless find_dep(r8_layered_rep_docs, 'recording-rasterizer').dig('spec', 'replicas') == 0

    %w[ingestion-ai ingestion-analytics-processor ingestion-heatmaps-processor ingestion-warnings-processor ingestion-error-tracking].each do |svc|
      raise "#{svc} missing SITE_URL" unless env_value(container_env(find_dep(ctx[:default_docs], svc)), 'SITE_URL') == 'https://posthog.example.test'
    end

    r8_hr_all_null = render({ 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => [nil] } })
      .find { |d| d['kind'] == 'HTTPRoute' && d.dig('metadata', 'name') == default_release }
    raise "httpRoute.hostnames: [null] must fall back to siteUrl host, got #{r8_hr_all_null.dig('spec', 'hostnames')}" unless r8_hr_all_null.dig('spec', 'hostnames') == ['posthog.example.test']
    r8_hr_mixed_null = render({ 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => ['APP.Example.Test', nil] } })
      .find { |d| d['kind'] == 'HTTPRoute' && d.dig('metadata', 'name') == default_release }
    raise "httpRoute.hostnames mixed with null must strip null without <nil>, got #{r8_hr_mixed_null.dig('spec', 'hostnames')}" unless r8_hr_mixed_null.dig('spec', 'hostnames') == ['app.example.test']
    r8_hr_ip_null = render({ 'siteUrl' => 'http://192.0.2.10', 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }], 'hostnames' => [nil] } })
      .find { |d| d['kind'] == 'HTTPRoute' && d.dig('metadata', 'name') == default_release }
    raise "httpRoute.hostnames: [null] with IP siteUrl must omit hostnames, got #{r8_hr_ip_null.dig('spec', 'hostnames')}" if r8_hr_ip_null.dig('spec').key?('hostnames')

    r8_rast_hpa_docs = render({ 'workloads' => { 'recording-rasterizer' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 4 } } } })
    r8_rast_hpa = r8_rast_hpa_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
    raise "recording-rasterizer HPA without minReplicas must clamp to 1 with CPU Resource metric: #{r8_rast_hpa}" unless r8_rast_hpa &&
      r8_rast_hpa.dig('spec', 'minReplicas') == 1 &&
      !r8_rast_hpa_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
    [
      { 'type' => 'Resource', 'resource' => { 'name' => 'cpu', 'target' => { 'type' => 'Utilization', 'averageUtilization' => 75 } } },
      { 'type' => ' ContainerResource ', 'containerResource' => { 'name' => 'cpu', 'container' => 'recording-rasterizer', 'target' => { 'type' => 'Utilization', 'averageUtilization' => 75 } } }
    ].each do |res_metric|
      r8_rast_res_hpa = render({
        'workloads' => {
          'recording-rasterizer' => {
            'autoscaling' => {
              'enabled' => true,
              'maxReplicas' => 4,
              'targetCPUUtilizationPercentage' => nil,
              'metrics' => [res_metric]
            }
          }
        }
      }).find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
      raise "recording-rasterizer HPA with #{res_metric['type']} metric and omitted minReplicas must clamp to 1: #{r8_rast_res_hpa}" unless r8_rast_res_hpa && r8_rast_res_hpa.dig('spec', 'minReplicas') == 1
    end
    r8_rast_ext_hpa = render({
      'workloads' => {
        'recording-rasterizer' => {
          'autoscaling' => {
            'enabled' => true,
            'maxReplicas' => 4,
            'metrics' => [{ 'type' => 'External', 'external' => { 'metric' => { 'name' => 'queue_depth' }, 'target' => { 'type' => 'AverageValue', 'averageValue' => '5' } } }]
          }
        }
      }
    }).find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
    raise "recording-rasterizer HPA with External metric must keep inherited minReplicas: 0: #{r8_rast_ext_hpa}" unless r8_rast_ext_hpa && r8_rast_ext_hpa.dig('spec', 'minReplicas') == 0

    pg_patch_script = ctx[:default_job].dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'postgres-patches' }.dig('args', 0)
    raise 'postgres-patches must guard empty/unset DATABASE_URL with ${DATABASE_URL:-}' unless pg_patch_script.include?('${DATABASE_URL:-}')
    pg_patch_out, pg_patch_err, pg_patch_st = Open3.capture3({ 'DATABASE_URL' => nil }, 'sh', '-ec', pg_patch_script)
    raise "postgres-patches must print diagnostic instead of set -u abort when DATABASE_URL is unset: st=#{pg_patch_st.exitstatus} out=#{pg_patch_out} err=#{pg_patch_err}" unless !pg_patch_st.success? && pg_patch_err.include?('DATABASE_URL must be set and non-empty')

    # Round-9 self-hosted fixes:
    # 1) feature-flags cookieless routing to plaintext unauth Valkey (or NOTES warning when unavailable)
    r9_ff_bundled_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls-redis.internal', 'tls' => true } }
    }
    r9_ff_bundled_env = container_env(find_dep(render(r9_ff_bundled_vals), 'feature-flags'))
    raise "feature-flags external TLS Redis + bundled Valkey mismatch: #{r9_ff_bundled_env}" unless env_value(r9_ff_bundled_env, 'COOKIELESS_DISABLED') == 'true' &&
      env_value(r9_ff_bundled_env, 'COOKIELESS_REDIS_HOST') == 'valkey' &&
      env_value(r9_ff_bundled_env, 'COOKIELESS_REDIS_PORT') == '6379'
    r9_ff_bundled_notes = render_notes(r9_ff_bundled_vals)
    raise 'feature-flags NOTES must omit cookieless warning when bundled Valkey fallback applies' if r9_ff_bundled_notes.include?('feature-flags eagerly dials')
    raise 'NOTES redis.external.tls warning should omit cymbal' unless r9_ff_bundled_notes.include?('capture, feature-flags, hypercache-server)')

    r9_ff_vk_ipv6_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls-redis.internal', 'tls' => true } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::9', 'port' => 6382, 'tls' => false } }
    }
    r9_ff_vk_ipv6_env = container_env(find_dep(render(r9_ff_vk_ipv6_vals), 'feature-flags'))
    raise "feature-flags external TLS Redis + plaintext IPv6 Valkey mismatch: #{r9_ff_vk_ipv6_env}" unless env_value(r9_ff_vk_ipv6_env, 'COOKIELESS_DISABLED') == 'true' &&
      env_value(r9_ff_vk_ipv6_env, 'COOKIELESS_REDIS_HOST') == '[2001:db8::9]' &&
      env_value(r9_ff_vk_ipv6_env, 'COOKIELESS_REDIS_PORT') == '6382'
    raise 'feature-flags NOTES must omit cookieless warning with plaintext unauth external Valkey' if render_notes(r9_ff_vk_ipv6_vals).include?('feature-flags eagerly dials')

    r9_ff_no_vk_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'urlSecretKey' => 'EXT_REDIS_URL' } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.ext', 'tls' => true, 'passwordSecretKey' => 'VK_PW' } }
    }
    r9_ff_no_vk_env = container_env(find_dep(render(r9_ff_no_vk_vals), 'feature-flags'))
    raise 'feature-flags without plaintext unauth Valkey must unset COOKIELESS_REDIS_HOST/PORT and set COOKIELESS_DISABLED=true' unless env_value(r9_ff_no_vk_env, 'COOKIELESS_DISABLED') == 'true' &&
      !r9_ff_no_vk_env.any? { |e| %w[COOKIELESS_REDIS_HOST COOKIELESS_REDIS_PORT].include?(e['name']) }
    raise 'feature-flags without plaintext unauth Valkey must warn in NOTES.txt' unless render_notes(r9_ff_no_vk_vals).include?('WARNING: feature-flags eagerly dials redis://localhost:6379')

    r9_ff_ov_vals = r9_ff_no_vk_vals.merge(
      'workloads' => { 'feature-flags' => { 'env' => { 'COOKIELESS_REDIS_HOST' => 'cookieless-proxy.internal', 'COOKIELESS_REDIS_PORT' => '6380' } } }
    )
    r9_ff_ov_env = container_env(find_dep(render(r9_ff_ov_vals), 'feature-flags'))
    raise 'workloads.feature-flags.env cookieless override must win over unset' unless env_value(r9_ff_ov_env, 'COOKIELESS_DISABLED') == 'true' &&
      env_value(r9_ff_ov_env, 'COOKIELESS_REDIS_HOST') == 'cookieless-proxy.internal' &&
      env_value(r9_ff_ov_env, 'COOKIELESS_REDIS_PORT') == '6380'
    raise 'explicit COOKIELESS_REDIS_HOST override must suppress NOTES cookieless warning' if render_notes(r9_ff_ov_vals).include?('feature-flags eagerly dials')

    # 2) Tight AWS S3 endpoint matching: preserve PrivateLink VPCE, FIPS, Dualstack; still clear standard public virtual-hosted AWS endpoints.
    [
      ['https://bucket.vpce-0123456789abcdef-12345678.s3.us-east-1.vpce.amazonaws.com', 'us-east-1', true],
      ['https://s3-fips.us-east-1.amazonaws.com', 'us-east-1', true],
      ['https://s3.dualstack.ap-northeast-2.amazonaws.com', 'ap-northeast-2', true],
      ['https://s3.us-east-1.amazonaws.com', 'us-east-1', false]
    ].each do |s3_ep, s3_region, expect_preserved|
      r9_s3_docs = render({
        'auth' => { 'existingSecret' => 'ext-sec' },
        'features' => { 'dataWarehouse' => { 'enabled' => false } },
        'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => s3_ep, 'region' => s3_region, 'forcePathStyle' => false, 'useWorkloadIdentity' => true } }
      })
      expected_ep = expect_preserved ? s3_ep : ''
      {
        'feature-flags' => %w[OBJECT_STORAGE_ENDPOINT],
        'hypercache-server' => %w[OBJECT_STORAGE_ENDPOINT],
        'ingestion-ai' => %w[AI_BLOB_S3_ENDPOINT],
        'plugins' => %w[CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT],
        'recording-rasterizer' => %w[VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT],
        'web' => %w[NOTEBOOKS_FRAME_STORE_S3_ENDPOINT]
      }.each do |svc, keys|
        svc_env = container_env(find_dep(r9_s3_docs, svc))
        keys.each do |k|
          actual = env_value(svc_env, k)
          raise "S3 endpoint #{s3_ep} #{svc}:#{k} expected #{expected_ep.inspect}, got #{actual.inspect}" unless actual == expected_ep
        end
      end
      if s3_ep.include?('.vpce.')
        vpce_allow = xml_texts(r9_s3_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//remote_url_allow_hosts/host_regexp')
        raise "PrivateLink VPCE ClickHouse allow_hosts mismatch: #{vpce_allow}" unless vpce_allow.include?('^bucket\\.vpce-0123456789abcdef-12345678\\.s3\\.us-east-1\\.vpce\\.amazonaws\\.com$') &&
          vpce_allow.include?('^posthog\\.bucket\\.vpce-0123456789abcdef-12345678\\.s3\\.us-east-1\\.vpce\\.amazonaws\\.com$') &&
          !vpce_allow.include?('^posthog\\.s3\\.amazonaws\\.com$') &&
          !vpce_allow.include?('^posthog\\.s3\\.us-east-1\\.amazonaws\\.com$')
      end
    end

    # 4) etcd.external.endpoints allows plaintext http:// (including IPv6) and never leaks credentials in stderr on rejection.
    r9_etcd_docs = render({ 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://etcd-0.internal:2379', 'http://[2001:db8::1]:2379'] } } })
    raise 'external plaintext http:// etcd endpoints mismatch' unless env_value(container_env(find_dep(r9_etcd_docs, 'personhog-leader')), 'ETCD_ENDPOINTS') == 'http://etcd-0.internal:2379,http://[2001:db8::1]:2379'
    [
      ['http://user:s3cr3t@etcd-0.internal:2379', 'must not contain userinfo/credentials'],
      ['https://user:s3cr3t@etcd-0.internal:2379', 'must not contain userinfo/credentials'],
      ['http://etcd-0:2379/,user:s3cr3t@etcd-1:2379', 'must not contain userinfo/credentials'],
      ['http://etcd-0:2379?a=1,user:s3cr3t@etcd-1:2379', 'must not contain userinfo/credentials'],
      ['http:/user:s3cr3t@etcd-0:2379', 'must not contain userinfo/credentials'],
      ['https://etcd-0:2379?token=s3cr3t', 'must use plaintext http://'],
      ['http://etcd-0:badport?token=s3cr3t', 'must be valid http:// URLs'],
      ['https://etcd-0:badport?token=s3cr3t', 'must be valid http:// URLs'],
      ['http://[::1?token=s3cr3t', 'must be valid http:// URLs'],
      ['http://etcd-0:2379/%ZZ?token=s3cr3t', 'must be valid http:// URLs'],
      ["http://etcd-0:2379?token=s3cr3t\nhttp://etcd-1:2379", 'must be valid http:// URLs']
    ].each do |cred_ep, expected_msg|
      cred_payload = { 'siteUrl' => 'https://posthog.example.test', 'auth' => { 'existingSecret' => 'ext-sec' }, 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => [cred_ep] } } }.to_yaml
      _, cred_err, cred_st = Open3.capture3({ 'KUBECONFIG' => File::NULL }, 'helm', 'template', default_release, CHART, '-n', 'tools-posthog', '-f', '-', stdin_data: cred_payload)
      raise "etcd credentialed/tokenized URL must fail without leaking secret: ep=#{cred_ep.inspect} status=#{cred_st.exitstatus} err=#{cred_err}" unless !cred_st.success? &&
        !cred_err.include?('s3cr3t') &&
        cred_err.include?(expected_msg)
    end

    # 5) HPA minReplicas=0 guard: Pods clamps omitted minReplicas to 1; mixed External/Object + Resource allows minReplicas=0.
    r9_pods_metric = { 'type' => 'Pods', 'pods' => { 'metric' => { 'name' => 'packets_per_second' }, 'target' => { 'type' => 'AverageValue', 'averageValue' => '1k' } } }
    r9_rast_pods_hpa = render({
      'workloads' => { 'recording-rasterizer' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 4, 'metrics' => [r9_pods_metric] } } }
    }).find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
    raise "recording-rasterizer Pods-only HPA with omitted minReplicas must clamp to 1: #{r9_rast_pods_hpa}" unless r9_rast_pods_hpa.dig('spec', 'minReplicas') == 1

    r9_mixed_ext_hpa = render({
      'workloads' => {
        'recording-rasterizer' => {
          'autoscaling' => {
            'enabled' => true,
            'minReplicas' => 0,
            'maxReplicas' => 4,
            'targetCPUUtilizationPercentage' => 80,
            'metrics' => [{ 'type' => 'External', 'external' => { 'metric' => { 'name' => 'queue_depth' }, 'target' => { 'type' => 'AverageValue', 'averageValue' => '5' } } }]
          }
        }
      }
    }).find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'recording-rasterizer' }
    raise "mixed External+CPU HPA must allow minReplicas=0: #{r9_mixed_ext_hpa}" unless r9_mixed_ext_hpa.dig('spec', 'minReplicas') == 0 &&
      r9_mixed_ext_hpa.dig('spec', 'metrics').any? { |m| m['type'] == 'Resource' } &&
      r9_mixed_ext_hpa.dig('spec', 'metrics').any? { |m| m['type'] == 'External' }

    r9_mixed_obj_hpa = render({
      'workloads' => {
        'web' => {
          'autoscaling' => {
            'enabled' => true,
            'minReplicas' => 0,
            'maxReplicas' => 4,
            'targetCPUUtilizationPercentage' => 80,
            'metrics' => [{ 'type' => 'Object', 'object' => { 'describedObject' => { 'apiVersion' => 'v1', 'kind' => 'Service', 'name' => 'web' }, 'metric' => { 'name' => 'requests-per-second' }, 'target' => { 'type' => 'Value', 'value' => '100' } } }]
          }
        }
      }
    }).find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'web' }
    raise "mixed Object+CPU HPA must allow minReplicas=0: #{r9_mixed_obj_hpa}" unless r9_mixed_obj_hpa.dig('spec', 'minReplicas') == 0

    # 6) kafka.podDisruptionBudget recursive null pruning + maxUnavailable=0 preservation.
    r9_kf_nested = render({
      'kafka' => {
        'podDisruptionBudget' => {
          'maxUnavailable' => 1,
          'metadata' => { 'annotations' => { 'owner' => nil, 'team' => 'infra' }, 'labels' => { 'drop' => nil } }
        }
      }
    }).find { |d| d['kind'] == 'Kafka' }
    raise "kafka.podDisruptionBudget nested null pruning failed: #{r9_kf_nested.dig('spec', 'kafka', 'template')}" unless r9_kf_nested.dig('spec', 'kafka', 'template', 'podDisruptionBudget') == { 'maxUnavailable' => 1, 'metadata' => { 'annotations' => { 'team' => 'infra' } } }

    r9_kf_empty = render({
      'kafka' => { 'podDisruptionBudget' => { 'maxUnavailable' => nil, 'metadata' => { 'annotations' => { 'owner' => nil } } } }
    }).find { |d| d['kind'] == 'Kafka' }
    raise "all-null kafka.podDisruptionBudget must omit spec.kafka.template: #{r9_kf_empty.dig('spec', 'kafka', 'template')}" if r9_kf_empty.dig('spec', 'kafka').key?('template')

    r9_kf_zero = render({
      'kafka' => { 'podDisruptionBudget' => { 'maxUnavailable' => 0, 'metadata' => { 'annotations' => { 'owner' => nil } } } }
    }).find { |d| d['kind'] == 'Kafka' }
    raise "kafka.podDisruptionBudget maxUnavailable=0 with null nested map must preserve 0: #{r9_kf_zero.dig('spec', 'kafka', 'template')}" unless r9_kf_zero.dig('spec', 'kafka', 'template', 'podDisruptionBudget') == { 'maxUnavailable' => 0 }

    # Round-11 self-hosted fixes:
    # 1) DATA_WAREHOUSE_REDIS_HOST/PORT routing to plaintext unauth Valkey (or NOTES warning) when external Redis uses TLS/url secrets.
    default_web_env = container_env(find_dep(ctx[:default_docs], 'web'))
    raise 'default bundled Redis must keep DATA_WAREHOUSE_REDIS_HOST=redis:6379' unless env_value(default_web_env, 'DATA_WAREHOUSE_REDIS_HOST') == 'redis' &&
      env_value(default_web_env, 'DATA_WAREHOUSE_REDIS_PORT') == '6379'
    raise 'default NOTES must omit DWH Valkey note/warning' if ctx[:default_notes].include?('WARNING: Upstream Data Warehouse V3 pipeline locks') ||
      ctx[:default_notes].include?('Note: Data Warehouse Redis (DATA_WAREHOUSE_REDIS_HOST/PORT)')

    r11_dwh_bundled_vk_docs = render(r9_ff_bundled_vals)
    %w[web celery-worker temporal-django-worker warehouse-load-worker].each do |wk|
      e = container_env(find_dep(r11_dwh_bundled_vk_docs, wk))
      raise "#{wk} external TLS Redis + bundled Valkey DATA_WAREHOUSE_REDIS mismatch: #{e}" unless env_value(e, 'DATA_WAREHOUSE_REDIS_HOST') == 'valkey' &&
        env_value(e, 'DATA_WAREHOUSE_REDIS_PORT') == '6379'
    end
    raise 'celery-beat must omit DATA_WAREHOUSE_REDIS_HOST/PORT' if container_env(find_dep(r11_dwh_bundled_vk_docs, 'celery-beat')).any? { |e| %w[DATA_WAREHOUSE_REDIS_HOST DATA_WAREHOUSE_REDIS_PORT].include?(e['name']) }
    raise 'NOTES must emit bundled Valkey DWH note without fail-closed warning' unless r9_ff_bundled_notes.include?('Note: Data Warehouse Redis (DATA_WAREHOUSE_REDIS_HOST/PORT) is routed to bundled in-memory Valkey (valkey:6379)') &&
      !r9_ff_bundled_notes.include?('WARNING: Upstream Data Warehouse V3 pipeline locks')

    r11_dwh_ext_ipv6_vk_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls-redis.internal', 'urlSecretKey' => 'EXT_REDIS_URL', 'pythonUrlSecretKey' => 'EXT_PY_REDIS_URL' } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => '2001:db8::9', 'port' => 6382, 'tls' => false } }
    }
    r11_dwh_ext_ipv6_vk_docs = render(r11_dwh_ext_ipv6_vk_vals)
    %w[web celery-worker temporal-django-worker warehouse-load-worker].each do |wk|
      e = container_env(find_dep(r11_dwh_ext_ipv6_vk_docs, wk))
      raise "#{wk} external urlSecretKey + plaintext IPv6 Valkey mismatch: #{e}" unless env_value(e, 'DATA_WAREHOUSE_REDIS_HOST') == '[2001:db8::9]' &&
        env_value(e, 'DATA_WAREHOUSE_REDIS_PORT') == '6382'
    end
    r11_dwh_ext_ipv6_vk_notes = render_notes(r11_dwh_ext_ipv6_vk_vals)
    raise "NOTES must emit external plaintext Valkey DWH note:\n#{r11_dwh_ext_ipv6_vk_notes}" unless r11_dwh_ext_ipv6_vk_notes.include?('Note: Data Warehouse Redis (DATA_WAREHOUSE_REDIS_HOST/PORT) is routed to external plaintext Valkey ([2001:db8::9]:6382)') &&
      !r11_dwh_ext_ipv6_vk_notes.include?('WARNING: Upstream Data Warehouse V3 pipeline locks')

    r11_dwh_no_vk_docs = render(r9_ff_no_vk_vals)
    %w[web celery-worker temporal-django-worker warehouse-load-worker].each do |wk|
      raise "#{wk} without plaintext unauth Valkey must omit DATA_WAREHOUSE_REDIS_HOST/PORT" if container_env(find_dep(r11_dwh_no_vk_docs, wk)).any? { |e| %w[DATA_WAREHOUSE_REDIS_HOST DATA_WAREHOUSE_REDIS_PORT].include?(e['name']) }
    end
    raise 'DWH enabled without plaintext unauth Redis/Valkey must warn in NOTES.txt' unless render_notes(r9_ff_no_vk_vals).include?('WARNING: Upstream Data Warehouse V3 pipeline locks')
    raise 'features.dataWarehouse.enabled=false must suppress DWH Redis warning in NOTES.txt' if render_notes(r9_ff_no_vk_vals.merge('features' => { 'dataWarehouse' => { 'enabled' => false } })).include?('WARNING: Upstream Data Warehouse V3 pipeline locks')

    # Overriding DATA_WAREHOUSE_REDIS_HOST without port over non-6379 Valkey (6382) must unset stale DATA_WAREHOUSE_REDIS_PORT.
    r11_wh_host_ov_vals = r11_dwh_ext_ipv6_vk_vals.merge(
      'warehouse' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'dwh-proxy.internal' } }
    )
    r11_wh_host_ov_docs = render(r11_wh_host_ov_vals)
    %w[web celery-worker temporal-django-worker warehouse-load-worker].each do |wk|
      e = container_env(find_dep(r11_wh_host_ov_docs, wk))
      raise "#{wk} warehouse.env.DATA_WAREHOUSE_REDIS_HOST override leaked stale Valkey port: #{e}" unless env_value(e, 'DATA_WAREHOUSE_REDIS_HOST') == 'dwh-proxy.internal' &&
        !e.any? { |x| x['name'] == 'DATA_WAREHOUSE_REDIS_PORT' }
    end
    r11_wh_host_ov_notes = render_notes(r11_wh_host_ov_vals)
    raise 'warehouse.env.DATA_WAREHOUSE_REDIS_HOST override must suppress DWH Redis note/warning' if r11_wh_host_ov_notes.include?('WARNING: Upstream Data Warehouse V3 pipeline locks') ||
      r11_wh_host_ov_notes.include?('Note: Data Warehouse Redis (DATA_WAREHOUSE_REDIS_HOST/PORT)')
    raise 'warehouse.secretEnv.DATA_WAREHOUSE_REDIS_HOST override must suppress DWH Redis warning' if render_notes(
      r9_ff_no_vk_vals.merge('warehouse' => { 'secretEnv' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'DWH_REDIS_HOST' } })
    ).include?('WARNING: Upstream Data Warehouse V3 pipeline locks')

    r11_wk_host_ov_docs = render(
      r11_dwh_ext_ipv6_vk_vals.merge(
        'workloads' => { 'temporal-django-worker' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'custom-proxy.internal' } } }
      )
    )
    r11_wk_ov_env = container_env(find_dep(r11_wk_host_ov_docs, 'temporal-django-worker'))
    raise "per-workload DATA_WAREHOUSE_REDIS_HOST override leaked stale Valkey port: #{r11_wk_ov_env}" unless env_value(r11_wk_ov_env, 'DATA_WAREHOUSE_REDIS_HOST') == 'custom-proxy.internal' &&
      !r11_wk_ov_env.any? { |x| x['name'] == 'DATA_WAREHOUSE_REDIS_PORT' }

    # Cover reviewer edge cases: null HOST unset without orphaned PORT, blank warehouse.env HOST/PORT parity with NOTES, secretEnv HOST without PORT, and bundled/plaintext external Redis overrides.
    r11_edge_docs = render(
      r11_dwh_ext_ipv6_vk_vals.merge(
        'warehouse' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => '   ', 'DATA_WAREHOUSE_REDIS_PORT' => '' } },
        'workloads' => {
          'web' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => nil } },
          'celery-worker' => { 'secretEnv' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'CUSTOM_DWH_HOST' } }
        }
      )
    )
    r11_edge_web = container_env(find_dep(r11_edge_docs, 'web'))
    raise "workloads.web.env.DATA_WAREHOUSE_REDIS_HOST: null must also clear inherited DATA_WAREHOUSE_REDIS_PORT: #{r11_edge_web}" if r11_edge_web.any? { |x| %w[DATA_WAREHOUSE_REDIS_HOST DATA_WAREHOUSE_REDIS_PORT].include?(x['name']) }
    r11_edge_cw = container_env(find_dep(r11_edge_docs, 'celery-worker'))
    raise "workloads.celery-worker.secretEnv.DATA_WAREHOUSE_REDIS_HOST without PORT must clear inherited port: #{r11_edge_cw}" unless r11_edge_cw.include?({ 'name' => 'DATA_WAREHOUSE_REDIS_HOST', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'CUSTOM_DWH_HOST' } } }) &&
      !r11_edge_cw.any? { |x| x['name'] == 'DATA_WAREHOUSE_REDIS_PORT' }
    r11_edge_wl = container_env(find_dep(r11_edge_docs, 'warehouse-load-worker'))
    raise "blank warehouse.env.DATA_WAREHOUSE_REDIS_HOST/PORT must preserve Valkey fallback in parity with NOTES: #{r11_edge_wl}" unless env_value(r11_edge_wl, 'DATA_WAREHOUSE_REDIS_HOST') == '[2001:db8::9]' &&
      env_value(r11_edge_wl, 'DATA_WAREHOUSE_REDIS_PORT') == '6382'
    r11_bundled_wh_ov = container_env(find_dep(render({ 'warehouse' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'dedicated-dwh.internal', 'DATA_WAREHOUSE_REDIS_PORT' => '' } } }), 'web'))
    raise "warehouse.env HOST with blank PORT on bundled Redis must unset default port: #{r11_bundled_wh_ov}" unless env_value(r11_bundled_wh_ov, 'DATA_WAREHOUSE_REDIS_HOST') == 'dedicated-dwh.internal' &&
      !r11_bundled_wh_ov.any? { |x| x['name'] == 'DATA_WAREHOUSE_REDIS_PORT' }

    # 2) :8081 warehouseHttp / warehouseHttpRedirect loop & /data-warehouse 404 warnings when trustedProxyCIDRs is empty.
    r11_wh_ing_no_cidr_vals = {
      'ingress' => { 'enabled' => true, 'host' => 'posthog.example.test', 'tlsSecretName' => 'tls', 'warehouseHttp' => { 'enabled' => true } }
    }
    r11_wh_ing_no_cidr_caddy = render(r11_wh_ing_no_cidr_vals).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    raise ':8081 must omit @warehouse-https when trustedProxyCIDRs is empty' if r11_wh_ing_no_cidr_caddy.include?('@warehouse-https')
    raise 'ingress.warehouseHttp with empty trustedProxyCIDRs must warn in NOTES.txt' unless render_notes(r11_wh_ing_no_cidr_vals).include?('WARNING: ingress.warehouseHttp.enabled=true with empty caddy-proxy.trustedProxyCIDRs')

    r11_wh_ing_cidr_vals = r11_wh_ing_no_cidr_vals.merge('caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] })
    r11_wh_ing_cidr_caddy = render(r11_wh_ing_cidr_vals).find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    raise ':8081 must include @warehouse-https and @warehouse-ui-https when trustedProxyCIDRs is set' unless r11_wh_ing_cidr_caddy.include?('@warehouse-https') &&
      r11_wh_ing_cidr_caddy.include?('@warehouse-ui-https')
    raise 'ingress.warehouseHttp with trustedProxyCIDRs must suppress loop WARNING' if render_notes(r11_wh_ing_cidr_vals).include?('WARNING: ingress.warehouseHttp.enabled=true with empty caddy-proxy.trustedProxyCIDRs')

    [
      r11_wh_ing_no_cidr_vals.merge('siteUrl' => 'http://posthog.example.test'),
      r11_wh_ing_no_cidr_vals.merge('features' => { 'dataWarehouse' => { 'enabled' => false } }),
      r11_wh_ing_no_cidr_vals.merge('auth' => { 'existingSecret' => 'ext-sec' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'accessKey' => 'ak' } }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false' } })
    ].each do |inactive_wh_vals|
      raise 'inactive localWarehouseHttpRedirect must omit ingress.warehouseHttp loop WARNING' if render_notes(inactive_wh_vals).include?('WARNING: ingress.warehouseHttp.enabled=true with empty caddy-proxy.trustedProxyCIDRs')
    end

    r11_hr_no_sec_vals = {
      'httpRoute' => {
        'enabled' => true,
        'parentRefs' => [{ 'name' => 'gw' }],
        'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }] }
      }
    }
    raise 'httpRoute.warehouseHttpRedirect omitting sectionName with empty trustedProxyCIDRs must warn in NOTES.txt' unless render_notes(r11_hr_no_sec_vals).include?('WARNING: httpRoute.warehouseHttpRedirect.parentRefs omits sectionName with empty caddy-proxy.trustedProxyCIDRs')
    raise 'httpRoute.warehouseHttpRedirect mixed parentRefs (one omitting sectionName) must warn in NOTES.txt' unless render_notes({
      'httpRoute' => {
        'enabled' => true,
        'parentRefs' => [{ 'name' => 'gw', 'sectionName' => 'https' }],
        'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw', 'sectionName' => 'http' }, { 'name' => 'gw-unscoped' }] }
      }
    }).include?('WARNING: httpRoute.warehouseHttpRedirect.parentRefs omits sectionName with empty caddy-proxy.trustedProxyCIDRs')
    raise 'httpRoute.warehouseHttpRedirect with sectionName must omit WARNING' if render_notes({
      'httpRoute' => {
        'enabled' => true,
        'parentRefs' => [{ 'name' => 'gw', 'sectionName' => 'https' }],
        'warehouseHttpRedirect' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw', 'sectionName' => 'http' }] }
      }
    }).include?('WARNING: httpRoute.warehouseHttpRedirect.parentRefs omits sectionName')
    raise 'httpRoute.warehouseHttpRedirect with trustedProxyCIDRs must omit WARNING' if render_notes(
      r11_hr_no_sec_vals.merge('caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] })
    ).include?('WARNING: httpRoute.warehouseHttpRedirect.parentRefs omits sectionName')

    # Round-12: External PostgreSQL CA bundle mounts + multi-runtime TLS warnings, and external path-style Data Warehouse S3 support.
    # 1) External PostgreSQL CA bundle via caBundleConfigMap (default mount at /etc/posthog/postgres-ca/ca.crt).
    r12_pg_cm_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => {
        'enabled' => false,
        'external' => { 'host' => 'rds.internal', 'tls' => true, 'caBundleConfigMap' => 'rds-ca' }
      }
    }
    r12_pg_cm_docs = render(r12_pg_cm_vals)
    r12_expected_cm_vol = {
      'name' => 'postgres-ca',
      'configMap' => { 'name' => 'rds-ca', 'defaultMode' => 292, 'items' => [{ 'key' => 'ca.crt', 'path' => 'ca.crt' }] }
    }
    r12_expected_dir_mount = { 'name' => 'postgres-ca', 'mountPath' => '/etc/posthog/postgres-ca', 'readOnly' => true }
    %w[
      web celery-worker celery-beat temporal-django-worker temporal-worker-llma-evals warehouse-load-worker
      plugins ingestion-ai ingestion-analytics-processor ingestion-heatmaps-processor ingestion-warnings-processor
      ingestion-error-tracking ingestion-logs ingestion-metrics ingestion-sessionreplay ingestion-traces
      cdp-hogflow-scheduler cdp-hogflow-matcher cdp-data-warehouse-events
      feature-flags property-defs-rs property-defs-ai cymbal cymbal-resolution recording-api
      personhog-writer personhog-identity personhog-leader personhog-publisher personhog-replica temporal
    ].each do |wk|
      dep = find_dep(r12_pg_cm_docs, wk)
      pod = dep.dig('spec', 'template', 'spec')
      vols = pod['volumes'] || []
      mounts = pod.dig('containers', 0, 'volumeMounts') || []
      raise "#{wk} missing postgres-ca ConfigMap volume: #{vols}" unless vols.include?(r12_expected_cm_vol)
      raise "#{wk} missing postgres-ca dir mount: #{mounts}" unless mounts.include?(r12_expected_dir_mount)
    end
    r12_temp_dep = find_dep(r12_pg_cm_docs, 'temporal')
    r12_temp_init = r12_temp_dep.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-postgres' }
    raise "bundled temporal wait-for-postgres missing postgres-ca mount: #{r12_temp_init['volumeMounts']}" unless (r12_temp_init['volumeMounts'] || []).include?(r12_expected_dir_mount)
    r12_temp_env = container_env(r12_temp_dep)
    raise 'postgres.external.tls=true + caBundleConfigMap must default POSTGRES_TLS_CA_FILE and SQL_CA to /etc/posthog/postgres-ca/ca.crt' unless env_value(r12_temp_env, 'POSTGRES_TLS_CA_FILE') == '/etc/posthog/postgres-ca/ca.crt' &&
      env_value(r12_temp_env, 'SQL_CA') == '/etc/posthog/postgres-ca/ca.crt'

    %w[
      caddy-proxy capture hypercache-server livestream cymbal-notifications recording-rasterizer personhog-router
      ingestion-analytics-main ingestion-analytics-historical ingestion-analytics-overflow
      ingestion-heatmaps-consumer ingestion-warnings-consumer
    ].each do |wk|
      dep = find_dep(r12_pg_cm_docs, wk)
      pod = dep.dig('spec', 'template', 'spec')
      raise "non-PostgreSQL #{wk} must NOT receive postgres-ca volume or mount" if (pod['volumes'] || []).any? { |v| v['name'] == 'postgres-ca' } ||
        (pod.dig('containers', 0, 'volumeMounts') || []).any? { |m| m['name'] == 'postgres-ca' }
    end

    r12_mig_job = r12_pg_cm_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    r12_mig_pod = r12_mig_job.dig('spec', 'template', 'spec')
    raise 'migration Job missing postgres-ca ConfigMap volume' unless (r12_mig_pod['volumes'] || []).include?(r12_expected_cm_vol)
    %w[wait-for-postgres migrate-cyclotron migrate-behavioral-cohorts migrate-postgres postgres-patches migrate-clickhouse migrate-persons-async].each do |ic_name|
      ic = r12_mig_pod['initContainers'].find { |c| c['name'] == ic_name }
      raise "migration initContainer #{ic_name} missing postgres-ca mount" unless (ic['volumeMounts'] || []).include?(r12_expected_dir_mount)
    end
    %w[wait-for-prior-migration wait-for-kafka personhog-etcd-init rustfs-init clickhouse-operator-ready clickhouse-init].each do |ic_name|
      ic = r12_mig_pod['initContainers'].find { |c| c['name'] == ic_name }
      raise "non-PostgreSQL migration initContainer #{ic_name} must NOT receive postgres-ca mount" if (ic['volumeMounts'] || []).any? { |m| m['name'] == 'postgres-ca' }
    end
    raise 'migration complete container must NOT receive postgres-ca mount' if (r12_mig_pod.dig('containers', 0, 'volumeMounts') || []).any? { |m| m['name'] == 'postgres-ca' }

    r12_ts_job = r12_pg_cm_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
    r12_ts_pod = r12_ts_job.dig('spec', 'template', 'spec')
    raise 'temporal-schedules missing postgres-ca volume/mounts' unless (r12_ts_pod['volumes'] || []).include?(r12_expected_cm_vol) &&
      (r12_ts_pod['initContainers'].find { |c| c['name'] == 'wait-for-postgres' }['volumeMounts'] || []).include?(r12_expected_dir_mount) &&
      (r12_ts_pod.dig('containers', 0, 'volumeMounts') || []).include?(r12_expected_dir_mount)

    r12_pg_no_ca_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal', 'tls' => true } }
    })
    r12_no_ca_mig = r12_pg_no_ca_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    r12_no_ca_ts = r12_pg_no_ca_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
    raise 'adding postgres.external.caBundleConfigMap must rotate migration and temporal-schedules Job hashes' unless r12_mig_job.dig('metadata', 'name') != r12_no_ca_mig.dig('metadata', 'name') &&
      r12_ts_job.dig('metadata', 'name') != r12_no_ca_ts.dig('metadata', 'name')

    # tls=false + caBundleConfigMap keeps bundled Temporal POSTGRES_TLS_CA_FILE/SQL_CA empty while still mounting CA on workloads and Jobs.
    r12_pg_tls_off_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal', 'tls' => false, 'caBundleConfigMap' => 'corp-pg-ca' } }
    }
    r12_pg_tls_off_docs = render(r12_pg_tls_off_vals)
    r12_tls_off_temp_env = container_env(find_dep(r12_pg_tls_off_docs, 'temporal'))
    raise 'postgres.external.tls=false must keep POSTGRES_TLS_CA_FILE and SQL_CA empty even when caBundleConfigMap is set' unless env_value(r12_tls_off_temp_env, 'POSTGRES_TLS_CA_FILE') == '' &&
      env_value(r12_tls_off_temp_env, 'SQL_CA') == '' &&
      (find_dep(r12_pg_tls_off_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'volumeMounts') || []).include?(r12_expected_dir_mount)

    # caBundleSecret + custom tlsCaFile uses subPath mount so /etc/ssl/certs is never shadowed.
    r12_pg_sec_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => {
        'enabled' => false,
        'external' => {
          'host' => 'rds.internal',
          'tls' => true,
          'caBundleSecret' => 'rds-ca-sec',
          'caBundleKey' => 'rds-global.pem',
          'tlsCaFile' => '/etc/ssl/certs/rds-ca.pem'
        }
      }
    })
    r12_expected_sec_vol = {
      'name' => 'postgres-ca',
      'secret' => { 'secretName' => 'rds-ca-sec', 'defaultMode' => 292, 'items' => [{ 'key' => 'rds-global.pem', 'path' => 'ca.crt' }] }
    }
    r12_expected_subpath_mount = { 'name' => 'postgres-ca', 'mountPath' => '/etc/ssl/certs/rds-ca.pem', 'subPath' => 'ca.crt', 'readOnly' => true }
    r12_sec_web_pod = find_dep(r12_pg_sec_docs, 'web').dig('spec', 'template', 'spec')
    r12_sec_temp_env = container_env(find_dep(r12_pg_sec_docs, 'temporal'))
    r12_sec_mig_pg = r12_pg_sec_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }
    raise 'caBundleSecret + custom tlsCaFile mismatch' unless (r12_sec_web_pod['volumes'] || []).include?(r12_expected_sec_vol) &&
      (r12_sec_web_pod.dig('containers', 0, 'volumeMounts') || []).include?(r12_expected_subpath_mount) &&
      (r12_sec_mig_pg['volumeMounts'] || []).include?(r12_expected_subpath_mount) &&
      env_value(r12_sec_temp_env, 'POSTGRES_TLS_CA_FILE') == '/etc/ssl/certs/rds-ca.pem' &&
      env_value(r12_sec_temp_env, 'SQL_CA') == '/etc/ssl/certs/rds-ca.pem'

    r12_cm_notes = render_notes(r12_pg_cm_vals)
    raise 'NOTES.txt missing external PostgreSQL CA note' unless r12_cm_notes.include?('Note: External PostgreSQL CA bundle is mounted at /etc/posthog/postgres-ca/ca.crt') &&
      r12_cm_notes.include?('?sslmode=verify-full&sslrootcert=/etc/posthog/postgres-ca/ca.crt') &&
      !r12_cm_notes.include?('WARNING: postgres.external.tls=true without')
    raise 'NOTES.txt missing bundled Temporal tls=true hint when caBundleConfigMap set with tls=false' unless render_notes(r12_pg_tls_off_vals).include?('set postgres.external.tls=true for bundled Temporal')
    raise 'NOTES.txt missing multi-runtime TLS WARNING when tls=true without CA bundle or tlsCaFile' unless render_notes({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.internal', 'tls' => true } }
    }).include?('WARNING: postgres.external.tls=true without postgres.external.caBundleConfigMap/caBundleSecret')

    # Bundled postgres.enabled=true ignores postgres.external.* without altering default migration Job hash.
    r12_bundled_ignored_docs = render({ 'postgres' => { 'enabled' => true, 'external' => { 'caBundleConfigMap' => 'ignored-cm' } } })
    r12_bundled_ignored_job = r12_bundled_ignored_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
    raise 'postgres.external.caBundleConfigMap must be ignored and keep default migration Job hash unchanged when postgres.enabled=true' unless r12_bundled_ignored_job.dig('metadata', 'name') == default_job.dig('metadata', 'name') &&
      !(r12_bundled_ignored_job.dig('spec', 'template', 'spec', 'volumes') || []).any? { |v| v['name'] == 'postgres-ca' }

    # 2) External path-style S3 Data Warehouse (rustfs.enabled=false + warehouse.env.USE_LOCAL_SETUP='true').
    r12_ext_path_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'rustfs' => {
        'enabled' => false,
        'external' => { 'endpoint' => 'http://minio.infra:9000', 'region' => 'eu-west-1', 'forcePathStyle' => true, 'accessKey' => 'minio-ak' }
      },
      'warehouse' => {
        'env' => {
          'USE_LOCAL_SETUP' => 'true',
          'DATAWAREHOUSE_BUCKET' => 'dw-bucket',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'minio.infra:9000',
          'BUCKET_URL' => 's3://dw-bucket/dw-bucket',
          'BUCKET_PATH' => 'dw-bucket'
        }
      }
    }
    r12_ext_path_docs = render(r12_ext_path_vals)
    r12_ext_path_web_env = container_env(find_dep(r12_ext_path_docs, 'web'))
    r12_ext_path_wk_env = container_env(find_dep(r12_ext_path_docs, 'temporal-django-worker'))
    [r12_ext_path_web_env, r12_ext_path_wk_env].each do |wenv|
      raise "external path-style S3 DW missing expected env vars: #{wenv}" unless env_value(wenv, 'USE_LOCAL_SETUP') == 'true' &&
        env_value(wenv, 'DATAWAREHOUSE_LOCAL_BUCKET_REGION') == 'eu-west-1' &&
        env_value(wenv, 'DATAWAREHOUSE_LOCAL_ACCESS_KEY') == 'minio-ak' &&
        wenv.include?({ 'name' => 'DATAWAREHOUSE_LOCAL_ACCESS_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY' } } }) &&
        env_value(wenv, 'DATAWAREHOUSE_BUCKET') == 'dw-bucket' &&
        env_value(wenv, 'DATAWAREHOUSE_BUCKET_DOMAIN') == 'minio.infra:9000'
    end
    r12_ext_path_cm = r12_ext_path_docs.find { |d| d['kind'] == 'ConfigMap' && d['metadata']['name'].end_with?('-assets') }
    r12_ext_path_caddy = r12_ext_path_cm.dig('data', 'Caddyfile')
    raise 'external path-style DW must omit Caddy :8081 and @rustfs-storage' if r12_ext_path_caddy.include?(':8081') || r12_ext_path_caddy.include?('@rustfs-storage')
    r12_ext_path_allow_hosts = xml_texts(r12_ext_path_cm.dig('data', 'clickhouse--server.xml'), '//clickhouse/remote_url_allow_hosts/host_regexp')
    raise "ClickHouse remote_url_allow_hosts missing ^minio\\.infra$: #{r12_ext_path_allow_hosts}" unless r12_ext_path_allow_hosts.include?('^minio\\.infra$')
    r12_ext_path_notes = render_notes(r12_ext_path_vals)
    raise 'NOTES.txt mismatch for external path-style Data Warehouse' unless r12_ext_path_notes.include?('External path-style Data Warehouse (rustfs.enabled=false with USE_LOCAL_SETUP=true)') &&
      !r12_ext_path_notes.include?('WARNING: External Data Warehouse is enabled without literal') &&
      !r12_ext_path_notes.include?('External Data Warehouse (USE_LOCAL_SETUP=false)')

    # useWorkloadIdentity=true + USE_LOCAL_SETUP='true' succeeds with explicit DATAWAREHOUSE_LOCAL_ACCESS_{KEY,SECRET}.
    r12_irsa_path_docs = render({
      'rustfs' => {
        'enabled' => false,
        'external' => { 'endpoint' => 'https://minio.corp.example', 'region' => 'us-west-2', 'forcePathStyle' => true, 'useWorkloadIdentity' => true }
      },
      'warehouse' => {
        'existingSecret' => 'wh-sec',
        'env' => {
          'USE_LOCAL_SETUP' => 'true',
          'DATAWAREHOUSE_BUCKET' => 'dw-bucket',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'minio.corp.example',
          'BUCKET_URL' => 's3://dw-bucket/dw-bucket',
          'BUCKET_PATH' => 'dw-bucket',
          'DATAWAREHOUSE_LOCAL_ACCESS_KEY' => 'explicit-ak'
        },
        'secretEnv' => { 'DATAWAREHOUSE_LOCAL_ACCESS_SECRET' => 'DW_SK' }
      }
    })
    r12_irsa_path_web_env = container_env(find_dep(r12_irsa_path_docs, 'web'))
    raise 'IRSA + USE_LOCAL_SETUP=true must preserve explicit DATAWAREHOUSE_LOCAL_ACCESS_{KEY,SECRET}' unless env_value(r12_irsa_path_web_env, 'DATAWAREHOUSE_LOCAL_ACCESS_KEY') == 'explicit-ak' &&
      r12_irsa_path_web_env.include?({ 'name' => 'DATAWAREHOUSE_LOCAL_ACCESS_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'wh-sec', 'key' => 'DW_SK' } } })

    # rustfs.enabled=false + features.dataWarehouse.enabled=false + USE_LOCAL_SETUP='true' renders USE_LOCAL_SETUP='false' cleanly on runtime & migration.
    r12_no_dw_path_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'http://minio.infra:9000', 'forcePathStyle' => true, 'accessKey' => 'ak' } },
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true' } }
    })
    r12_no_dw_web_env = container_env(find_dep(r12_no_dw_path_docs, 'web'))
    r12_no_dw_mig_pg_env = r12_no_dw_path_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }['env']
    raise 'rustfs=false + dataWarehouse=false + USE_LOCAL_SETUP=true must resolve USE_LOCAL_SETUP=false on runtime and migration' unless env_value(r12_no_dw_web_env, 'USE_LOCAL_SETUP') == 'false' &&
      env_value(r12_no_dw_mig_pg_env, 'USE_LOCAL_SETUP') == 'false'

    # Round-13 self-hosted fixes: plain http:// siteUrl cookie/OAuth defaults, secretless external PG DATABASE_URL alias propagation,
    # explicit trustedIPs single-IP enforcement & IPv6 unwrapping, external DW migration.envFrom separation, and COOKIELESS_REDIS_PORT unset on host override.
    r13_http_vals = { 'siteUrl' => 'http://posthog.local:8000' }
    r13_http_docs = render(r13_http_vals)
    r13_http_web_env = container_env(find_dep(r13_http_docs, 'web'))
    r13_http_cw_env = container_env(find_dep(r13_http_docs, 'celery-worker'))
    r13_http_mig_pg_env = r13_http_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                       .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }['env']
    raise 'plain http:// siteUrl must set SECURE_COOKIES=false and SOCIAL_AUTH_REDIRECT_IS_HTTPS=false on web only' unless env_value(r13_http_web_env, 'SECURE_COOKIES') == 'false' &&
      env_value(r13_http_web_env, 'SOCIAL_AUTH_REDIRECT_IS_HTTPS') == 'false' &&
      !r13_http_cw_env.any? { |e| %w[SECURE_COOKIES SOCIAL_AUTH_REDIRECT_IS_HTTPS].include?(e['name']) } &&
      !r13_http_mig_pg_env.any? { |e| %w[SECURE_COOKIES SOCIAL_AUTH_REDIRECT_IS_HTTPS].include?(e['name']) }
    raise 'plain http:// siteUrl must emit NOTES.txt hint' unless render_notes(r13_http_vals).include?('siteUrl uses plain HTTP')
    r13_https_web_env = container_env(find_dep(default_docs, 'web'))
    raise 'https:// siteUrl must not inject SECURE_COOKIES or SOCIAL_AUTH_REDIRECT_IS_HTTPS' if r13_https_web_env.any? { |e| %w[SECURE_COOKIES SOCIAL_AUTH_REDIRECT_IS_HTTPS].include?(e['name']) } ||
      default_notes.include?('siteUrl uses plain HTTP')
    r13_http_ov_docs = render({
      'siteUrl' => 'http://posthog.local:8000',
      'workloads' => { 'web' => { 'env' => { 'SECURE_COOKIES' => 'true', 'SOCIAL_AUTH_REDIRECT_IS_HTTPS' => nil } } }
    })
    r13_http_ov_env = container_env(find_dep(r13_http_ov_docs, 'web'))
    raise 'explicit workloads.web.env must override SECURE_COOKIES and unset SOCIAL_AUTH_REDIRECT_IS_HTTPS' unless env_value(r13_http_ov_env, 'SECURE_COOKIES') == 'true' &&
      !r13_http_ov_env.any? { |e| e['name'] == 'SOCIAL_AUTH_REDIRECT_IS_HTTPS' }

    # Bug #3: External PostgreSQL without auth.existingSecret or postgres.external.existingSecret still propagates DATABASE_URL overrides to alias vars.
    r13_pg_sl_docs = render({
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.secretless.internal' } },
      'workloads' => {
        'web' => { 'env' => { 'DATABASE_URL' => 'postgres://web:pw@pg.secretless.internal:5432/posthog' } },
        'plugins' => {
          'env' => {
            'DATABASE_URL' => 'postgres://node:pw@pg.secretless.internal:5432/posthog?ssl=1',
            'PERSONS_DATABASE_URL' => 'postgres://persons:pw@pg.secretless.internal:5432/persons',
            'BEHAVIORAL_COHORTS_DATABASE_URL' => nil
          }
        },
        'celery-beat' => { 'env' => { 'DATABASE_URL' => 'postgres://beat:pw@pg.secretless.internal:5432/posthog' } }
      }
    })
    r13_pg_sl_web = container_env(find_dep(r13_pg_sl_docs, 'web'))
    r13_pg_sl_plg = container_env(find_dep(r13_pg_sl_docs, 'plugins'))
    r13_pg_sl_beat = container_env(find_dep(r13_pg_sl_docs, 'celery-beat'))
    raise "secretless external PG web alias propagation failed: #{r13_pg_sl_web}" unless env_value(r13_pg_sl_web, 'PERSONS_DB_READER_URL') == 'postgres://web:pw@pg.secretless.internal:5432/posthog' &&
      env_value(r13_pg_sl_web, 'PERSONS_DB_WRITER_URL') == 'postgres://web:pw@pg.secretless.internal:5432/posthog'
    raise "secretless external PG plugins override/unset mismatch: #{r13_pg_sl_plg}" unless env_value(r13_pg_sl_plg, 'PERSONS_DATABASE_URL') == 'postgres://persons:pw@pg.secretless.internal:5432/persons' &&
      !r13_pg_sl_plg.any? { |e| e['name'] == 'BEHAVIORAL_COHORTS_DATABASE_URL' }
    raise 'secretless external PG must not inject alias vars on celery-beat' if r13_pg_sl_beat.any? { |e| %w[PERSONS_DB_READER_URL PERSONS_DB_WRITER_URL PERSONS_DATABASE_URL BEHAVIORAL_COHORTS_DATABASE_URL].include?(e['name']) }
    r13_pg_sec_docs = render({
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.secretless.internal' } },
      'workloads' => {
        'web' => { 'secretEnv' => { 'DATABASE_URL' => 'WEB_PG_URL' } },
        'plugins' => { 'env' => { 'CUSTOM_PG_HOST' => 'pg2.internal', 'DATABASE_URL' => 'postgres://u:p@$(CUSTOM_PG_HOST)/posthog' } }
      }
    })
    r13_pg_sec_web = container_env(find_dep(r13_pg_sec_docs, 'web'))
    r13_pg_sec_plg = container_env(find_dep(r13_pg_sec_docs, 'plugins'))
    raise 'secretless external PG secretEnv DATABASE_URL must propagate secretKeyRef to web aliases' unless r13_pg_sec_web.include?({ 'name' => 'PERSONS_DB_READER_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'WEB_PG_URL' } } }) &&
      r13_pg_sec_web.include?({ 'name' => 'PERSONS_DB_WRITER_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'WEB_PG_URL' } } })
    raise 'secretless external PG $(...) DATABASE_URL must propagate $(DATABASE_URL) to plugins aliases' unless env_value(r13_pg_sec_plg, 'PERSONS_DATABASE_URL') == '$(DATABASE_URL)' &&
      env_value(r13_pg_sec_plg, 'BEHAVIORAL_COHORTS_DATABASE_URL') == '$(DATABASE_URL)'

    # Bug #5: External DW NOTES.txt and validation check warehouse.envFrom only (never migration.envFrom).
    r13_dw_mig_only_vals = {
      'auth' => { 'existingSecret' => 'ext-sec' },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'accessKey' => 'ak' } },
      'clickhouse' => { 'settings' => { 'remoteUrlAllowHosts' => ['^s3\\.us-east-1\\.amazonaws\\.com$'] } },
      'migration' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'mig-only-sec' } }] }
    }
    raise 'migration.envFrom alone must NOT suppress NOTES.txt unconfigured external DW note' unless render_notes(r13_dw_mig_only_vals).include?('External Data Warehouse (USE_LOCAL_SETUP=false) is enabled without warehouse.env/secretEnv/envFrom bucket settings')
    r13_dw_wh_envfrom_vals = r13_dw_mig_only_vals.merge(
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true' }, 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-sec' } }] }
    )
    render(r13_dw_wh_envfrom_vals)
    raise 'warehouse.envFrom must satisfy external path-style DW validation' if render_notes(r13_dw_wh_envfrom_vals).include?('without warehouse.env/secretEnv/envFrom bucket settings')

    # Bug #4 valid IPv6 forms (full, compressed, embedded IPv4) accepted when mode=explicit.
    r13_valid_ips_docs = render({
      'django' => {
        'proxyTrust' => {
          'mode' => 'explicit',
          'trustedIPs' => ['192.0.2.10', '::1', '2001:db8::', '2001:0db8:85a3:0000:0000:8a2e:0370:7334', '[1:2:3:4:5:6:192.0.2.1]']
        }
      }
    })
    raise 'explicit mode must normalize valid IPv4/IPv6 trustedIPs' unless env_value(container_env(find_dep(r13_valid_ips_docs, 'web')), 'TRUSTED_PROXIES') == '192.0.2.10,::1,2001:db8::,2001:0db8:85a3:0000:0000:8a2e:0370:7334,1:2:3:4:5:6:192.0.2.1'

    # Bug #7: Overriding or unsetting COOKIELESS_REDIS_HOST clears stale external Redis COOKIELESS_REDIS_PORT unless explicitly overridden.
    r13_cl_ff_ov_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.internal', 'port' => 6380 } },
      'workloads' => {
        'feature-flags' => { 'env' => { 'COOKIELESS_REDIS_HOST' => '127.0.0.1' } },
        'ingestion-analytics-processor' => { 'env' => { 'COOKIELESS_REDIS_HOST' => 'cl.internal' } }
      }
    })
    r13_cl_ff_env = container_env(find_dep(r13_cl_ff_ov_docs, 'feature-flags'))
    r13_cl_ig_env = container_env(find_dep(r13_cl_ff_ov_docs, 'ingestion-analytics-processor'))
    raise "COOKIELESS_REDIS_HOST override must unset stale COOKIELESS_REDIS_PORT on feature-flags & ingestion-analytics-processor: ff=#{r13_cl_ff_env}" unless env_value(r13_cl_ff_env, 'COOKIELESS_REDIS_HOST') == '127.0.0.1' &&
      !r13_cl_ff_env.any? { |e| e['name'] == 'COOKIELESS_REDIS_PORT' } &&
      env_value(r13_cl_ig_env, 'COOKIELESS_REDIS_HOST') == 'cl.internal' &&
      !r13_cl_ig_env.any? { |e| e['name'] == 'COOKIELESS_REDIS_PORT' }
    r13_cl_ff_tls_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.internal', 'port' => 6380, 'tls' => true } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.internal', 'port' => 6382 } },
      'workloads' => {
        'feature-flags' => {
          'secretEnv' => { 'COOKIELESS_REDIS_HOST' => 'CUSTOM_CL_HOST' },
          'env' => {}
        }
      }
    })
    r13_cl_ff_tls_env = container_env(find_dep(r13_cl_ff_tls_docs, 'feature-flags'))
    raise 'COOKIELESS_REDIS_HOST secretEnv override must unset fallback Valkey COOKIELESS_REDIS_PORT' unless r13_cl_ff_tls_env.include?({ 'name' => 'COOKIELESS_REDIS_HOST', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'CUSTOM_CL_HOST' } } }) &&
      !r13_cl_ff_tls_env.any? { |e| e['name'] == 'COOKIELESS_REDIS_PORT' }
    r13_cl_ff_nil_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.internal', 'port' => 6380 } },
      'workloads' => { 'feature-flags' => { 'env' => { 'COOKIELESS_REDIS_HOST' => nil } } }
    })
    raise 'COOKIELESS_REDIS_HOST=nil must unset stale COOKIELESS_REDIS_PORT' if container_env(find_dep(r13_cl_ff_nil_docs, 'feature-flags')).any? { |e| %w[COOKIELESS_REDIS_HOST COOKIELESS_REDIS_PORT].include?(e['name']) }
    r13_cl_ff_explicit_port_docs = render({
      'auth' => { 'existingSecret' => 'ext-sec' },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.internal', 'port' => 6380 } },
      'workloads' => { 'feature-flags' => { 'env' => { 'COOKIELESS_REDIS_HOST' => '127.0.0.1', 'COOKIELESS_REDIS_PORT' => '6390' } } }
    })
    raise 'explicit COOKIELESS_REDIS_PORT must be preserved when COOKIELESS_REDIS_HOST is also overridden' unless env_value(container_env(find_dep(r13_cl_ff_explicit_port_docs, 'feature-flags')), 'COOKIELESS_REDIS_PORT') == '6390'

    # Round-14 self-hosted audit fixes (Bugs #1-#8).
    r14_ch_irsa_docs, r14_ch_direct_ov_docs, r14_ch_standalone_wh_docs, r14_ch_dw_off_docs, r14_wh_envfrom_local_docs, r14_wh_envfrom_ext_docs, r14_wh_2file_nil_docs, r14_wh_2file_true_docs, r14_wh_sec_2file_nil_docs, r14_wh_cross_map_docs, r14_bc_ov_docs, r14_bc_secretless_docs, r14_bc_pg_ca_docs, r14_dom_docs, r14_dom_sec_notes, r14_site_case_docs, r14_use_local_nil_docs, r14_redis_vk_docs, r14_unconf_dw_notes = parallel_map([
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'useWorkloadIdentity' => true } },
          'clickhouse' => { 'settings' => { 's3UseEnvironmentCredentials' => true } },
          'warehouse' => {
            'env' => {
              'USE_LOCAL_SETUP' => 'false',
              'DATAWAREHOUSE_BUCKET' => 'r2-dw',
              'DATAWAREHOUSE_BUCKET_DOMAIN' => 'pub.r2.example.test',
              'BUCKET_URL' => 's3://r2-dw/dlt',
              'BUCKET_PATH' => 'dlt',
              'AWS_REGION' => 'auto',
              'AWS_ACCESS_KEY_ID' => 'wh-r2-ak',
              'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://r2.cloudflarestorage.com/dw/'
            },
            'secretEnv' => { 'AWS_SECRET_ACCESS_KEY' => 'WH_R2_SK' }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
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
            'env' => {
              'WAREHOUSE_CLICKHOUSE_S3_REGION' => 'eu-central-1',
              'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID' => 'ch-ro-ak'
            },
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY' => 'CH_RO_SK' }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false', 'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://wh.s3.amazonaws.com/' } },
          'clickhouse' => {
            'env' => { 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID' => 'ch-standalone-ak' },
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY' => 'CH_STANDALONE_SK' }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'features' => { 'dataWarehouse' => { 'enabled' => false } },
          'clickhouse' => {
            'env' => {
              'AWS_REGION' => 'ap-northeast-2',
              'WAREHOUSE_CLICKHOUSE_S3_REGION' => 'eu-west-1',
              'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID' => 'stale-ak'
            },
            'secretEnv' => { 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY' => 'STALE_SK' }
          }
        })
      },
      -> {
        render({
          'warehouse' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }] }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'useWorkloadIdentity' => true } },
          'warehouse' => {
            'env' => { 'USE_LOCAL_SETUP' => nil, 'DATA_WAREHOUSE_REDIS_HOST' => nil, 'AWS_REGION' => nil },
            'envFrom' => [{ 'secretRef' => { 'name' => 'wh-cfg' } }]
          }
        })
      },
      -> {
        render_layers(
          { 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false' } } },
          { 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => nil } } }
        )
      },
      -> {
        render_layers(
          { 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false' } } },
          { 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true' } } }
        )
      },
      -> {
        render_layers(
          { 'auth' => { 'existingSecret' => 'ext-sec' }, 'warehouse' => { 'secretEnv' => { 'USE_LOCAL_SETUP' => 'DW_LOCAL' } } },
          { 'warehouse' => { 'secretEnv' => { 'USE_LOCAL_SETUP' => nil } } }
        )
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'warehouse' => {
            'env' => { 'USE_LOCAL_SETUP' => 'true' },
            'secretEnv' => { 'USE_LOCAL_SETUP' => nil }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'existingSecret' => 'pg-only-sec' } },
          'workloads' => { 'feature-flags' => { 'secretEnv' => { 'BEHAVIORAL_COHORTS_READ_DATABASE_URL' => 'BC_RO_URL' } } }
        })
      },
      -> {
        render({
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext' } }
        }, fast_secrets: false)
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'pg-ca' } },
          'workloads' => {
            'feature-flags' => {
              'env' => {
                'READ_DATABASE_URL' => nil,
                'WRITE_DATABASE_URL' => nil,
                'PERSONS_READ_DATABASE_URL' => nil,
                'PERSONS_WRITE_DATABASE_URL' => nil
              }
            }
          }
        })
      },
      -> {
        render({
          'warehouse' => {
            'env' => {
              'USE_LOCAL_SETUP' => 'true',
              'DATAWAREHOUSE_BUCKET' => 'dw-ext',
              'DATAWAREHOUSE_BUCKET_DOMAIN' => 'minio.infra.svc.cluster.local:9000/dw-ext',
              'BUCKET_URL' => 's3://dw-ext/dw-ext',
              'BUCKET_PATH' => 'dw-ext'
            }
          }
        })
      },
      -> {
        render_notes({
          'warehouse' => {
            'existingSecret' => 'wh-sec',
            'env' => { 'USE_LOCAL_SETUP' => 'true' },
            'secretEnv' => { 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'DW_DOM' }
          }
        })
      },
      -> { render({ 'siteUrl' => 'https://PostHog.Example.Com/' }) },
      -> {
        render({
          'migration' => { 'env' => { 'USE_LOCAL_SETUP' => nil } },
          'workloads' => { 'web' => { 'env' => { 'USE_LOCAL_SETUP' => nil } } }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.ext.internal', 'port' => 6380, 'tls' => true } },
          'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.ext.internal', 'port' => 6382, 'tls' => true, 'passwordSecretKey' => 'VK_PW' } },
          'workloads' => {
            'recording-api' => { 'env' => { 'SESSION_RECORDING_API_REDIS_HOST' => 'replay-redis.internal' } },
            'ingestion-logs' => { 'env' => { 'LOGS_REDIS_HOST' => 'logs-redis.internal' } },
            'plugins' => { 'env' => { 'CDP_VALKEY_HOST' => 'custom-valkey.internal' } },
            'cdp-hogflow-matcher' => { 'env' => { 'CDP_VALKEY_HOST' => nil } }
          }
        })
      },
      -> {
        render_notes({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'accessKey' => 'ak' } }
        })
      }
    ], threads: 6, &:call)

    # Assert Bug #1: ClickHouse warehouse S3 uses WAREHOUSE_CLICKHOUSE_S3_* without leaking global AWS_* env vars.
    r14_ch_env = r14_ch_irsa_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r14_ch_xml = r14_ch_irsa_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "Bug #1: ClickHouse leaked global AWS_* env vars or missed WAREHOUSE_CLICKHOUSE_S3_*: #{r14_ch_env}" if r14_ch_env.any? { |e| e['name'].start_with?('AWS_') } ||
      env_value(r14_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_REGION') != 'auto' ||
      env_value(r14_ch_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') != 'wh-r2-ak' ||
      !r14_ch_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'WH_R2_SK' } } }) ||
      !r14_ch_xml.include?('<access_key_id from_env="WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID"') ||
      !r14_ch_xml.include?('<region from_env="WAREHOUSE_CLICKHOUSE_S3_REGION"') ||
      REXML::XPath.first(REXML::Document.new(r14_ch_xml), '//s3/use_environment_credentials')&.text != 'true'

    r14_ch_dir_env = r14_ch_direct_ov_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r14_ch_dir_xml = r14_ch_direct_ov_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "Bug #1 direct override: ClickHouse WAREHOUSE_CLICKHOUSE_S3_* overrides failed: #{r14_ch_dir_env}" if r14_ch_dir_env.any? { |e| e['name'].start_with?('AWS_') || e['name'] == 'WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN' } ||
      env_value(r14_ch_dir_env, 'WAREHOUSE_CLICKHOUSE_S3_REGION') != 'eu-central-1' ||
      env_value(r14_ch_dir_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') != 'ch-ro-ak' ||
      !r14_ch_dir_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'CH_RO_SK' } } }) ||
      REXML::XPath.first(REXML::Document.new(r14_ch_dir_xml), '//s3/warehouse/use_environment_credentials')&.text != 'false'

    r14_ch_sa_env = r14_ch_standalone_wh_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r14_ch_sa_xml = r14_ch_standalone_wh_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "Bug #1 standalone ClickHouse WAREHOUSE_CLICKHOUSE_S3_* failed: #{r14_ch_sa_env}" unless env_value(r14_ch_sa_env, 'WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID') == 'ch-standalone-ak' &&
      r14_ch_sa_env.include?({ 'name' => 'WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'CH_STANDALONE_SK' } } }) &&
      r14_ch_sa_xml.include?('<access_key_id from_env="WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID"') &&
      REXML::XPath.first(REXML::Document.new(r14_ch_sa_xml), '//s3/warehouse/use_environment_credentials')&.text == 'false'

    r14_ch_off_env = r14_ch_dw_off_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'env')
    r14_ch_off_xml = r14_ch_dw_off_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    raise "Bug #1 DW-off must strip WAREHOUSE_CLICKHOUSE_S3_* while preserving AWS_REGION: #{r14_ch_off_env}" if r14_ch_off_env.any? { |e| e['name'].start_with?('WAREHOUSE_CLICKHOUSE_S3_') } ||
      r14_ch_off_xml.include?('<warehouse>') ||
      env_value(r14_ch_off_env, 'AWS_REGION') != 'ap-northeast-2'

    # Assert Bug #2 & #6: warehouse.envFrom and USE_LOCAL_SETUP: nil do not shadow or re-inject local warehouse defaults.
    dw_shadow_keys = %w[USE_LOCAL_SETUP DATAWAREHOUSE_BUCKET DATAWAREHOUSE_BUCKET_DOMAIN BUCKET_URL BUCKET_PATH DATAWAREHOUSE_LOCAL_BUCKET_REGION DATAWAREHOUSE_LOCAL_ACCESS_KEY DATAWAREHOUSE_LOCAL_ACCESS_SECRET]
    r14_wh_local_web = container_env(find_dep(r14_wh_envfrom_local_docs, 'web'))
    r14_wh_local_mig = r14_wh_envfrom_local_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                                .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.fetch('env')
    raise "Bug #2: warehouse.envFrom on bundled RustFS was shadowed by container.env: #{r14_wh_local_web.map { |e| e['name'] }}" if r14_wh_local_web.any? { |e| dw_shadow_keys.include?(e['name']) } ||
      r14_wh_local_mig.any? { |e| dw_shadow_keys.include?(e['name']) } ||
      env_value(r14_wh_local_web, 'DATA_WAREHOUSE_REDIS_HOST') != 'redis' ||
      r14_wh_envfrom_local_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r14_wh_ext_web = container_env(find_dep(r14_wh_envfrom_ext_docs, 'web'))
    raise "Bug #2: warehouse.envFrom with null unsets leaked shadowed env vars: #{r14_wh_ext_web.map { |e| e['name'] }}" if r14_wh_ext_web.any? { |e| (dw_shadow_keys + %w[DATA_WAREHOUSE_REDIS_HOST DATA_WAREHOUSE_REDIS_PORT AWS_REGION AWS_DEFAULT_REGION]).include?(e['name']) }

    r14_wh_2f_nil_web = container_env(find_dep(r14_wh_2file_nil_docs, 'web'))
    raise "Bug #2: 2-file warehouse.env.USE_LOCAL_SETUP=null must unset USE_LOCAL_SETUP and local DW defaults cleanly: #{r14_wh_2f_nil_web.map { |e| e['name'] }}" if r14_wh_2f_nil_web.any? { |e| dw_shadow_keys.include?(e['name']) } ||
      r14_wh_2file_nil_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r14_wh_2f_true_web = container_env(find_dep(r14_wh_2file_true_docs, 'web'))
    raise 'Bug #2: 2-file warehouse.env.USE_LOCAL_SETUP=true toggle must restore USE_LOCAL_SETUP=true, local DW defaults, and :8081' unless env_value(r14_wh_2f_true_web, 'USE_LOCAL_SETUP') == 'true' &&
      env_value(r14_wh_2f_true_web, 'DATAWAREHOUSE_BUCKET') == 'data-warehouse' &&
      r14_wh_2file_true_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r14_wh_sec_nil_web = container_env(find_dep(r14_wh_sec_2file_nil_docs, 'web'))
    raise "Bug #2: 2-file warehouse.secretEnv.USE_LOCAL_SETUP=null must unset USE_LOCAL_SETUP and disable :8081 consistently: #{r14_wh_sec_nil_web.map { |e| e['name'] }}" if r14_wh_sec_nil_web.any? { |e| dw_shadow_keys.include?(e['name']) } ||
      r14_wh_sec_2file_nil_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r14_wh_cross_web = container_env(find_dep(r14_wh_cross_map_docs, 'web'))
    raise 'Bug #2: warehouse.env USE_LOCAL_SETUP=true alongside secretEnv USE_LOCAL_SETUP=null must enable local DW and :8081 consistently' unless env_value(r14_wh_cross_web, 'USE_LOCAL_SETUP') == 'true' &&
      env_value(r14_wh_cross_web, 'DATAWAREHOUSE_BUCKET') == 'data-warehouse' &&
      r14_wh_cross_map_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }.dig('spec', 'ports').any? { |p| p['port'] == 8081 }

    r14_nil_web = container_env(find_dep(r14_use_local_nil_docs, 'web'))
    r14_nil_mig = r14_use_local_nil_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                        .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-postgres' }.fetch('env')
    raise "Bug #6: USE_LOCAL_SETUP: nil must omit USE_LOCAL_SETUP and local DW defaults on web and migration: web=#{r14_nil_web.map { |e| e['name'] }}" if r14_nil_web.any? { |e| dw_shadow_keys.include?(e['name']) } ||
      r14_nil_mig.any? { |e| dw_shadow_keys.include?(e['name']) }

    # Assert Bug #3: feature-flags wires BEHAVIORAL_COHORTS_READ_DATABASE_URL (including postgres.external.existingSecret overrides and secretless omission).
    r14_def_ff_env = container_env(find_dep(ctx[:default_docs], 'feature-flags'))
    r14_ov_ff_env = container_env(find_dep(r14_bc_ov_docs, 'feature-flags'))
    r14_sl_ff_env = container_env(find_dep(r14_bc_secretless_docs, 'feature-flags'))
    raise 'Bug #3: feature-flags missing default BEHAVIORAL_COHORTS_READ_DATABASE_URL' unless r14_def_ff_env.include?({ 'name' => 'BEHAVIORAL_COHORTS_READ_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'DATABASE_URL' } } })
    raise 'Bug #3: feature-flags BEHAVIORAL_COHORTS_READ_DATABASE_URL override must route to postgres.external.existingSecret' unless r14_ov_ff_env.include?({ 'name' => 'BEHAVIORAL_COHORTS_READ_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-only-sec', 'key' => 'BC_RO_URL' } } })
    raise 'Bug #3: secretless external postgres must omit BEHAVIORAL_COHORTS_READ_DATABASE_URL for envFrom' if r14_sl_ff_env.any? { |e| e['name'] == 'BEHAVIORAL_COHORTS_READ_DATABASE_URL' }
    r14_bc_ca_vols = find_dep(r14_bc_pg_ca_docs, 'feature-flags').dig('spec', 'template', 'spec', 'volumes').to_a
    raise 'Bug #3: feature-flags retaining only BEHAVIORAL_COHORTS_READ_DATABASE_URL must mount postgres-ca' unless r14_bc_ca_vols.any? { |v| v['name'] == 'postgres-ca' }

    # Assert Bug #4: remoteUrlAllowHosts includes explicit warehouse.env.DATAWAREHOUSE_BUCKET_DOMAIN even when rustfs.enabled=true & USE_LOCAL_SETUP=true; secretEnv warns.
    r14_dom_xml = r14_dom_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r14_dom_allow = xml_texts(r14_dom_xml, '//remote_url_allow_hosts/host_regexp')
    raise "Bug #4: remoteUrlAllowHosts missing minio.infra.svc.cluster.local: #{r14_dom_allow}" unless r14_dom_allow.include?('^minio\\.infra\\.svc\\.cluster\\.local$') &&
      r14_dom_allow.include?('^rustfs-storage$')
    raise 'Bug #4: warehouse.secretEnv.DATAWAREHOUSE_BUCKET_DOMAIN with rustfs.enabled=true must warn in NOTES.txt' unless r14_dom_sec_notes.include?('WARNING: External Data Warehouse is enabled without literal')

    # Assert Bug #5: mixed-case siteUrl normalizes hostname to lowercase for Django CSRF/SITE_URL and local warehouse domain.
    r14_site_web = container_env(find_dep(r14_site_case_docs, 'web'))
    raise 'Bug #5: siteUrl host must be lowercased in SITE_URL and DATAWAREHOUSE_BUCKET_DOMAIN' unless env_value(r14_site_web, 'SITE_URL') == 'https://posthog.example.com' &&
      env_value(r14_site_web, 'DATAWAREHOUSE_BUCKET_DOMAIN') == 'posthog.example.com/data-warehouse'

    # Assert Bug #7: overriding or unsetting per-service Redis/Valkey *_HOST clears stale *_PORT, *_TLS, and auto-injected *_PASSWORD.
    r14_rec_env = container_env(find_dep(r14_redis_vk_docs, 'recording-api'))
    r14_logs_env = container_env(find_dep(r14_redis_vk_docs, 'ingestion-logs'))
    r14_plg_env = container_env(find_dep(r14_redis_vk_docs, 'plugins'))
    r14_mat_env = container_env(find_dep(r14_redis_vk_docs, 'cdp-hogflow-matcher'))
    raise "Bug #7: recording-api plain-host override leaked SESSION_RECORDING_API_REDIS_PORT: #{r14_rec_env}" unless env_value(r14_rec_env, 'SESSION_RECORDING_API_REDIS_HOST') == 'replay-redis.internal' &&
      !r14_rec_env.any? { |e| e['name'] == 'SESSION_RECORDING_API_REDIS_PORT' }
    raise "Bug #7: ingestion-logs plain-host override leaked LOGS_REDIS_PORT or LOGS_REDIS_TLS: #{r14_logs_env}" unless env_value(r14_logs_env, 'LOGS_REDIS_HOST') == 'logs-redis.internal' &&
      !r14_logs_env.any? { |e| %w[LOGS_REDIS_PORT LOGS_REDIS_TLS].include?(e['name']) }
    raise "Bug #7: plugins CDP_VALKEY_HOST override leaked CDP_VALKEY_{PORT,TLS,PASSWORD}: #{r14_plg_env}" unless env_value(r14_plg_env, 'CDP_VALKEY_HOST') == 'custom-valkey.internal' &&
      !r14_plg_env.any? { |e| %w[CDP_VALKEY_PORT CDP_VALKEY_TLS CDP_VALKEY_PASSWORD].include?(e['name']) } &&
      env_value(r14_plg_env, 'CDP_EMAIL_ATTACHMENTS_VALKEY_PORT') == '6382' &&
      env_value(r14_plg_env, 'CDP_EMAIL_ATTACHMENTS_VALKEY_TLS') == 'true' &&
      r14_plg_env.include?({ 'name' => 'CDP_EMAIL_ATTACHMENTS_VALKEY_PASSWORD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'VK_PW' } } })
    raise "Bug #7: cdp-hogflow-matcher CDP_VALKEY_HOST:nil leaked CDP_VALKEY_* companion vars: #{r14_mat_env}" if r14_mat_env.any? { |e| e['name'].start_with?('CDP_VALKEY_') }

    # Assert Bug #8: unconfigured external DW with remoteUrlAllowHosts: null emits Note (not bogus WARNING).
    raise "Bug #8: unconfigured external DW NOTES mismatch:\n#{r14_unconf_dw_notes}" unless r14_unconf_dw_notes.include?('Note: External Data Warehouse (USE_LOCAL_SETUP=false) is enabled without warehouse.env/secretEnv/envFrom bucket settings') &&
      !r14_unconf_dw_notes.include?('WARNING: External Data Warehouse is enabled without literal')

    # Round 15 fixes: NOTES.txt null workloads, AWS China IRSA notebook endpoint, and numeric image tags.
    r15_nil_wl_notes, r15_nil_root_wl_notes, r15_dw_envfrom_nil_notes, r15_cn_docs, r15_gov_docs, r15_num_tag_docs = parallel_map([
      -> { render_notes({ 'workloads' => { 'web' => nil, 'celery-worker' => nil } }) },
      -> { render_notes({ 'workloads' => nil }) },
      -> {
        render_notes({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'accessKey' => 'ak' } },
          'workloads' => {
            'web' => nil,
            'celery-worker' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'dw-sec' } }] }
          }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://S3.CN-NORTH-1.AMAZONAWS.COM.CN/', 'region' => 'cn-north-1', 'useWorkloadIdentity' => true } }
        })
      },
      -> {
        render({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-gov-west-1.amazonaws.com', 'region' => 'us-gov-west-1', 'useWorkloadIdentity' => true } }
        })
      },
      -> {
        render({
          'images' => {
            'postgres' => { 'tag' => 19.1, 'digest' => '' },
            'redis' => { 'tag' => 20261130, 'digest' => '' },
            'clickhouse' => { 'tag' => 0, 'digest' => '' }
          }
        })
      }
    ], threads: 6, &:call)

    raise 'R15 Bug #1: null workload entry in NOTES.txt failed to render' unless r15_nil_wl_notes.include?('Site URL:') && r15_nil_root_wl_notes.include?('Site URL:')
    raise "R15 Bug #1: NOTES.txt missed external DW envFrom warning alongside workloads.web=null:\n#{r15_dw_envfrom_nil_notes}" unless r15_dw_envfrom_nil_notes.include?('WARNING: External Data Warehouse is enabled without literal')

    r15_cn_web_env = container_env(find_dep(r15_cn_docs, 'web'))
    r15_cn_hc_env = container_env(find_dep(r15_cn_docs, 'hypercache-server'))
    r15_cn_xml = r15_cn_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r15_cn_allow = xml_texts(r15_cn_xml, '//remote_url_allow_hosts/host_regexp')
    raise "R15 Bug #2: AWS China IRSA must preserve NOTEBOOKS_FRAME_STORE_S3_ENDPOINT and omit static S3 keys: #{r15_cn_web_env}" unless env_value(r15_cn_web_env, 'NOTEBOOKS_FRAME_STORE_S3_ENDPOINT') == 'https://S3.CN-NORTH-1.AMAZONAWS.COM.CN' &&
      !r15_cn_web_env.any? { |e| %w[OBJECT_STORAGE_ACCESS_KEY_ID OBJECT_STORAGE_SECRET_ACCESS_KEY].include?(e['name']) }
    raise "R15 Bug #2: AWS China hypercache-server must still blank SDK OBJECT_STORAGE_ENDPOINT: #{r15_cn_hc_env}" unless env_value(r15_cn_hc_env, 'OBJECT_STORAGE_ENDPOINT') == ''
    raise "R15 Bug #2: AWS China remote_url_allow_hosts mismatch: #{r15_cn_allow}" unless r15_cn_allow.include?('^s3\\.cn-north-1\\.amazonaws\\.com\\.cn$') &&
      !r15_cn_allow.any? { |h| h.end_with?('.amazonaws.com$') }

    r15_gov_web_env = container_env(find_dep(r15_gov_docs, 'web'))
    raise "R15 Bug #2: AWS GovCloud IRSA must still blank NOTEBOOKS_FRAME_STORE_S3_ENDPOINT: #{r15_gov_web_env}" unless env_value(r15_gov_web_env, 'NOTEBOOKS_FRAME_STORE_S3_ENDPOINT') == ''

    r15_pg_img = find_dep(r15_num_tag_docs, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'image')
    r15_rd_img = find_dep(r15_num_tag_docs, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'image')
    r15_ch_tag = r15_num_tag_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'image', 'tag')
    raise "R15 Bug #3: numeric image tags failed to render cleanly: pg=#{r15_pg_img}, redis=#{r15_rd_img}, ch=#{r15_ch_tag}" unless r15_pg_img.end_with?(':19.1') &&
      r15_rd_img.end_with?(':20261130') &&
      r15_ch_tag == '0'

    # Round 16 fixes: urlParse/$(VAR) allowlist safety, CDP_SEALED_STATE_KEYS, Caddy :8081 HTTP & XFP, DATABASE_URL:nil aliases, initSecurityContext runAsGroup, and schema/NOTES hygiene.
    r16_var_wh_vals = {
      'warehouse' => {
        'env' => {
          'S3_HOST' => 'minio.internal',
          'S3_PORT' => '9000',
          'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://$(S3_HOST):$(S3_PORT)/',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => '$(WH_BUCKET).s3.us-east-1.amazonaws.com'
        }
      }
    }
    r16_bad_wh_vals = {
      'warehouse' => {
        'env' => {
          'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://${S3_USER}:${S3_PASS}@s3.internal:9000/',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => '[::1::2]'
        }
      }
    }
    r16_var_wh_docs, r16_var_wh_notes, r16_bad_wh_docs, r16_bad_wh_notes, r16_ext_sec_docs, r16_caddy_cidr_docs, r16_db_nil_docs, r16_gid_docs, r16_sched_trim_docs, r16_wh_envfrom_notes = parallel_map([
      -> { render(r16_var_wh_vals) },
      -> { render_notes(r16_var_wh_vals) },
      -> { render(r16_bad_wh_vals) },
      -> { render_notes(r16_bad_wh_vals) },
      -> { render({ 'auth' => { 'existingSecret' => 'ext-sec' } }) },
      -> { render({ 'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] } }) },
      -> {
        render({
          'auth' => { 'existingSecret' => 'my-runtime' },
          'workloads' => {
            'web' => { 'secretEnv' => { 'DATABASE_URL' => nil } },
            'plugins' => { 'secretEnv' => { 'DATABASE_URL' => nil, 'PERSONS_DATABASE_URL' => 'CUSTOM_PERSONS_URL' } }
          }
        })
      },
      -> { render({ 'workloads' => { 'plugins' => { 'podSecurityContext' => { 'runAsUser' => 2000 } } } }) },
      -> {
        render({
          'temporal' => { 'schedules' => { 'mode' => '' } },
          'workloads' => { 'web' => { 'secretEnv' => { 'FOO' => '  TRIM_KEY  ' } } }
        })
      },
      -> {
        render_notes({
          'auth' => { 'existingSecret' => 'ext-sec' },
          'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.ext', 'tls' => true } },
          'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.ext', 'tls' => true } },
          'warehouse' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'wh-redis-cfg' } }] }
        })
      }
    ], threads: 6, &:call)

    r16_var_wh_xml = r16_var_wh_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r16_var_wh_allow = xml_texts(r16_var_wh_xml, '//remote_url_allow_hosts/host_regexp')
    raise "R16 Bug #1: remote_url_allow_hosts leaked Kubelet $(VAR) regex: #{r16_var_wh_allow}" if r16_var_wh_allow.any? { |h| h.include?('$(') }
    raise "R16 Bug #1: dynamic $(VAR) warehouse endpoint must emit remoteUrlAllowHosts warning in NOTES.txt:\n#{r16_var_wh_notes}" unless r16_var_wh_notes.include?('WARNING: External Data Warehouse is enabled without literal')

    r16_bad_wh_xml = r16_bad_wh_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')
    r16_bad_wh_allow = xml_texts(r16_bad_wh_xml, '//remote_url_allow_hosts/host_regexp')
    raise "R16 Bug #1: unparseable userinfo/bracket warehouse endpoints leaked into remote_url_allow_hosts: #{r16_bad_wh_allow}" if r16_bad_wh_allow.any? { |h| h.include?('s3\\.internal') || h.include?('::1') }
    raise "R16 Bug #1: unparseable userinfo/bracket warehouse endpoint must emit remoteUrlAllowHosts warning in NOTES.txt:\n#{r16_bad_wh_notes}" unless r16_bad_wh_notes.include?('WARNING: External Data Warehouse is enabled without literal')

    r16_rt_sec = default_docs.find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == 'arch-runtime' }
    r16_seal_val = Base64.strict_decode64(r16_rt_sec.dig('data', 'CDP_SEALED_STATE_KEYS').to_s)
    raise "R16 Bug #2: generated Secret missing 32-byte CDP_SEALED_STATE_KEYS (got #{r16_seal_val.bytesize})" unless r16_seal_val.bytesize == 32
    %w[plugins cdp-hogflow-scheduler cdp-hogflow-matcher cdp-data-warehouse-events].each do |cdp_svc|
      def_entry = container_env(find_dep(default_docs, cdp_svc)).find { |e| e['name'] == 'CDP_SEALED_STATE_KEYS' }
      ext_entry = container_env(find_dep(r16_ext_sec_docs, cdp_svc)).find { |e| e['name'] == 'CDP_SEALED_STATE_KEYS' }
      raise "R16 Bug #2: #{cdp_svc} missing CDP_SEALED_STATE_KEYS in default render: #{def_entry}" unless def_entry == { 'name' => 'CDP_SEALED_STATE_KEYS', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'CDP_SEALED_STATE_KEYS' } } }
      raise "R16 Bug #2: #{cdp_svc} must mount CDP_SEALED_STATE_KEYS with optional=true under auth.existingSecret: #{ext_entry}" unless ext_entry == { 'name' => 'CDP_SEALED_STATE_KEYS', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-sec', 'key' => 'CDP_SEALED_STATE_KEYS', 'optional' => true } } }
    end

    r16_caddy = r16_caddy_cidr_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'Caddyfile')
    r16_wh_https = r16_caddy[/@warehouse-https \{\n[^}]+\}/].to_s
    r16_wh_ui_https = r16_caddy[/@warehouse-ui-https \{\n[^}]+\}/].to_s
    raise "R16 Bug #4: Caddy :8081 HTTPS matchers must accept case-insensitive/multi-hop X-Forwarded-Proto:\n#{r16_caddy}" unless r16_wh_https.include?('header_regexp X-Forwarded-Proto (?i)^\s*https(?:\s*,|\s*$)') &&
      r16_wh_ui_https.include?('header_regexp X-Forwarded-Proto (?i)^\s*https(?:\s*,|\s*$)')
    raise "R16 Bug #4: Caddy :8081 missing @warehouse-ui 307 redirect for /data-warehouse:\n#{r16_caddy}" unless r16_caddy.include?("@warehouse-ui {\n\t\tpath /data-warehouse /data-warehouse/\n\t}\n\thandle @warehouse-ui {\n\t\tredir https://posthog.example.test{uri} 307\n\t}")

    r16_db_web_env = container_env(find_dep(r16_db_nil_docs, 'web'))
    r16_db_plg_env = container_env(find_dep(r16_db_nil_docs, 'plugins'))
    raise "R16 Bug #5: web DATABASE_URL:nil leaked derived DB aliases: #{r16_db_web_env}" if r16_db_web_env.any? { |e| %w[DATABASE_URL PERSONS_DB_READER_URL PERSONS_DB_WRITER_URL].include?(e['name']) }
    raise "R16 Bug #5: plugins DATABASE_URL:nil leaked or dropped explicit alias: #{r16_db_plg_env}" if r16_db_plg_env.any? { |e| %w[DATABASE_URL BEHAVIORAL_COHORTS_DATABASE_URL].include?(e['name']) } ||
      !r16_db_plg_env.include?({ 'name' => 'PERSONS_DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'my-runtime', 'key' => 'CUSTOM_PERSONS_URL' } } })

    r16_plg_spec = find_dep(r16_gid_docs, 'plugins').dig('spec', 'template', 'spec')
    r16_plg_wait_sec = r16_plg_spec['initContainers'].find { |c| c['name'] == 'wait-for-migration' }.fetch('securityContext')
    r16_plg_copy_sec = r16_plg_spec['initContainers'].find { |c| c['name'] == 'copy-image-assets' }.fetch('securityContext')
    raise "R16 Bug #6: plugins Pod or initContainers mismatched runAsUser/runAsGroup: pod=#{r16_plg_spec['securityContext']} wait=#{r16_plg_wait_sec} copy=#{r16_plg_copy_sec}" unless r16_plg_spec.dig('securityContext', 'runAsUser') == 2000 &&
      r16_plg_spec.dig('securityContext', 'runAsGroup') == 10001 &&
      r16_plg_wait_sec['runAsUser'] == 2000 && r16_plg_wait_sec['runAsGroup'] == 10001 &&
      r16_plg_copy_sec['runAsUser'] == 2000 && r16_plg_copy_sec['runAsGroup'] == 10001

    r16_foo_ref = container_env(find_dep(r16_sched_trim_docs, 'web')).find { |e| e['name'] == 'FOO' }
    r16_sched_job = r16_sched_trim_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
    raise 'R16 Bug #8: temporal.schedules.mode="" must render temporal-schedules Job with self-hosted TEMPORAL_SCHEDULES_MODE' unless r16_sched_job &&
      env_value(r16_sched_job.dig('spec', 'template', 'spec', 'containers', 0, 'env'), 'TEMPORAL_SCHEDULES_MODE') == 'self-hosted'
    raise "R16 Bug #8: secretEnv key value must be trimmed: #{r16_foo_ref}" unless r16_foo_ref == { 'name' => 'FOO', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'arch-runtime', 'key' => 'TRIM_KEY' } } }
    raise "R16 Bug #8: warehouse.envFrom must suppress DWH Redis warning in NOTES.txt:\n#{r16_wh_envfrom_notes}" if r16_wh_envfrom_notes.include?('WARNING: Upstream Data Warehouse V3 pipeline locks')

    # Parallel negative validation checks for Parts E, F, H, and Round-6/8/9/12/13/14/15/16 guards.
    assert_errors([
      { values: { 'siteUrl' => 'https://posthog.example.com:' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://[2001:db8::1]:' }, error: 'siteUrl is required' },
      { values: { 'auth' => { 'existingSecret' => 'ext-sec' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com:', 'accessKey' => 'ak' } } }, error: 'valid http(s):// URL' },
      { values: { 'workloads' => { 'recording-rasterizer' => { 'autoscaling' => { 'enabled' => true, 'managedExternally' => true, 'minReplicas' => 0, 'maxReplicas' => 3 } } } }, error: 'cannot both be true' },
      { values: { 'workloads' => { 'recording-rasterizer' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3 } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3 } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3, 'targetCPUUtilizationPercentage' => nil, 'targetMemoryUtilizationPercentage' => 80 } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3, 'metrics' => [{ 'type' => 'ContainerResource', 'containerResource' => { 'name' => 'cpu', 'container' => 'web', 'target' => { 'type' => 'Utilization', 'averageUtilization' => 80 } } }] } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3, 'metrics' => [{ 'type' => 'Resource', 'resource' => { 'name' => 'memory', 'target' => { 'type' => 'Utilization', 'averageUtilization' => 80 } } }] } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'minReplicas' => 0, 'maxReplicas' => 3, 'targetCPUUtilizationPercentage' => nil, 'metrics' => [r9_pods_metric] } } } }, error: 'requires at least one Object or External metric' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['https://etcd-0.internal:2379'] } } }, error: 'must use plaintext http://' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://user:s3cr3t@etcd-0.internal:2379'] } } }, error: 'must not contain userinfo/credentials' },
      { values: { 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['https://user:s3cr3t@etcd-0.internal:2379'] } } }, error: 'must not contain userinfo/credentials' },
      { values: { 'redis' => { 'enabled' => false, 'external' => { 'host' => 'r.internal', 'pythonUrlSecretKey' => 'PY_URL' } } }, error: 'redis.external.pythonUrlSecretKey requires auth.existingSecret' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'fd00::1' } } }, error: 'cannot be a raw IPv6 literal when bundled temporal.enabled=true' },
      { values: { 'images' => { 'clickhouse' => nil } }, error: 'Operator image configuration is missing or null' },
      { values: { 'images' => { 'capture' => nil } }, error: 'Image "capture" is missing or null in values' },
      { values: { 'clusterDomain' => 'cluster.local..' }, error: 'clusterDomain' },
      { values: { 'temporal' => { 'schedules' => { 'mode' => 'invalid' } } }, error: 'value must be one of' },
      { values: { 'temporal' => { 'enabled' => false, 'external' => { 'host' => 't.ext', 'tls' => false, 'clientCertSecretKey' => 'CERT', 'clientKeySecretKey' => 'KEY', 'clientRootCaSecretKey' => 'CA' } } }, error: 'require temporal.external.tls=true' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'temporal' => { 'enabled' => false, 'external' => { 'host' => 't.ext', 'tls' => true } } }, error: 'requires all three of clientRootCaSecretKey, clientCertSecretKey, and clientKeySecretKey' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'temporal' => { 'enabled' => false, 'external' => { 'host' => 't.ext', 'tls' => true, 'clientCertSecretKey' => 'CERT' } } }, error: 'requires all three of clientRootCaSecretKey, clientCertSecretKey, and clientKeySecretKey' },
      { values: { 'workloads' => { 'valkey' => { 'dataService' => nil, 'replicas' => 2 } } }, error: 'workloads.valkey.replicas must be 1' },
      { values: { 'workloads' => { 'valkey' => { 'replicas' => 2 } } }, error: 'workloads.valkey.replicas must be 1' },
      { values: { 'workloads' => { 'valkey' => { 'strategy' => { 'type' => 'RollingUpdate' } } } }, error: 'workloads.valkey.strategy.type must be Recreate' },
      { values: { 'workloads' => { 'valkey' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 3 } } } }, error: 'workloads.valkey.autoscaling is not supported' },
      { values: { 'workloads' => { 'temporal' => { 'replicas' => 2 } } }, error: 'workloads.temporal.replicas must be 1' },
      { values: { 'workloads' => { 'temporal' => { 'strategy' => { 'type' => 'RollingUpdate' } } } }, error: 'workloads.temporal.strategy.type must be Recreate' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['   '] } } }, error: 'django.proxyTrust.mode=explicit requires trustedIPs' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'cm', 'caBundleSecret' => 'sec' } } }, error: 'mutually exclusive' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'cm', 'caBundleKey' => '  ' } } }, error: 'postgres.external.caBundleKey must be a non-empty key name' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'cm', 'caBundleKey' => 'dir/ca.crt' } } }, error: 'without path separators or whitespace' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'cm', 'caBundleKey' => '..' } } }, error: 'without path separators or whitespace' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleConfigMap' => 'cm', 'tlsCaFile' => 'relative/ca.crt' } } }, error: "without '..' or whitespace" },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'caBundleSecret' => 'sec', 'tlsCaFile' => '/etc/../ca.crt' } } }, error: "without '..' or whitespace" },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'tlsCaFile' => 'relative/ca.crt' } } }, error: "without '..' or whitespace" },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.ext', 'tlsCaFile' => '/etc/ssl/' } } }, error: "without '..' or whitespace" },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'http://minio.infra:9000', 'forcePathStyle' => true, 'accessKey' => 'ak' } }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true', 'DATAWAREHOUSE_BUCKET' => 'dw', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'minio.infra:9000', 'BUCKET_URL' => 's3://dw/dw' } } }, error: 'requires DATAWAREHOUSE_BUCKET, DATAWAREHOUSE_BUCKET_DOMAIN, BUCKET_URL, and BUCKET_PATH' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://minio.corp.example', 'forcePathStyle' => true, 'useWorkloadIdentity' => true } }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true', 'DATAWAREHOUSE_BUCKET' => 'dw', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'minio.corp.example', 'BUCKET_URL' => 's3://dw/dw', 'BUCKET_PATH' => 'dw' } } }, error: 'requires DATAWAREHOUSE_LOCAL_ACCESS_KEY and DATAWAREHOUSE_LOCAL_ACCESS_SECRET' },
      { values: { 'auth' => { 'existingSecret' => 'ext' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'http://minio.infra:9000', 'forcePathStyle' => true, 'accessKey' => 'ak' } }, 'migration' => { 'envFrom' => [{ 'secretRef' => { 'name' => 'mig-sec' } }] }, 'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'true' } } }, error: 'requires DATAWAREHOUSE_BUCKET, DATAWAREHOUSE_BUCKET_DOMAIN, BUCKET_URL, and BUCKET_PATH' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['10.1.0.0/16'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['2001:db8::/64'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['10.0.0.1:8080'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['[2001:db8::1]:8080'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['[10.0.0.1]'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['256.0.0.1'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['010.0.0.1'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['2001:db8:::1'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['::1::2'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['1:2:3:4:5:6::1.2.3.4'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => ['proxy.local'] } } }, error: 'must be a single IPv4 or IPv6 address' },
      { values: { 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => 0 } } }, error: 'dataWarehouseExtractExpirationDays' },
      { values: { 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => -1 } } }, error: 'dataWarehouseExtractExpirationDays' },
      { values: { 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => 'thirty' } } }, error: 'dataWarehouseExtractExpirationDays' },
      { values: { 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => true } } }, error: 'dataWarehouseExtractExpirationDays' },
      { values: { 'images' => { 'postgres' => { 'tag' => true } } }, error: 'got boolean' },
      { values: { 'siteUrl' => 'https://posthog.example.com:443a' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://[2001:db8::1' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://[::1::2]' }, error: 'siteUrl is required' },
      { values: { 'siteUrl' => 'https://[127.0.0.1]' }, error: 'siteUrl is required' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.internal/%zz', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://${USER}:${PASS}@s3.internal:9000', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://user[1]@s3.internal', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://[::1::2]', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://[127.0.0.1]', 'useWorkloadIdentity' => true } } }, error: 'valid http(s):// URL' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'useWorkloadIdentity' => 'false' } } }, error: 'got string' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.us-east-1.amazonaws.com', 'accessKey' => 'ak', 'forcePathStyle' => 'false' } } }, error: 'got string' },
      { values: { 'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.ext', 'tls' => 'false' } } }, error: 'got string' },
      { values: { 'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.ext', 'tls' => 'false' } } }, error: 'got string' },
      { values: { 'clickhouse' => { 'settings' => { 's3UseEnvironmentCredentials' => 'false' } } }, error: 'got string' },
      { values: { 'kafka' => { 'keepTopics' => 'false' } }, error: 'got string' },
      { values: { 'workloads' => { 'web' => { 'secretEnv' => { 'FOO' => '   ' } } } }, error: 'does not match pattern' }
    ], threads: 2)
  end
end
