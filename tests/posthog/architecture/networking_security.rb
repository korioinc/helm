# Domain 2: Networking, Ingress/HTTPRoute, ClickHouse/Keeper/Kafka observability,
# non-root & OpenShift security invariants, and Round 2–4 fixes.
module ArchitectureNetworkingSecurity
  def self.run(ctx)
    default_docs = ctx[:default_docs]
    default_notes = ctx[:default_notes]
    caddyfile = ctx[:caddyfile]
    default_srv_xml_str = ctx[:default_srv_xml_str]
    default_users_xml_str = ctx[:default_users_xml_str]
    default_job = ctx[:default_job]
    ch_probe_cmd = ctx[:ch_probe_cmd]
    billing_grants = ctx[:billing_grants]
    signals_grants = ctx[:signals_grants]
    ext_docs = ctx[:ext_docs]
    sms = ctx[:ext_sms]
    patched_rust_tls_images = ctx[:patched_rust_tls_images]

    # ---------------------------------------------------------------------------
    # Part C: Round 2 Bug Fixes & P0/P1/P2 Architecture Enhancements
    # ---------------------------------------------------------------------------

    # C1. capture-logs management port 8080, feature-flags / hypercache-server ENABLE_METRICS + /_startup, warehouse-load-worker service: false.
    cap_logs_dep = find_dep(default_docs, 'capture-logs')
    cap_logs_c = cap_logs_dep.dig('spec', 'template', 'spec', 'containers', 0)
    raise 'capture-logs must expose both 4318 and 8080' unless cap_logs_c['ports'].map { |p| p['containerPort'] } == [4318, 8080]
    raise 'capture-logs missing MANAGEMENT_BIND_PORT=8080' unless env_value(cap_logs_c['env'], 'MANAGEMENT_BIND_PORT') == '8080' &&
      env_value(cap_logs_c['env'], 'MANAGEMENT_BIND_HOST') == '0.0.0.0'
    cap_logs_sm = sms.find { |d| d.dig('metadata', 'name') == 'arch-capture-logs' }
    raise 'capture-logs ServiceMonitor must scrape p8080' unless cap_logs_sm.dig('spec', 'endpoints', 0, 'port') == 'p8080'

    ff_c = find_dep(default_docs, 'feature-flags').dig('spec', 'template', 'spec', 'containers', 0)
    hc_c = find_dep(default_docs, 'hypercache-server').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'feature-flags must set ENABLE_METRICS=true and /_startup probe' unless env_value(ff_c['env'], 'ENABLE_METRICS') == 'true' &&
      ff_c.dig('startupProbe', 'httpGet') == { 'path' => '/_startup', 'port' => 3001 }
    raise 'hypercache-server must set ENABLE_METRICS=true' unless env_value(hc_c['env'], 'ENABLE_METRICS') == 'true'

    wlw_c = find_dep(default_docs, 'warehouse-load-worker').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'warehouse-load-worker must have startupProbe on 8080' unless wlw_c.dig('startupProbe', 'httpGet') == { 'path' => '/_liveness', 'port' => 8080 }
    raise 'warehouse-load-worker must NOT create a Service (service: false)' if default_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'warehouse-load-worker' }

    # C2. Celery Beat split + scalable celery-worker + startupProbes + minReadySeconds + browserless preStop + runAsNonRoot + seccomp + 0440 secret mode.
    cw_dep = find_dep(default_docs, 'celery-worker')
    cb_dep = find_dep(default_docs, 'celery-beat')
    raise 'celery-worker must not run --with-scheduler' if cw_dep.dig('spec', 'template', 'spec', 'containers', 0, 'args').include?('--with-scheduler')
    raise 'celery-worker must set minReadySeconds=10' unless cw_dep.dig('spec', 'minReadySeconds') == 10
    raise 'celery-beat must run docker-worker-beat with RollingUpdate strategy' unless cb_dep.dig('spec', 'strategy', 'type') == 'RollingUpdate' &&
      cb_dep.dig('spec', 'template', 'spec', 'containers', 0, 'args') == ['./bin/docker-worker-beat']
    raise 'web must have startupProbe' unless find_dep(default_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'startupProbe', 'httpGet') == { 'path' => '/_livez', 'port' => 8000 }
    raise 'plugins must have startupProbe' unless find_dep(default_docs, 'plugins').dig('spec', 'template', 'spec', 'containers', 0, 'startupProbe', 'httpGet') == { 'path' => '/_health', 'port' => 6738 }
    raise 'browserless must have preStop sleep 5 and runAsNonRoot' unless find_dep(default_docs, 'browserless').dig('spec', 'template', 'spec', 'containers', 0, 'lifecycle', 'preStop', 'sleep', 'seconds') == 5 &&
      find_dep(default_docs, 'browserless').dig('spec', 'template', 'spec', 'securityContext', 'runAsNonRoot') == true
    %w[postgres-db redis valkey etcd rustfs-storage temporal].each do |ds|
      c = find_dep(default_docs, ds).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{ds} missing startupProbe or livenessProbe" unless c['startupProbe'] && c['livenessProbe']
    end
    etcd_env = container_env(find_dep(default_docs, 'etcd'))
    raise 'etcd missing auto-compaction and 1.5GiB quota env vars' unless env_value(etcd_env, 'ETCD_AUTO_COMPACTION_MODE') == 'periodic' &&
      env_value(etcd_env, 'ETCD_AUTO_COMPACTION_RETENTION') == '1h' &&
      env_value(etcd_env, 'ETCD_QUOTA_BACKEND_BYTES') == '1610612736'
    raise 'etcd ServiceMonitor missing when serviceMonitor enabled' unless sms.any? { |d| d.dig('metadata', 'name') == 'arch-etcd' && d.dig('spec', 'endpoints', 0, 'port') == 'p2379' }
    raise 'ClickHouse ServiceMonitor missing when serviceMonitor enabled' unless sms.any? { |d| d.dig('metadata', 'name') == 'arch-clickhouse' && d.dig('spec', 'endpoints', 0, 'port') == 'metrics' }
    raise 'ClickHouse extraConfig.prometheus missing port 9363 when serviceMonitor enabled' unless ext_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'port') == 9363 &&
      !ext_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml').include?('<prometheus>')
    raise 'ClickHouse Service/clickhouse missing metrics port 9363 when serviceMonitor enabled' unless ext_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }.dig('spec', 'ports').any? { |p| p['name'] == 'metrics' && p['port'] == 9363 }

    # Global seccompProfile and rotation-friendly directory+items secret volume with defaultMode 0440 (288 decimal) on rustfs-storage (with fsGroup 10001).
    web_def_pod = find_dep(default_docs, 'web').dig('spec', 'template', 'spec')
    raise 'web pod missing RuntimeDefault seccompProfile' unless web_def_pod.dig('securityContext', 'seccompProfile', 'type') == 'RuntimeDefault'
    rustfs_def_pod = find_dep(default_docs, 'rustfs-storage').dig('spec', 'template', 'spec')
    rs_vol = rustfs_def_pod['volumes'].find { |v| v['name'] == 'runtime-secrets' }
    rs_mount = rustfs_def_pod.dig('containers', 0, 'volumeMounts').find { |m| m['name'] == 'runtime-secrets' }
    raise "rustfs-storage secret mount must use directory+items with defaultMode 0440 (288) and no subPath: #{rs_vol} / #{rs_mount}" unless rs_vol&.dig('secret', 'defaultMode') == 288 &&
      rs_vol.dig('secret', 'items') == [{ 'key' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY', 'path' => 'password' }] &&
      rs_mount == { 'name' => 'runtime-secrets', 'mountPath' => '/run/secrets/rustfs', 'readOnly' => true }
    raise 'rustfs-storage must keep fsGroup 10001 alongside RuntimeDefault seccompProfile' unless rustfs_def_pod.dig('securityContext', 'fsGroup') == 10001 &&
      rustfs_def_pod.dig('securityContext', 'seccompProfile', 'type') == 'RuntimeDefault'
    %w[kafka-controller kafka-broker].each do |pool|
      p_sc = default_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == pool }.dig('spec', 'template', 'pod', 'securityContext')
      raise "#{pool} must preserve Strimzi fsGroup 0 alongside RuntimeDefault seccompProfile: #{p_sc}" unless p_sc == { 'fsGroup' => 0, 'seccompProfile' => { 'type' => 'RuntimeDefault' } }
    end
    eo_sc = default_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'entityOperator', 'template', 'pod', 'securityContext')
    raise "stateless entityOperator pod must not inject fsGroup: #{eo_sc}" unless eo_sc == { 'seccompProfile' => { 'type' => 'RuntimeDefault' } }
    kf_fsg_2000, kf_no_seccomp, kf_fsg_only = parallel_map([
      -> { render({ 'podSecurityContext' => { 'fsGroup' => 2000 } }) },
      -> { render({ 'podSecurityContext' => { 'seccompProfile' => nil } }) },
      -> { render({ 'podSecurityContext' => { 'seccompProfile' => nil, 'fsGroup' => 2000 } }) }
    ], threads: 3, &:call)
    raise 'KafkaNodePool must honor explicit global podSecurityContext.fsGroup' unless kf_fsg_2000.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'securityContext') == { 'fsGroup' => 2000, 'seccompProfile' => { 'type' => 'RuntimeDefault' } }
    raise 'KafkaNodePool must omit template.pod.securityContext when seccompProfile is null so Strimzi defaults apply' if kf_no_seccomp.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod').key?('securityContext')
    raise 'KafkaNodePool must preserve explicit fsGroup even when seccompProfile is null' unless kf_fsg_only.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }.dig('spec', 'template', 'pod', 'securityContext') == { 'fsGroup' => 2000 }

    # C3. Partial resources deep-merge, numeric env formatting, BYO etcd/temporal + per-store existingSecret, disabled warehouse with external rustfs, no S3 key leak into DATAWAREHOUSE_LOCAL_*.
    c3_docs = render({
      'images' => patched_rust_tls_images,
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'ext-r.internal', 'tls' => true, 'existingSecret' => 'redis-only-secret', 'urlSecretKey' => 'R_URL' } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => 'ext-v.internal', 'tls' => true, 'existingSecret' => 'valkey-only-secret', 'passwordSecretKey' => 'V_PW' } },
      'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://etcd-0:2379', 'http://etcd-1:2379'] } },
      'temporal' => { 'enabled' => false, 'external' => { 'host' => 'ext-temporal.internal', 'port' => 7244 } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.example.com',
          'accessKey' => 'ext-ak',
          'existingSecret' => 's3-only-secret'
        }
      },
      'features' => { 'dataWarehouse' => { 'enabled' => false } },
      'workloads' => {
        'capture' => {
          'resources' => { 'limits' => { 'memory' => '4Gi' } },
          'env' => { 'MAX_PAYLOAD_BYTES' => 2_000_000 }
        },
        'capture-ai' => { 'resources' => {} }
      }
    })
    cap_c3 = find_dep(c3_docs, 'capture').dig('spec', 'template', 'spec', 'containers', 0)
    raise "partial resources merge failed: #{cap_c3['resources']}" unless cap_c3['resources'] == {
      'requests' => { 'cpu' => '100m', 'memory' => '256Mi' },
      'limits' => { 'memory' => '4Gi' }
    }
    raise "numeric env scientific notation bug: #{env_value(cap_c3['env'], 'MAX_PAYLOAD_BYTES')}" unless env_value(cap_c3['env'], 'MAX_PAYLOAD_BYTES') == '2000000'
    raise 'explicit empty resources {} must clear global resources' unless find_dep(c3_docs, 'capture-ai').dig('spec', 'template', 'spec', 'containers', 0, 'resources').nil?
    %w[etcd temporal].each do |svc|
      raise "BYO #{svc} must omit bundled Deployment" if find_dep(c3_docs, svc)
      raise "BYO #{svc} must omit bundled Service" if c3_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == svc }
    end
    raise 'BYO etcd must omit etcd PVC' if c3_docs.any? { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'etcd' }
    c3_web_env = container_env(find_dep(c3_docs, 'web'))
    raise 'per-store redis existingSecret failed' unless c3_web_env.include?({ 'name' => 'REDIS_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'redis-only-secret', 'key' => 'R_URL' } } })
    raise 'per-store rustfs existingSecret failed' unless c3_web_env.include?({ 'name' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 's3-only-secret', 'key' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY' } } })
    raise 'external temporal host/port failed' unless env_value(c3_web_env, 'TEMPORAL_HOST') == 'ext-temporal.internal' &&
      env_value(c3_web_env, 'TEMPORAL_PORT') == '7244'
    raise 'per-store valkey existingSecret failed' unless container_env(find_dep(c3_docs, 'plugins')).include?({ 'name' => 'CDP_VALKEY_PASSWORD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'valkey-only-secret', 'key' => 'V_PW' } } })
    %w[personhog-router-leader personhog-leader personhog-identity personhog-writer personhog-changelog-relay].each do |pw|
      pw_env = container_env(find_dep(c3_docs, pw))
      raise "BYO etcd multi-endpoint failed on #{pw}" unless env_value(pw_env, 'ETCD_ENDPOINTS') == 'http://etcd-0:2379,http://etcd-1:2379'
    end
    c3_etcd_init_env = c3_docs.find { |d| d['kind'] == 'Job' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'personhog-etcd-init' }.fetch('env')
    raise 'BYO etcd multi-endpoint failed on personhog-etcd-init' unless env_value(c3_etcd_init_env, 'ETCD_ENDPOINTS') == 'http://etcd-0:2379,http://etcd-1:2379'

    # Non-local warehouse (USE_LOCAL_SETUP=false) must NOT leak general OBJECT_STORAGE keys into DATAWAREHOUSE_LOCAL_*.
    ext_wh_web_env = container_env(find_dep(render({
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false', 'DATAWAREHOUSE_BUCKET' => 'b', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'd', 'BUCKET_URL' => 's3://b/p', 'BUCKET_PATH' => 'p' } }
    }), 'web'))
    %w[DATAWAREHOUSE_LOCAL_ACCESS_KEY DATAWAREHOUSE_LOCAL_ACCESS_SECRET DATAWAREHOUSE_LOCAL_BUCKET_REGION].each do |k|
      raise "USE_LOCAL_SETUP=false must omit #{k}" if ext_wh_web_env.any? { |e| e['name'] == k }
    end

    # C4. ClickHouse 512Mi mark_cache_size cap, lowered ratio scaling, empty AWS_* filter, topologyZoneKey, priorityClassName; Kafka exporter, skipHardGoalCheck, broker TSC.
    ch_small_docs = render({
      'clickhouse' => {
        'resources' => { 'requests' => { 'memory' => '512Mi' }, 'limits' => { 'memory' => '512Mi' } },
        'topologyZoneKey' => 'topology.kubernetes.io/zone',
        'priorityClassName' => 'high-priority',
        'settings' => { 's3UseEnvironmentCredentials' => true, 'maxServerMemoryUsageToRamRatio' => 0.5 }
      },
      'keeper' => { 'topologyZoneKey' => 'topology.kubernetes.io/zone', 'priorityClassName' => 'high-priority' },
      'warehouse' => {
        'env' => {
          'USE_LOCAL_SETUP' => 'false',
          'DATAWAREHOUSE_BUCKET' => 'b',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'd',
          'BUCKET_URL' => 's3://b/p',
          'BUCKET_PATH' => 'p',
          'AWS_REGION' => 'ap-northeast-2',
          'AWS_ACCESS_KEY_ID' => '',
          'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://b.s3.ap-northeast-2.amazonaws.com/'
        }
      },
      'kafka' => {
        'brokers' => {
          'replicas' => 2,
          'priorityClassName' => 'kafka-priority',
          'topologySpreadConstraints' => [{ 'maxSkew' => 1, 'topologyKey' => 'topology.kubernetes.io/zone', 'whenUnsatisfiable' => 'ScheduleAnyway' }]
        },
        'cruiseControl' => { 'enabled' => true, 'autoRebalance' => true },
        'exporter' => { 'enabled' => true }
      },
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } }
    })
    ch_small_cm = ch_small_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    mark_cache = xml_text(ch_small_cm['clickhouse--server.xml'], '//mark_cache_size').to_i
    max_mem = xml_text(ch_small_cm['clickhouse--users.xml'], '//profiles/default/max_memory_usage').to_i
    raise "512Mi mark_cache_size must be capped at 25% usable (67108864), got #{mark_cache}" unless mark_cache == 67_108_864
    raise "ratio=0.5 max_memory_usage must scale off usable (201326592), got #{max_mem}" unless max_mem == 201_326_592
    ch_cr = ch_small_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    kp_cr = ch_small_docs.find { |d| d['kind'] == 'KeeperCluster' }
    raise 'ClickHouse podTemplate missing topologyZoneKey/priorityClassName' unless ch_cr.dig('spec', 'podTemplate', 'topologyZoneKey') == 'topology.kubernetes.io/zone' &&
      ch_cr.dig('spec', 'podTemplate', 'priorityClassName') == 'high-priority'
    raise 'Keeper podTemplate missing topologyZoneKey/priorityClassName' unless kp_cr.dig('spec', 'podTemplate', 'topologyZoneKey') == 'topology.kubernetes.io/zone' &&
      kp_cr.dig('spec', 'podTemplate', 'priorityClassName') == 'high-priority'
    ch_env = ch_cr.dig('spec', 'containerTemplate', 'env')
    raise 'empty AWS_ACCESS_KEY_ID must be filtered out of ClickHouse container env' if ch_env.any? { |e| %w[AWS_ACCESS_KEY_ID WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID].include?(e['name']) }
    kafka_cr = ch_small_docs.find { |d| d['kind'] == 'Kafka' }
    raise 'Kafka kafkaExporter missing' unless kafka_cr.dig('spec', 'kafkaExporter', 'topicRegex') == '.*'
    raise 'Kafka PodMonitor missing' unless ch_small_docs.any? { |d| d['kind'] == 'PodMonitor' && d.dig('metadata', 'name') == 'arch-kafka-exporter' }
    rebal_cr = ch_small_docs.find { |d| d['kind'] == 'KafkaRebalance' }
    raise 'KafkaRebalance skipHardGoalCheck must default to false' unless rebal_cr.dig('spec', 'skipHardGoalCheck') == false
    broker_pool = ch_small_docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
    raise 'Kafka broker pool missing priorityClassName or auto TSC labelSelector' unless broker_pool.dig('spec', 'template', 'pod', 'priorityClassName') == 'kafka-priority' &&
      broker_pool.dig('spec', 'template', 'pod', 'topologySpreadConstraints', 0, 'labelSelector', 'matchLabels') == { 'strimzi.io/cluster' => 'arch', 'strimzi.io/pool-name' => 'kafka-broker' }

    # C5. Gateway API HTTPRoute, KEDA managedExternally, HPA minReplicas inheriting replicas, custom PDB, envFrom/extraVolumes/podLabels/priorityClassName, migration scheduling, PVC annotations/accessModes, caddy-proxy LoadBalancer.
    c5_docs = render({
      'caddy-proxy' => {
        'trustedProxyCIDRs' => ['10.0.0.0/8'],
        'service' => { 'type' => 'LoadBalancer', 'annotations' => { 'service.beta.kubernetes.io/aws-load-balancer-type' => 'nlb' } }
      },
      'httpRoute' => {
        'enabled' => true,
        'parentRefs' => [{ 'name' => 'main-gw', 'namespace' => 'gateway-system', 'sectionName' => 'https' }],
        'warehouseHttpRedirect' => {
          'enabled' => true,
          'parentRefs' => [{ 'name' => 'main-gw', 'namespace' => 'gateway-system', 'sectionName' => 'http' }]
        }
      },
      'migration' => {
        'nodeSelector' => { 'pool' => 'ops' },
        'podAnnotations' => { 'sidecar.istio.io/inject' => 'false' },
        'priorityClassName' => 'ops-priority'
      },
      'persistence' => {
        'postgres-db' => { 'annotations' => { 'backup.io/enabled' => 'true' }, 'accessModes' => ['ReadWriteOnce'] }
      },
      'workloads' => {
        'web' => {
          'replicas' => 3,
          'autoscaling' => { 'enabled' => true, 'maxReplicas' => 10 },
          'podDisruptionBudget' => { 'minAvailable' => 2 },
          'envFrom' => [{ 'configMapRef' => { 'name' => 'extra-cm' } }],
          'extraVolumes' => [{ 'name' => 'corp-ca', 'configMap' => { 'name' => 'corp-ca' } }],
          'extraVolumeMounts' => [{ 'name' => 'corp-ca', 'mountPath' => '/etc/ssl/corp', 'readOnly' => true }],
          'podLabels' => { 'team' => 'core' },
          'priorityClassName' => 'web-priority'
        },
        'ingestion-analytics-processor' => {
          'replicas' => 2,
          'autoscaling' => { 'managedExternally' => true }
        }
      }
    })
    routes = c5_docs.select { |d| d['kind'] == 'HTTPRoute' }
    raise "Expected 2 HTTPRoutes, got #{routes.size}" unless routes.size == 2
    wh_route = routes.find { |r| r.dig('metadata', 'name') == 'arch-warehouse-http' }
    raise 'warehouse HTTPRoute must forward /data-warehouse to caddy-proxy:8081' unless wh_route.dig('spec', 'rules', 0, 'backendRefs', 0) == { 'name' => 'caddy-proxy', 'port' => 8081 }
    c5_caddy_svc = c5_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }
    raise 'caddy-proxy Service LoadBalancer override failed' unless c5_caddy_svc.dig('spec', 'type') == 'LoadBalancer' &&
      c5_caddy_svc.dig('metadata', 'annotations', 'service.beta.kubernetes.io/aws-load-balancer-type') == 'nlb'
    c5_web_hpa = c5_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-web' }
    raise 'HPA minReplicas should inherit workloads.web.replicas=3' unless c5_web_hpa.dig('spec', 'minReplicas') == 3
    c5_web_pdb = c5_docs.find { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }
    raise 'custom PDB minAvailable + AlwaysAllow failed' unless c5_web_pdb.dig('spec', 'minAvailable') == 2 &&
      c5_web_pdb.dig('spec', 'unhealthyPodEvictionPolicy') == 'AlwaysAllow'
    c5_web_pod = find_dep(c5_docs, 'web').dig('spec', 'template')
    raise 'web envFrom/extraVolumes/podLabels/priorityClassName failed' unless c5_web_pod.dig('metadata', 'labels', 'team') == 'core' &&
      c5_web_pod.dig('spec', 'priorityClassName') == 'web-priority' &&
      c5_web_pod.dig('spec', 'containers', 0, 'envFrom') == [{ 'configMapRef' => { 'name' => 'extra-cm' } }] &&
      c5_web_pod.dig('spec', 'volumes').any? { |v| v['name'] == 'corp-ca' } &&
      c5_web_pod.dig('spec', 'containers', 0, 'volumeMounts').any? { |m| m['name'] == 'corp-ca' && m['mountPath'] == '/etc/ssl/corp' }
    c5_ig_dep = find_dep(c5_docs, 'ingestion-analytics-processor')
    raise 'KEDA managedExternally must omit spec.replicas and HPA' if c5_ig_dep.fetch('spec').key?('replicas') ||
      c5_docs.any? { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-ingestion-analytics-processor' }
    raise 'KEDA managedExternally with replicas=2 should keep PDB' unless c5_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-ingestion-analytics-processor' }
    c5_job_pod = c5_docs.find { |d| d['kind'] == 'Job' }.dig('spec', 'template')
    raise 'migration scheduling/annotations/priorityClassName failed' unless c5_job_pod.dig('spec', 'nodeSelector') == { 'pool' => 'ops' } &&
      c5_job_pod.dig('metadata', 'annotations', 'sidecar.istio.io/inject') == 'false' &&
      c5_job_pod.dig('spec', 'priorityClassName') == 'ops-priority'
    pg_pvc = c5_docs.find { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'postgres-db' }
    raise 'persistence.postgres.annotations failed' unless pg_pvc.dig('metadata', 'annotations', 'backup.io/enabled') == 'true'

    # C6. Chart-level checks & label/annotation precedence.
    cb_ha_docs = render({ 'workloads' => { 'celery-beat' => { 'replicas' => 2 } } })
    raise 'celery-beat (RedBeat) must allow replicas: 2' unless find_dep(cb_ha_docs, 'celery-beat').dig('spec', 'replicas') == 2
    # Chart-managed labels/annotations always take precedence over user values without brittle reservation loops.
    tamper_docs = render({
      'podAnnotations' => { 'checksum/config' => 'tamper' },
      'clickhouse' => { 'podAnnotations' => { 'checksum/posthog-assets' => 'tamper' } },
      'workloads' => { 'web' => { 'podLabels' => { 'app.kubernetes.io/name' => 'hijack' } } },
      'persistence' => { 'postgres-db' => { 'annotations' => { 'helm.sh/resource-policy' => 'delete' } } },
      'metrics' => { 'serviceMonitor' => { 'enabled' => true, 'labels' => { 'app.kubernetes.io/component' => 'override', 'release' => 'prom' } } }
    })
    raise 'chart-managed pod label must win over user podLabels' unless find_dep(tamper_docs, 'web').dig('spec', 'template', 'metadata', 'labels', 'app.kubernetes.io/name') == 'posthog'
    raise 'chart-managed checksum/config must win over user podAnnotations' if find_dep(tamper_docs, 'web').dig('spec', 'template', 'metadata', 'annotations', 'checksum/config') == 'tamper'
    raise 'chart-managed checksum/posthog-assets must win over clickhouse.podAnnotations' if tamper_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets') == 'tamper'
    raise 'chart-managed PVC resource-policy must win over persistence annotations' unless tamper_docs.find { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'postgres-db' }.dig('metadata', 'annotations', 'helm.sh/resource-policy') == 'keep'
    tamper_sm = tamper_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-web' }
    raise 'chart-managed ServiceMonitor labels must win while preserving custom labels' unless tamper_sm.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'web' && tamper_sm.dig('metadata', 'labels', 'release') == 'prom'
    hr_no_cidr = render({ 'httpRoute' => { 'enabled' => true, 'parentRefs' => [{ 'name' => 'gw' }] } })
    raise 'HTTPRoute without trustedProxyCIDRs must render cleanly (Caddy fails closed)' unless hr_no_cidr.any? { |d| d['kind'] == 'HTTPRoute' }
    ext_wh_ing = render({
      'ingress' => { 'enabled' => true, 'host' => 'posthog.example.test', 'tlsSecretName' => 'tls', 'warehouseHttp' => { 'enabled' => true } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] },
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false', 'DATAWAREHOUSE_BUCKET' => 'b', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'd', 'BUCKET_URL' => 's3://b/p', 'BUCKET_PATH' => 'p' } }
    })
    raise 'USE_LOCAL_SETUP=false must omit arch-warehouse-http Ingress even when warehouseHttp.enabled=true' if ext_wh_ing.any? { |d| d['kind'] == 'Ingress' && d.dig('metadata', 'name') == 'arch-warehouse-http' }

    # C7. Review-hardened invariants:
    # - Every container & initContainer under runAsNonRoot=true MUST have an explicit positive numeric runAsUser.
    nonroot_count = 0
    default_docs.select { |d| d['kind'] == 'Deployment' }.each do |dep|
      dep_name = dep.dig('metadata', 'name')
      pod_sc = dep.dig('spec', 'template', 'spec', 'securityContext') || {}
      containers = (dep.dig('spec', 'template', 'spec', 'initContainers') || []) +
                   (dep.dig('spec', 'template', 'spec', 'containers') || [])
      containers.each do |c|
        c_sc = c['securityContext'] || {}
        eff_nonroot = c_sc.key?('runAsNonRoot') ? c_sc['runAsNonRoot'] : pod_sc['runAsNonRoot']
        next unless eff_nonroot == true
        nonroot_count += 1
        eff_uid = c_sc.key?('runAsUser') ? c_sc['runAsUser'] : pod_sc['runAsUser']
        raise "#{dep_name}/#{c['name']} sets runAsNonRoot=true without numeric runAsUser (got #{eff_uid.inspect})" unless eff_uid.is_a?(Integer) && eff_uid > 0
      end
    end
    raise "Expected >= 45 non-root containers/initContainers across chart, got #{nonroot_count}" unless nonroot_count >= 45

    # - rustfs.enabled=false + useWorkloadIdentity=true + features.dataWarehouse.enabled=false with default warehouse.env.
    irsa_no_dw = render({
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'useWorkloadIdentity' => true } },
      'features' => { 'dataWarehouse' => { 'enabled' => false } }
    })
    irsa_no_dw_web = container_env(find_dep(irsa_no_dw, 'web'))
    raise 'rustfs=false + dataWarehouse=false must default USE_LOCAL_SETUP=false' unless env_value(irsa_no_dw_web, 'USE_LOCAL_SETUP') == 'false'
    raise 'rustfs=false + dataWarehouse=false must not inject DATAWAREHOUSE_LOCAL_ACCESS_KEY' if irsa_no_dw_web.any? { |e| e['name'].start_with?('DATAWAREHOUSE_LOCAL_') }

    # - Clearing inherited global limits with limits: {}, falsy-preserving rollingUpdate / kafka.config / securityContext, and global priorityClassName propagation.
    falsy_docs = render({
      'priorityClassName' => 'global-priority',
      'kafka' => {
        'brokers' => { 'replicas' => 2 },
        'config' => { 'auto.create.topics.enable' => false },
        'cruiseControl' => { 'enabled' => true },
        'exporter' => { 'enabled' => true }
      },
      'workloads' => {
        'capture' => {
          'resources' => { 'requests' => { 'memory' => '4Gi' }, 'limits' => {} },
          'strategy' => { 'type' => 'RollingUpdate', 'rollingUpdate' => { 'maxSurge' => 0, 'maxUnavailable' => 1 } },
          'podSecurityContext' => { 'runAsNonRoot' => false }
        }
      }
    })
    falsy_cap = find_dep(falsy_docs, 'capture')
    falsy_cap_c = falsy_cap.dig('spec', 'template', 'spec', 'containers', 0)
    raise "limits: {} failed to clear inherited limits: #{falsy_cap_c['resources']}" unless falsy_cap_c['resources'] == { 'requests' => { 'cpu' => '100m', 'memory' => '4Gi' } }
    raise "rollingUpdate maxSurge=0 lost: #{falsy_cap.dig('spec', 'strategy')}" unless falsy_cap.dig('spec', 'strategy', 'rollingUpdate') == { 'maxSurge' => 0, 'maxUnavailable' => 1 }
    raise 'podSecurityContext runAsNonRoot=false override lost' unless falsy_cap.dig('spec', 'template', 'spec', 'securityContext', 'runAsNonRoot') == false
    falsy_kafka = falsy_docs.find { |d| d['kind'] == 'Kafka' }
    raise 'kafka.config auto.create.topics.enable=false override lost' unless falsy_kafka.dig('spec', 'kafka', 'config', 'auto.create.topics.enable') == false
    raise 'global priorityClassName missing on ClickHouseCluster' unless falsy_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate', 'priorityClassName') == 'global-priority'
    raise 'global priorityClassName missing on KeeperCluster' unless falsy_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'podTemplate', 'priorityClassName') == 'global-priority'
    raise 'global priorityClassName missing on Kafka entityOperator/cruiseControl/kafkaExporter' unless falsy_kafka.dig('spec', 'entityOperator', 'template', 'pod', 'priorityClassName') == 'global-priority' &&
      falsy_kafka.dig('spec', 'cruiseControl', 'template', 'pod', 'priorityClassName') == 'global-priority' &&
      falsy_kafka.dig('spec', 'kafkaExporter', 'template', 'pod', 'priorityClassName') == 'global-priority'

    # C8. Round-3 deep-audit fixes & architecture patches.
    raise 'Caddyfile must block /livestream/metrics ahead of @livestream' unless caddyfile.include?('@livestream-blocked') && caddyfile.include?('path /livestream/metrics')
    raise 'browserless must mount 512Mi /dev/shm' unless find_dep(default_docs, 'browserless').dig('spec', 'template', 'spec', 'volumes').any? { |v| v['name'] == 'dshm' && v.dig('emptyDir', 'sizeLimit') == '512Mi' }
    raise 'web must receive OIDC_RSA_PRIVATE_KEY' unless container_env(find_dep(default_docs, 'web')).any? { |e| e['name'] == 'OIDC_RSA_PRIVATE_KEY' }
    %w[celery-worker celery-beat temporal-django-worker warehouse-load-worker].each do |w|
      raise "#{w} must NOT receive OIDC_RSA_PRIVATE_KEY" if container_env(find_dep(default_docs, w)).any? { |e| e['name'] == 'OIDC_RSA_PRIVATE_KEY' }
    end
    xml_with_doc(default_users_xml_str) do |default_users_xml|
      REXML::XPath.match(default_users_xml, '//users/*/password').each do |pw|
        raise "ClickHouse password #{pw} missing hide_in_preprocessed=true" unless pw.attributes['hide_in_preprocessed'] == 'true'
      end
    end
    raise "ClickHouse billing user must only GRANT SELECT / REVOKE SELECT, got #{billing_grants}" unless billing_grants.all? { |g| g.start_with?('GRANT SELECT ', 'REVOKE SELECT ') } &&
      billing_grants.include?('REVOKE SELECT ON system.query_log') && billing_grants.include?('REVOKE SELECT ON system.processes')
    xml_with_doc(default_srv_xml_str) do |default_srv_xml|
      default_allow = REXML::XPath.match(default_srv_xml, '//remote_url_allow_hosts/host_regexp').map(&:text)
      raise "Default remoteUrlAllowHosts should safely allow rustfs-storage & siteUrl host, got #{default_allow}" unless default_allow == ['^rustfs-storage$', '^posthog\\.example\\.test$']
      %w[part_log trace_log error_log].each do |tbl|
        raise "ClickHouse server.xml missing TTL on #{tbl}" unless REXML::XPath.first(default_srv_xml, "//#{tbl}/ttl")&.text&.include?('INTERVAL 7 DAY')
      end
    end
    raise 'web missing progressDeadlineSeconds >= 5400' unless find_dep(default_docs, 'web').dig('spec', 'progressDeadlineSeconds') == 5400
    (default_job.dig('spec', 'template', 'spec', 'initContainers') + find_dep(default_docs, 'temporal').dig('spec', 'template', 'spec', 'initContainers')).each do |ic|
      raise "#{ic['name']} must not emit args: null" if ic.key?('args') && ic['args'].nil?
    end
    raise 'Kafka broker default message.max.bytes must be >= 10MiB' unless default_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'message.max.bytes') == 10_485_760
    raise 'ClickHouseCluster must omit empty tolerations/imagePullSecrets' if default_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'podTemplate').key?('tolerations')

    # Pre-listed workloads (web, postgres-db) can clear limits via limits: {} and BestEffort via resources: {}.
    clear_docs = render({
      'images' => patched_rust_tls_images,
      'workloads' => {
        'postgres-db' => { 'resources' => { 'requests' => { 'memory' => '4Gi' }, 'limits' => {} } },
        'web' => { 'resources' => {}, 'podSecurityContext' => { 'seccompProfile' => nil } },
        'caddy-proxy' => { 'readinessProbe' => { 'tcpSocket' => { 'port' => 8080 } } },
        'capture' => { 'podSecurityContext' => { 'runAsUser' => nil, 'runAsGroup' => nil } }
      },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls-r.internal', 'tls' => true, 'sslCertReqs' => 'optional' } },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'accessKey' => 'ak', 'existingSecret' => 's3-sec', 'secretKeyKey' => 'CUSTOM_S3_KEY' } },
      'features' => { 'dataWarehouse' => { 'enabled' => false }, 'aiEvents' => { 'enabled' => false } },
      'migration' => {
        'jobAnnotations' => { 'example.com/team' => 'platform' },
        'envFrom' => [{ 'configMapRef' => { 'name' => 'ca-env' } }],
        'extraVolumes' => [{ 'name' => 'corp-ca', 'configMap' => { 'name' => 'corp-ca' } }],
        'extraVolumeMounts' => [{ 'name' => 'corp-ca', 'mountPath' => '/etc/ssl/corp', 'readOnly' => true }]
      },
      'kafka' => { 'keepTopics' => false }
    })
    raise 'postgres-db limits: {} must clear inherited 2Gi limit' unless find_dep(clear_docs, 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'resources') == { 'requests' => { 'cpu' => '250m', 'memory' => '4Gi' } }
    raise 'web resources: {} must clear all requests/limits' unless find_dep(clear_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'resources').nil?
    raise 'web podSecurityContext seccompProfile: null must clear global Tier-1 seccompProfile' if find_dep(clear_docs, 'web').dig('spec', 'template', 'spec', 'securityContext')&.key?('seccompProfile')
    caddy_rp = find_dep(clear_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0, 'readinessProbe')
    raise "caddy-proxy tcpSocket probe override must remove default httpGet: #{caddy_rp}" unless caddy_rp['tcpSocket'] == { 'port' => 8080 } && !caddy_rp.key?('httpGet')
    raise 'capture podSecurityContext null unset failed' if find_dep(clear_docs, 'capture').dig('spec', 'template', 'spec', 'securityContext').key?('runAsUser')
    raise 'capture runAsUser: null must preserve non-root 65534 on USER-root wait-for-migration initContainer' unless find_dep(clear_docs, 'capture').dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'wait-for-migration' }.dig('securityContext', 'runAsUser') == 65534
    raise 'external TLS redis without urlSecretKey must include ssl_cert_reqs on Django web' unless env_value(container_env(find_dep(clear_docs, 'web')), 'REDIS_URL') == 'rediss://tls-r.internal:6379/0?ssl_cert_reqs=optional'
    raise 'external TLS redis must NOT append Python ssl_cert_reqs to Rust capture' unless env_value(container_env(find_dep(clear_docs, 'capture')), 'REDIS_URL') == 'rediss://tls-r.internal:6379/0'
    raise 'external TLS redis must NOT append Python ssl_cert_reqs to Node plugins, must clear CDP_REDIS_HOST for native REDIS_URL fallback, and must strip CDP_REDIS_PORT' unless env_value(container_env(find_dep(clear_docs, 'plugins')), 'REDIS_URL') == 'rediss://tls-r.internal:6379/0' &&
      env_value(container_env(find_dep(clear_docs, 'plugins')), 'CDP_REDIS_HOST') == '' &&
      !container_env(find_dep(clear_docs, 'plugins')).any? { |e| e['name'] == 'CDP_REDIS_PORT' }
    %w[recording-api ingestion-analytics-processor ingestion-heatmaps-processor ingestion-warnings-processor ingestion-logs ingestion-metrics ingestion-traces ingestion-error-tracking].each do |node_svc|
      leaked_ports = container_env(find_dep(clear_docs, node_svc)).map { |e| e['name'] }.select { |k| k.end_with?('_REDIS_PORT') }
      raise "#{node_svc} leaked *_REDIS_PORT under external TLS redis: #{leaked_ports}" unless leaked_ports.empty?
    end
    ff_clear_env = container_env(find_dep(clear_docs, 'feature-flags'))
    raise 'feature-flags must auto-disable cookieless and route startup connect check to bundled valkey on external TLS redis' unless env_value(ff_clear_env, 'COOKIELESS_DISABLED') == 'true' &&
      env_value(ff_clear_env, 'COOKIELESS_REDIS_HOST') == 'valkey' &&
      env_value(ff_clear_env, 'COOKIELESS_REDIS_PORT') == '6379'
    raise 'rustfs custom secretKeyKey failed' unless container_env(find_dep(clear_docs, 'web')).include?({ 'name' => 'OBJECT_STORAGE_SECRET_ACCESS_KEY', 'valueFrom' => { 'secretKeyRef' => { 'name' => 's3-sec', 'key' => 'CUSTOM_S3_KEY' } } })
    raise 'aiEvents=false must omit ingestion-ai Deployment and strip CAPTURE_AI_INTERNAL_URL on plugins' if find_dep(clear_docs, 'ingestion-ai') ||
      container_env(find_dep(clear_docs, 'plugins')).any? { |e| e['name'] == 'CAPTURE_AI_INTERNAL_URL' }
    clear_job = clear_docs.find { |d| d['kind'] == 'Job' }
    clear_pp = clear_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'postgres-patches' }
    raise 'migration jobAnnotations/extraVolumes failed' unless !clear_job.fetch('spec').key?('ttlSecondsAfterFinished') &&
      clear_job.dig('metadata', 'annotations', 'example.com/team') == 'platform' &&
      clear_job.dig('spec', 'template', 'spec', 'volumes').any? { |v| v['name'] == 'corp-ca' } &&
      clear_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-cyclotron' }['volumeMounts'].any? { |m| m['name'] == 'corp-ca' } &&
      clear_pp['envFrom'] == [{ 'configMapRef' => { 'name' => 'ca-env' } }] &&
      clear_pp['volumeMounts'].any? { |m| m['name'] == 'corp-ca' } &&
      clear_pp['volumeMounts'].any? { |m| m['subPath'] == 'postgres-patch--001-event-definition-default.sql' }
    raise 'kafka.keepTopics=false must omit helm.sh/resource-policy on KafkaTopic' if clear_docs.find { |d| d['kind'] == 'KafkaTopic' }.dig('metadata', 'annotations')

    # C9. Round 3 positive checks.
    render({ 'kafka' => { 'brokers' => { 'replicas' => 2 }, 'cruiseControl' => { 'enabled' => true, 'brokerCapacity' => { 'cpu' => '2', 'inboundNetwork' => '100MiB/s', 'outboundNetwork' => '100MiB/s' } } } })
    raise 'stateless livestream must allow scaling > 1 replica' unless find_dep(render({ 'workloads' => { 'livestream' => { 'replicas' => 2 } } }), 'livestream').dig('spec', 'replicas') == 2
    pg_pdb_docs = render({ 'workloads' => { 'postgres-db' => { 'podDisruptionBudget' => { 'minAvailable' => 1 } } } })
    raise 'explicit opt-in postgres-db PDB must render cleanly' unless pg_pdb_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-postgres-db' && d.dig('spec', 'minAvailable') == 1 }
    raise 'default render must omit postgres-db PDB' if default_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-postgres-db' }
    pg_min_ready_docs = render({ 'workloads' => { 'postgres-db' => { 'minReadySeconds' => 5 } } })
    raise 'postgres-db must render minReadySeconds when configured' unless find_dep(pg_min_ready_docs, 'postgres-db').dig('spec', 'minReadySeconds') == 5

    # ---------------------------------------------------------------------------
    # Part D: Round-4 Live-Docker + Audit Fixes & Architectural Patches
    # ---------------------------------------------------------------------------

    # D1. Caddyfile preserves /livestream/stats while blocking metrics/served/stats/debug.
    raise 'Caddyfile must NOT block /livestream/stats' if caddyfile.match?(%r{path\s+[^\n]*/livestream/stats(\s|$)})
    %w[/livestream/metrics /livestream/served /livestream/stats/debug].each do |p|
      raise "Caddyfile must block #{p}" unless caddyfile.include?(p)
    end

    # D2. ClickHouse users.xml (billing readonly=2, signals readonly=2 + SELECT-only), server.xml (daily partitions, IPv6/virtual-hosted S3/DATAWAREHOUSE_BUCKET_DOMAIN), Keeper-aware readinessProbe.
    xml_with_doc(default_users_xml_str) do |default_users_xml|
      raise 'ClickHouse default profile missing optimize_const_name_size=65536' unless REXML::XPath.first(default_users_xml, '//profiles/default/optimize_const_name_size')&.text == '65536'
      raise 'ClickHouse billing user must use billing profile (readonly=2)' unless REXML::XPath.first(default_users_xml, '//users/billing/profile')&.text == 'billing' &&
        REXML::XPath.first(default_users_xml, '//profiles/billing/readonly')&.text == '2'
      raise "ClickHouse signals user must be SELECT-only with log revokes, got #{signals_grants}" unless signals_grants.all? { |g| g.start_with?('GRANT SELECT ', 'REVOKE SELECT ') } &&
        signals_grants.include?('REVOKE SELECT ON system.query_log') &&
        REXML::XPath.first(default_users_xml, '//users/signals/access_management')&.text == '0' &&
        REXML::XPath.first(default_users_xml, '//profiles/signals/format_display_secrets_in_show_and_select')&.text == '0'
      raise 'ClickHouse dict_reader user must use dict_reader profile (readonly=2, default memory inheritance)' unless REXML::XPath.first(default_users_xml, '//users/dict_reader/profile')&.text == 'dict_reader' &&
        REXML::XPath.first(default_users_xml, '//profiles/dict_reader/profile')&.text == 'default' &&
        REXML::XPath.first(default_users_xml, '//profiles/dict_reader/readonly')&.text == '2' &&
        REXML::XPath.first(default_users_xml, '//profiles/dict_reader/format_display_secrets_in_show_and_select')&.text == '0' &&
        REXML::XPath.first(default_users_xml, '//users/dict_reader/access_management')&.text == '0'
    end
    xml_with_doc(default_srv_xml_str) do |default_srv_xml|
      %w[query_log query_thread_log query_views_log text_log metric_log asynchronous_metric_log session_log backup_log part_log trace_log error_log].each do |tbl|
        raise "#{tbl} must use daily toYYYYMMDD(event_date) partition" unless REXML::XPath.first(default_srv_xml, "//#{tbl}/partition_by")&.text == 'toYYYYMMDD(event_date)'
      end
      raise 'opentelemetry_span_log must use daily toYYYYMMDD(finish_date) partition' unless REXML::XPath.first(default_srv_xml, '//opentelemetry_span_log/engine')&.text&.include?('toYYYYMMDD(finish_date)')
    end
    raise 'ClickHouse readinessProbe missing Keeper empty-replica guard' unless ch_probe_cmd.include?('PostHog replica tables not initialized')

    # Auto-derived remoteUrlAllowHosts: virtual-hosted S3 buckets, DATAWAREHOUSE_BUCKET_DOMAIN, and bracketed IPv6 endpoints.
    vhost_s3_docs = render({
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.ap-northeast-2.amazonaws.com',
          'forcePathStyle' => false,
          'useWorkloadIdentity' => true,
          'buckets' => { 'general' => 'ph-obj', 'aiBlobs' => 'ph-ai', 'replay' => 'ph-replay' }
        }
      },
      'warehouse' => {
        'env' => {
          'USE_LOCAL_SETUP' => 'false',
          'DATAWAREHOUSE_BUCKET' => 'ph-dw',
          'DATAWAREHOUSE_BUCKET_DOMAIN' => 'ph-dw.s3.ap-northeast-2.amazonaws.com',
          'BUCKET_URL' => 's3://ph-dw/dlt',
          'BUCKET_PATH' => 'dlt'
        }
      }
    })
    vhost_allow = xml_texts(vhost_s3_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//remote_url_allow_hosts/host_regexp')
    %w[^s3\.ap-northeast-2\.amazonaws\.com$ ^ph-obj\.s3\.ap-northeast-2\.amazonaws\.com$ ^ph-ai\.s3\.ap-northeast-2\.amazonaws\.com$ ^ph-replay\.s3\.ap-northeast-2\.amazonaws\.com$ ^ph-dw\.s3\.ap-northeast-2\.amazonaws\.com$].each do |pat|
      raise "auto remoteUrlAllowHosts missing #{pat}: #{vhost_allow}" unless vhost_allow.include?(pat)
    end

    ipv6_s3_docs = render({
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'http://[fd00::1]:9000',
          'forcePathStyle' => true,
          'useWorkloadIdentity' => true
        }
      },
      'features' => { 'dataWarehouse' => { 'enabled' => false } }
    })
    ipv6_allow = xml_texts(ipv6_s3_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//remote_url_allow_hosts/host_regexp')
    raise "IPv6 remoteUrlAllowHosts extraction failed: #{ipv6_allow}" unless ipv6_allow.include?('^fd00::1$')

    # D3. OpenShift security.omitFixedUidGid strips UID/GID/fsGroup across Deployments, initContainers, Migration Job, ClickHouse initContainer, and etcd-defrag CronJob.
    os_docs = render({
      'security' => { 'omitFixedUidGid' => true },
      'etcd' => { 'defrag' => { 'enabled' => true } }
    })
    os_docs.select { |d| %w[Deployment Job CronJob ClickHouseCluster].include?(d['kind']) }.each do |obj|
      pod = case obj['kind']
            when 'Deployment', 'Job' then obj.dig('spec', 'template', 'spec')
            when 'CronJob' then obj.dig('spec', 'jobTemplate', 'spec', 'template', 'spec')
            when 'ClickHouseCluster' then obj.dig('spec', 'podTemplate')
            end
      pod_sc = pod['securityContext'] || {}
      %w[runAsUser runAsGroup fsGroup fsGroupChangePolicy].each do |f|
        raise "#{obj['kind']}/#{obj.dig('metadata', 'name')} kept #{f} under omitFixedUidGid=true" if pod_sc.key?(f)
      end
      ((pod['initContainers'] || []) + (pod['containers'] || [])).each do |c|
        c_sc = c['securityContext'] || {}
        %w[runAsUser runAsGroup].each do |f|
          raise "#{obj['kind']}/#{obj.dig('metadata', 'name')}/#{c['name']} kept #{f} under omitFixedUidGid=true" if c_sc.key?(f)
        end
      end
    end

    # D4. Property-defs-ai PERSONHOG_ADDR, rustfs /health/live liveness, Temporal retention + metrics, web :8001 metrics, ClickHouse Keeper ServiceMonitor, Kafka strimziMetricsReporter PodMonitor, etcd-defrag CronJob, partial probe/null schema overrides.
    raise 'property-defs-ai missing PERSONHOG_ADDR' unless env_value(container_env(find_dep(default_docs, 'property-defs-ai')), 'PERSONHOG_ADDR') == 'http://personhog-router:50052'
    rustfs_c = find_dep(default_docs, 'rustfs-storage').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'rustfs-storage livenessProbe must use /health/live (startup /health/ready)' unless rustfs_c.dig('livenessProbe', 'httpGet', 'path') == '/health/live' &&
      rustfs_c.dig('startupProbe', 'httpGet', 'path') == '/health/ready'
    temp_c = find_dep(default_docs, 'temporal').dig('spec', 'template', 'spec', 'containers', 0)
    raise 'temporal missing DEFAULT_NAMESPACE_RETENTION=72h or PROMETHEUS_ENDPOINT=0.0.0.0:9090' unless env_value(temp_c['env'], 'DEFAULT_NAMESPACE_RETENTION') == '72h' &&
      env_value(temp_c['env'], 'PROMETHEUS_ENDPOINT') == '0.0.0.0:9090' &&
      temp_c['ports'].any? { |p| p['containerPort'] == 9090 }

    obs_docs = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'keeper' => { 'extraConfig' => { 'prometheus' => { 'port' => 9364 } } },
      'kafka' => { 'metrics' => { 'allowList' => ['kafka_server_.*'] } },
      'etcd' => { 'defrag' => { 'enabled' => true, 'schedule' => '0 4 * * 0' } },
      'workloads' => {
        'web' => { 'readinessProbe' => { 'httpGet' => { 'path' => '/_readyz' } } },
        'capture' => { 'resources' => nil, 'startupProbe' => nil }
      }
    })
    raise 'web partial httpGet.path override must preserve port 8000' unless find_dep(obs_docs, 'web').dig('spec', 'template', 'spec', 'containers', 0, 'readinessProbe', 'httpGet') == { 'path' => '/_readyz', 'port' => 8000 }
    raise 'capture resources: null and startupProbe: null must clear both' unless find_dep(obs_docs, 'capture').dig('spec', 'template', 'spec', 'containers', 0, 'resources').nil? &&
      find_dep(obs_docs, 'capture').dig('spec', 'template', 'spec', 'containers', 0, 'startupProbe').nil?
    obs_sms = obs_docs.select { |d| d['kind'] == 'ServiceMonitor' }.map { |d| d.dig('metadata', 'name') }
    %w[arch-web arch-property-defs-rs arch-property-defs-ai arch-temporal arch-clickhouse arch-clickhouse-keeper].each do |sm_name|
      raise "Missing ServiceMonitor #{sm_name}" unless obs_sms.include?(sm_name)
    end
    raise 'web ServiceMonitor must scrape p8001 /metrics' unless obs_docs.find { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == 'arch-web' }.dig('spec', 'endpoints', 0, 'port') == 'p8001'
    raise 'KeeperCluster custom prometheus port override failed' unless obs_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'settings', 'extraConfig', 'prometheus', 'port') == 9364
    kp_metrics_svc = obs_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-keeper-metrics' }
    raise 'Service/clickhouse-keeper-metrics must track keeper.extraConfig.prometheus.port (9364)' unless kp_metrics_svc && kp_metrics_svc.dig('spec', 'ports', 0) == { 'name' => 'metrics', 'port' => 9364, 'targetPort' => 9364, 'appProtocol' => 'http' }
    obs_kafka = obs_docs.find { |d| d['kind'] == 'Kafka' }
    raise 'Kafka missing strimziMetricsReporter + allowList' unless obs_kafka.dig('spec', 'kafka', 'metricsConfig') == { 'type' => 'strimziMetricsReporter', 'values' => { 'allowList' => ['kafka_server_.*'] } }
    raise 'Kafka broker/controller PodMonitor missing' unless obs_docs.any? { |d| d['kind'] == 'PodMonitor' && d.dig('metadata', 'name') == 'arch-kafka' && d.dig('spec', 'selector', 'matchLabels', 'strimzi.io/component-type') == 'kafka' }
    defrag_cj = obs_docs.find { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }
    defrag_pod_spec = defrag_cj&.dig('spec', 'jobTemplate', 'spec', 'template', 'spec')
    defrag_c = defrag_pod_spec&.dig('containers', 0)
    raise 'etcd-defrag CronJob mismatch' unless defrag_cj && defrag_cj.dig('schedule').nil? && defrag_cj.dig('spec', 'schedule') == '0 4 * * 0' &&
      defrag_cj.dig('spec', 'concurrencyPolicy') == 'Forbid' &&
      defrag_pod_spec['serviceAccountName'] == 'arch-default' &&
      defrag_c['command'] == ['/usr/local/bin/etcdctl'] &&
      defrag_c['args'] == ['defrag', '--command-timeout=60s'] &&
      defrag_c['env'] == [{ 'name' => 'ETCDCTL_ENDPOINTS', 'value' => 'http://etcd:2379' }] &&
      defrag_c['securityContext'] == { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] }, 'readOnlyRootFilesystem' => true, 'runAsGroup' => 65534, 'runAsNonRoot' => true, 'runAsUser' => 65534 }

    # Disabled etcd/temporal omit their ServiceMonitors even when metrics.serviceMonitor.enabled=true.
    ext_obs_sms = render({
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } },
      'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://ext-etcd:2379'] } },
      'temporal' => { 'enabled' => false, 'external' => { 'host' => 'ext-temporal' } }
    }).select { |d| d['kind'] == 'ServiceMonitor' }.map { |d| d.dig('metadata', 'name') }
    raise 'BYO etcd/temporal must omit their ServiceMonitors' if ext_obs_sms.include?('arch-etcd') || ext_obs_sms.include?('arch-temporal')

    # D5. NOTES.txt bundled PostgreSQL guidance.
    raise 'default NOTES.txt missing bundled PG note' unless default_notes.include?('without PgBouncer')

    # D6. Round-4/37 Checks (redis TLS emits a concise warning in NOTES without hardcoded commit SHAs; disabled etcd omits etcd-defrag cleanly).
    redis_tls_notes = render_notes({ 'redis' => { 'enabled' => false, 'external' => { 'host' => 'tls.internal', 'tls' => true } } })
    raise 'redis.external.tls=true must warn in NOTES.txt without falsely listing cymbal' unless redis_tls_notes.include?('redis.external.tls=true') && redis_tls_notes.include?('rediss://') && !redis_tls_notes.include?('capture, feature-flags, hypercache-server, cymbal')
    ext_etcd_defrag = render({ 'etcd' => { 'enabled' => false, 'external' => { 'endpoints' => ['http://e:2379'] }, 'defrag' => { 'enabled' => true } } })
    raise 'disabled etcd with defrag.enabled=true must render cleanly and omit etcd-defrag CronJob' if ext_etcd_defrag.any? { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'arch-etcd-defrag' }
    pg_deadline_docs = render({ 'workloads' => { 'postgres-db' => { 'progressDeadlineSeconds' => 600 } } })
    raise 'postgres-db must render progressDeadlineSeconds when configured' unless find_dep(pg_deadline_docs, 'postgres-db').dig('spec', 'progressDeadlineSeconds') == 600

    # Parallel negative validation checks for Parts C & D.
    assert_errors([
      { values: { 'workloads' => { 'web' => { 'autoscaling' => { 'enabled' => true, 'managedExternally' => true, 'maxReplicas' => 3 } } } }, error: 'cannot both be true' },
      { values: { 'workloads' => { 'postgres-db' => { 'autoscaling' => { 'managedExternally' => true } } } }, error: 'postgres-db.autoscaling is not supported' },
      { values: { 'etcd' => { 'enabled' => false } }, error: 'etcd.enabled=false requires at least one URL' },
      { values: { 'temporal' => { 'enabled' => false } }, error: 'temporal.enabled=false requires temporal.external.host' },
      { values: { 'httpRoute' => { 'enabled' => true } }, error: 'requires at least one entry in httpRoute.parentRefs' },
      { values: { 'siteUrl' => nil }, error: 'siteUrl is required' },
      { values: { 'gitops' => { 'requireExternalSecrets' => true } }, error: 'gitops.requireExternalSecrets=true requires both' }
    ], threads: 2)
  end
end
