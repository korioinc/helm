# Domain 1: Core chart behavior, ClickHouse/auto-tuning bug fixes, BYO external stores,
# probes, feature toggles, per-workload HPA/scheduling, ServiceMonitor, and core negative validations.
module ArchitectureCoreByo
  def self.run(ctx)
    default_docs = ctx[:default_docs]
    default_notes = ctx[:default_notes]
    caddyfile = ctx[:caddyfile]
    default_hash = ctx[:default_hash]
    min_docs = ctx[:min_docs]
    min_web_env = ctx[:min_web_env]
    ext_docs = ctx[:ext_docs]
    sms = ctx[:ext_sms]
    patched_rust_tls_images = ctx[:patched_rust_tls_images]

    # Verify chart-generated runtime Secret (30 keys + derived URLs + RSA PEM), ClickHouse state Secret (5 keys), and NOTES generated-Secrets warning (0ms extra render cost).
    require 'base64'
    rt_sec = default_docs.find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == 'arch-runtime' }
    ch_sec = default_docs.find { |d| d['kind'] == 'Secret' && d.dig('metadata', 'name') == 'arch-clickhouse-state' }
    raise 'generated arch-runtime Secret missing keep annotation' unless rt_sec&.dig('metadata', 'annotations', 'helm.sh/resource-policy') == 'keep'
    rt_data = rt_sec.fetch('data').transform_values { |v| Base64.strict_decode64(v) }
    expected_rt_keys = %w[
      BROWSERLESS_SECRET CDP_LIQUID_VALIDATE_JWT_SECRET CDP_SEALED_STATE_KEYS CLICKHOUSE_API_PASSWORD CLICKHOUSE_APP_PASSWORD CLICKHOUSE_BILLING_PASSWORD
      CLICKHOUSE_DICT_READER_PASSWORD CLICKHOUSE_SIGNALS_PASSWORD CONVERSATIONS_TICKETS_JWT_SECRET
      CUSTOMER_ANALYTICS_ACCOUNTS_JWT_SECRET CYCLOTRON_NODE_DATABASE_URL DATABASE_URL
      ENCRYPTION_SALT_KEYS INTERNAL_API_SECRET INTERNAL_REQUEST_TOKEN
      LIVESTREAM_AUTHORIZATION_SIGNING_KEYS OBJECT_STORAGE_SECRET_ACCESS_KEY
      OIDC_RSA_PRIVATE_KEY POSTGRES_PASSWORD RECORDING_API_JWT_SECRET SECRET_KEY
      TASKS_CREATE_JWT_SECRET WORKFLOWS_CANCEL_JWT_SECRET WORKFLOWS_RESCHEDULE_JWT_SECRET
      WORKFLOWS_STEP_RESUME_JWT_SECRET WORKFLOWS_TRANSACTIONAL_EMAIL_JWT_SECRET
      WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET WORKFLOW_CLASSIFY_JWT_SECRET
      WORKFLOW_MESSAGE_OPT_OUT_JWT_SECRET WORKFLOW_SCOUT_RUN_JWT_SECRET
      WORKFLOW_SLACK_DM_TEAM_MEMBER_JWT_SECRET WORKFLOW_VISION_REQUEST_JWT_SECRET
    ]
    raise "arch-runtime Secret keys mismatch: #{rt_data.keys.sort}" unless rt_data.keys.sort == expected_rt_keys
    raise 'arch-runtime OIDC_RSA_PRIVATE_KEY must be PEM' unless rt_data['OIDC_RSA_PRIVATE_KEY'].include?('PRIVATE KEY-----')
    raise 'arch-runtime derived DATABASE_URLs must interpolate POSTGRES_PASSWORD' unless rt_data['DATABASE_URL'] == "postgres://posthog:#{rt_data['POSTGRES_PASSWORD']}@postgres-db:5432/posthog" &&
      rt_data['CYCLOTRON_NODE_DATABASE_URL'] == "postgres://posthog:#{rt_data['POSTGRES_PASSWORD']}@postgres-db:5432/cyclotron_node"
    raise 'generated arch-clickhouse-state Secret missing keep annotation' unless ch_sec&.dig('metadata', 'annotations', 'helm.sh/resource-policy') == 'keep'
    ch_data = ch_sec.fetch('data').transform_values { |v| Base64.strict_decode64(v) }
    raise "arch-clickhouse-state Secret keys/formats mismatch: #{ch_data.keys.sort}" unless ch_data.keys.sort == %w[cluster-secret interserver-password keeper-identity management-password named-collections-key] &&
      ch_data['keeper-identity'].start_with?('clickhouse:') &&
      ch_data['named-collections-key'].match?(/\A[0-9a-f]{32}\z/)
    raise 'default NOTES.txt must warn when generated Secrets are enabled' unless default_notes.include?('WARNING: Generated Secrets are enabled')

    # ---------------------------------------------------------------------------
    # Part A: 4 Bug Fixes
    # ---------------------------------------------------------------------------

    # 1. ClickHouse cluster.xml uses Operator headless FQDN; redundant per-pod Services removed; Service/clickhouse sets publishNotReadyAddresses=true.
    multi_ch = render({ 'clickhouse' => { 'shards' => 2, 'replicas' => 2 } })
    ch_svcs = multi_ch.select { |d| d['kind'] == 'Service' && d.dig('metadata', 'name').start_with?('arch-clickhouse-') }
    raise "redundant per-pod ClickHouse Services must be deleted, found: #{ch_svcs.map { |s| s.dig('metadata', 'name') }}" unless ch_svcs.empty?

    ch_headless = multi_ch.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse' }
    raise 'Service/clickhouse must set publishNotReadyAddresses: true' unless ch_headless.dig('spec', 'publishNotReadyAddresses') == true

    ch_query = multi_ch.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'clickhouse-query' }
    raise 'Service/clickhouse-query must NOT set publishNotReadyAddresses' if ch_query.dig('spec', 'publishNotReadyAddresses')

    cm = multi_ch.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    hosts = xml_texts(cm['clickhouse--cluster.xml'], '//remote_servers/posthog/shard/replica/host')
    expected_hosts = [
      'arch-clickhouse-0-0-0.arch-clickhouse-headless.tools-posthog.svc.cluster.local',
      'arch-clickhouse-0-1-0.arch-clickhouse-headless.tools-posthog.svc.cluster.local',
      'arch-clickhouse-1-0-0.arch-clickhouse-headless.tools-posthog.svc.cluster.local',
      'arch-clickhouse-1-1-0.arch-clickhouse-headless.tools-posthog.svc.cluster.local'
    ]
    raise "cluster.xml hosts mismatch: #{hosts}" unless hosts == expected_hosts

    # 2. Tiny memory limit bounds in auto-tuning (never >= 100% of container memory).
    tiny = render({
      'workloads' => {
        'postgres-db' => { 'resources' => { 'requests' => { 'memory' => '128Mi' }, 'limits' => { 'memory' => '256Mi' } } },
        'redis' => { 'resources' => { 'requests' => { 'memory' => '32Mi' }, 'limits' => { 'memory' => '64Mi' } } },
        'valkey' => { 'resources' => { 'requests' => { 'memory' => '16Mi' }, 'limits' => { 'memory' => '32Mi' } } }
      }
    })
    tiny_pg = find_dep(tiny, 'postgres-db')
    tiny_pg_args = tiny_pg.dig('spec', 'template', 'spec', 'containers', 0, 'args')
    tiny_pg_shm = tiny_pg.dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit')
    raise "tiny postgres args mismatch: #{tiny_pg_args}" unless tiny_pg_args.include?('shared_buffers=64MB') && tiny_pg_args.include?('effective_cache_size=192MB')
    raise "tiny postgres shm mismatch: #{tiny_pg_shm}" unless tiny_pg_shm == '64Mi'

    tiny_redis_args = find_dep(tiny, 'redis').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    tiny_valkey_args = find_dep(tiny, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "tiny redis --maxmemory mismatch: #{tiny_redis_args}" unless tiny_redis_args.last(2) == %w[--maxmemory 38mb]
    raise "tiny valkey --maxmemory mismatch: #{tiny_valkey_args}" unless tiny_valkey_args.last(2) == %w[--maxmemory 24mb]

    # 3. postgres.config.max_connections overrides postgres.maxConnections cleanly without duplicate flags.
    pg_mc_args = find_dep(render({ 'postgres' => { 'config' => { 'max_connections' => 500 } } }), 'postgres-db').dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "postgres.config.max_connections override failed: #{pg_mc_args}" unless pg_mc_args.include?('max_connections=500') && pg_mc_args.count { |a| a.start_with?('max_connections=') } == 1

    # 4. Prometheus remote-write route in Caddyfile.
    raise 'Caddyfile missing /i/v1/prometheus/* route in @capture-logs' unless caddyfile.include?('path /i/v1/prometheus/*')

    # ---------------------------------------------------------------------------
    # Part B: 5 Architecture Improvements
    # ---------------------------------------------------------------------------

    # B1. External / BYO Data Stores + IRSA / Workload Identity.
    byo_values = {
      'images' => patched_rust_tls_images,
      'auth' => { 'existingSecret' => 'ext-runtime' },
      'serviceAccount' => { 'annotations' => { 'eks.amazonaws.com/role-arn' => 'arn:aws:iam::123456789012:role/posthog' } },
      'postgres' => { 'enabled' => false, 'external' => { 'host' => 'rds.example.internal', 'port' => 6432, 'user' => 'pgadmin' } },
      'redis' => { 'enabled' => false, 'external' => { 'host' => 'redis.example.internal', 'port' => 6380, 'tls' => true, 'urlSecretKey' => 'EXT_REDIS_URL' } },
      'valkey' => { 'enabled' => false, 'external' => { 'host' => 'valkey.example.internal', 'port' => 6381, 'tls' => true, 'passwordSecretKey' => 'EXT_VALKEY_PW' } },
      'rustfs' => {
        'enabled' => false,
        'external' => {
          'endpoint' => 'https://s3.ap-northeast-2.amazonaws.com',
          'region' => 'ap-northeast-2',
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
          'BUCKET_PATH' => 'dlt',
          'AWS_REGION' => 'ap-northeast-2',
          'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://ph-dw.s3.ap-northeast-2.amazonaws.com/'
        }
      },
      'clickhouse' => {
        'serviceAccountName' => 'ch-irsa',
        'settings' => {
          's3UseEnvironmentCredentials' => true,
          'remoteUrlAllowHosts' => ['^.+\\.s3\\..+\\.amazonaws\\.com$', '^rustfs-storage$']
        }
      }
    }
    byo_docs = render(byo_values)

    %w[postgres-db redis valkey rustfs-storage].each do |svc|
      raise "BYO mode must skip bundled Deployment #{svc}" if find_dep(byo_docs, svc)
      raise "BYO mode must skip bundled Service #{svc}" if byo_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == svc }
      raise "BYO mode must skip bundled PVC #{svc}" if byo_docs.any? { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == svc }
    end
    raise 'BYO mode must still keep bundled etcd PVC' unless byo_docs.any? { |d| d['kind'] == 'PersistentVolumeClaim' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'etcd' }

    byo_job = byo_docs.find { |d| d['kind'] == 'Job' }
    byo_inits = byo_job.dig('spec', 'template', 'spec', 'initContainers')
    raise 'BYO rustfs.enabled=false must skip rustfs-init' if byo_inits.any? { |c| c['name'] == 'rustfs-init' }
    wait_pg_env = byo_inits.find { |c| c['name'] == 'wait-for-postgres' }.fetch('env')
    raise 'wait-for-postgres did not expand external PG host/port/user' unless env_value(wait_pg_env, 'PGHOST') == 'rds.example.internal' &&
      env_value(wait_pg_env, 'PGPORT') == '6432' && env_value(wait_pg_env, 'POSTGRES_USER') == 'pgadmin'
    byo_ev_def_env = byo_inits.find { |c| c['name'] == 'postgres-patches' }.fetch('env')
    raise 'BYO postgres-patches must read DATABASE_URL from external auth secret' unless byo_ev_def_env.include?(
      { 'name' => 'DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'DATABASE_URL' } } }
    )

    byo_sas = byo_docs.select { |d| d['kind'] == 'ServiceAccount' }
    irsa_role = 'arn:aws:iam::123456789012:role/posthog'
    default_sa = byo_sas.find { |sa| sa.dig('metadata', 'name') == 'arch-default' }
    wait_sa = byo_sas.find { |sa| sa.dig('metadata', 'name') == 'arch-migration-wait' }
    storage_sa = byo_sas.find { |sa| sa.dig('metadata', 'name') == 'arch-app-storage' }
    mig_sa = byo_sas.find { |sa| sa.dig('metadata', 'name') == 'arch-migration' }
    raise 'Expected 4 ServiceAccounts with IRSA scoped only to app-storage and migration (not default or migration-wait)' unless byo_sas.size == 4 &&
      default_sa && default_sa.dig('metadata', 'annotations').nil? &&
      wait_sa && wait_sa.dig('metadata', 'annotations').nil? &&
      storage_sa&.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == irsa_role &&
      mig_sa&.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == irsa_role
    raise 'web must use arch-app-storage ServiceAccount' unless find_dep(byo_docs, 'web').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-app-storage'
    raise 'capture must use non-storage arch-migration-wait ServiceAccount' unless find_dep(byo_docs, 'capture').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait'
    raise 'cdp-hogflow-scheduler must use non-storage arch-migration-wait ServiceAccount' unless find_dep(byo_docs, 'cdp-hogflow-scheduler').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait'
    raise 'cdp-hogflow-matcher must use non-storage arch-migration-wait ServiceAccount' unless find_dep(byo_docs, 'cdp-hogflow-matcher').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait'
    raise 'plugins must use arch-app-storage ServiceAccount for S3 email attachments' unless find_dep(byo_docs, 'plugins').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-app-storage'
    raise 'ingestion-ai must use arch-app-storage ServiceAccount for AI blob offload' unless find_dep(byo_docs, 'ingestion-ai').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-app-storage'
    %w[ingestion-analytics-processor ingestion-analytics-main ingestion-heatmaps-processor ingestion-warnings-processor].each do |w|
      raise "#{w} must use non-storage arch-migration-wait ServiceAccount" unless find_dep(byo_docs, w).dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-migration-wait'
    end
    raise 'recording-rasterizer must use arch-app-storage ServiceAccount' unless find_dep(byo_docs, 'recording-rasterizer').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-app-storage'
    raise 'temporal-worker-llma-evals must use arch-app-storage ServiceAccount' unless find_dep(byo_docs, 'temporal-worker-llma-evals').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-app-storage'
    raise 'caddy-proxy must use zero-RBAC arch-default ServiceAccount' unless find_dep(byo_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'serviceAccountName') == 'arch-default'

    byo_web_env = container_env(find_dep(byo_docs, 'web'))
    raise 'web missing external PG env' unless env_value(byo_web_env, 'PGHOST') == 'rds.example.internal' && env_value(byo_web_env, 'PGPORT') == '6432' && env_value(byo_web_env, 'PGUSER') == 'pgadmin'
    raise 'web REDIS_URL must reference urlSecretKey' unless byo_web_env.include?({ 'name' => 'REDIS_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'EXT_REDIS_URL' } } })
    raise 'web must omit DATA_WAREHOUSE_REDIS_HOST/PORT when external Redis uses TLS/urlSecretKey and no plaintext unauth Valkey fallback exists' if byo_web_env.any? { |e| %w[DATA_WAREHOUSE_REDIS_HOST DATA_WAREHOUSE_REDIS_PORT].include?(e['name']) }
    byo_notes = render_notes(byo_values)
    raise 'BYO mode with TLS/AUTH Redis + TLS/AUTH Valkey and enabled Data Warehouse must warn about DATA_WAREHOUSE_REDIS_HOST/PORT' unless byo_notes.include?('WARNING: Upstream Data Warehouse V3 pipeline locks')
    raise 'web external S3 bucket/endpoint/region mismatch' unless env_value(byo_web_env, 'OBJECT_STORAGE_ENDPOINT') == 'https://s3.ap-northeast-2.amazonaws.com' &&
      env_value(byo_web_env, 'OBJECT_STORAGE_BUCKET') == 'ph-obj' &&
      env_value(byo_web_env, 'OBJECT_STORAGE_REGION') == 'ap-northeast-2' &&
      env_value(byo_web_env, 'BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT') == 'https://s3.ap-northeast-2.amazonaws.com' &&
      env_value(byo_web_env, 'BATCH_EXPORT_OBJECT_STORAGE_REGION') == 'ap-northeast-2' &&
      env_value(byo_web_env, 'BATCH_EXPORT_INTERNAL_STAGING_BUCKET') == 'ph-obj' &&
      env_value(byo_web_env, 'NOTEBOOKS_FRAME_STORE_S3_ENDPOINT') == '' &&
      env_value(byo_web_env, 'IDENTITY_MATCHING_S3_ENDPOINT') == '' &&
      env_value(byo_web_env, 'DICTIONARY_STAGING_S3_ENDPOINT') == '' &&
      env_value(byo_web_env, 'DATA_DELETION_STAGING_S3_ENDPOINT') == '' &&
      env_value(byo_web_env, 'SESSION_RECORDING_V2_S3_BUCKET') == 'ph-replay' &&
      env_value(byo_web_env, 'AI_BLOB_S3_BUCKET') == 'ph-ai' &&
      env_value(byo_web_env, 'AI_BLOB_S3_PREFIX') == 'aio/' &&
      env_value(byo_web_env, 'OBJECT_STORAGE_FORCE_PATH_STYLE') == 'false'
    %w[WORKFLOWS_CANCEL_JWT_SECRET WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET].each do |k|
      raise "BYO web #{k} must mount from ext-runtime with optional=true" unless byo_web_env.include?({
        'name' => k,
        'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => k, 'optional' => true } }
      })
    end
    %w[OBJECT_STORAGE_ACCESS_KEY_ID OBJECT_STORAGE_SECRET_ACCESS_KEY SESSION_RECORDING_V2_S3_ACCESS_KEY_ID SESSION_RECORDING_V2_S3_SECRET_ACCESS_KEY DATAWAREHOUSE_LOCAL_ACCESS_KEY DATAWAREHOUSE_LOCAL_ACCESS_SECRET].each do |k|
      raise "useWorkloadIdentity=true must omit static S3 credential #{k} on web" if byo_web_env.any? { |e| e['name'] == k }
    end

    byo_plugins_env = container_env(find_dep(byo_docs, 'plugins'))
    ext_redis_ref = { 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'EXT_REDIS_URL' } } }
    raise 'plugins missing external Valkey auth/TLS or native REDIS_URL fallback (clears *_REDIS_HOST to prevent plaintext logging)' unless env_value(byo_plugins_env, 'CDP_VALKEY_HOST') == 'valkey.example.internal' &&
      env_value(byo_plugins_env, 'CDP_VALKEY_PORT') == '6381' &&
      env_value(byo_plugins_env, 'CDP_VALKEY_TLS') == 'true' &&
      %w[CDP_VALKEY_PASSWORD CDP_FREQUENCY_CAP_VALKEY_PASSWORD CDP_EMAIL_ATTACHMENTS_VALKEY_PASSWORD SES_RATE_LIMITER_VALKEY_PASSWORD].all? { |vk|
        byo_plugins_env.include?({ 'name' => vk, 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'EXT_VALKEY_PW' } } })
      } &&
      env_value(byo_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_BUCKET') == 'ph-obj' &&
      env_value(byo_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_PREFIX') == 'email-attachments' &&
      env_value(byo_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_REGION') == 'ap-northeast-2' &&
      env_value(byo_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_ENDPOINT') == '' &&
      env_value(byo_plugins_env, 'CDP_EMAIL_ATTACHMENTS_S3_PUBLIC_ENDPOINT') == '' &&
      env_value(byo_plugins_env, 'LOGS_REDIS_TLS') == 'true' &&
      byo_plugins_env.include?(ext_redis_ref.merge('name' => 'REDIS_URL')) &&
      env_value(byo_plugins_env, 'CDP_REDIS_HOST') == '' &&
      env_value(byo_plugins_env, 'LOGS_REDIS_HOST') == '' &&
      env_value(byo_plugins_env, 'TRACES_REDIS_HOST') == '' &&
      env_value(byo_plugins_env, 'CDP_EMAIL_TRACKING_URL') == 'https://posthog.example.test' &&
      env_value(byo_plugins_env, 'TEMPORAL_HOST') == 'temporal' &&
      env_value(byo_plugins_env, 'TEMPORAL_PORT') == '7233' &&
      byo_plugins_env.include?({ 'name' => 'WORKFLOWS_CANCEL_JWT_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'WORKFLOWS_CANCEL_JWT_SECRET', 'optional' => true } } })
    raise 'plugins must omit CDP_REDIS_PORT when redis urlSecretKey is set' if byo_plugins_env.any? { |e| e['name'] == 'CDP_REDIS_PORT' }
    raise 'plugins must not receive unused OBJECT_STORAGE_* env vars' if byo_plugins_env.any? { |e| e['name'].start_with?('OBJECT_STORAGE_') }
    %w[CDP_EMAIL_ATTACHMENTS_S3_ACCESS_KEY_ID CDP_EMAIL_ATTACHMENTS_S3_SECRET_ACCESS_KEY].each do |k|
      raise "useWorkloadIdentity=true must omit static email attachment S3 credential #{k} on plugins" if byo_plugins_env.any? { |e| e['name'] == k }
    end

    byo_matcher_env = container_env(find_dep(byo_docs, 'cdp-hogflow-matcher'))
    raise 'cdp-hogflow-matcher missing external Valkey auth/TLS or REDIS_URL fallback' unless env_value(byo_matcher_env, 'CDP_VALKEY_HOST') == 'valkey.example.internal' &&
      env_value(byo_matcher_env, 'CDP_VALKEY_TLS') == 'true' &&
      byo_matcher_env.include?({ 'name' => 'CDP_VALKEY_PASSWORD', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'EXT_VALKEY_PW' } } }) &&
      !byo_matcher_env.any? { |e| %w[CDP_FREQUENCY_CAP_VALKEY_PASSWORD CDP_EMAIL_ATTACHMENTS_VALKEY_PASSWORD SES_RATE_LIMITER_VALKEY_PASSWORD].include?(e['name']) } &&
      env_value(byo_matcher_env, 'CDP_REDIS_HOST') == '' &&
      !byo_matcher_env.any? { |e| e['name'] == 'CDP_REDIS_PORT' }
    byo_sched_env = container_env(find_dep(byo_docs, 'cdp-hogflow-scheduler'))
    raise 'cdp-hogflow-scheduler must omit unused Valkey envs' if byo_sched_env.any? { |e| e['name'].include?('_VALKEY_') }

    byo_rast_env = container_env(find_dep(byo_docs, 'recording-rasterizer'))
    raise 'recording-rasterizer external AWS virtual-hosted S3 mismatch' unless env_value(byo_rast_env, 'VIDEO_EXPORT_OBJECT_STORAGE_ENDPOINT') == '' &&
      env_value(byo_rast_env, 'VIDEO_EXPORT_OBJECT_STORAGE_REGION') == 'ap-northeast-2' &&
      !byo_rast_env.any? { |e| %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY].include?(e['name']) }

    raise 'web missing PERSONHOG_LIFECYCLE_ADDR=personhog-router-leader:50054' unless env_value(byo_web_env, 'PERSONHOG_LIFECYCLE_ADDR') == 'personhog-router-leader:50054'
    byo_rec_env = container_env(find_dep(byo_docs, 'recording-api'))
    raise 'recording-api SESSION_RECORDING_API_REDIS_HOST must use urlSecretKey' unless byo_rec_env.include?(ext_redis_ref.merge('name' => 'SESSION_RECORDING_API_REDIS_HOST'))
    %w[ingestion-analytics-processor ingestion-ai].each do |svc|
      svc_env = container_env(find_dep(byo_docs, svc))
      raise "#{svc} COOKIELESS_REDIS_HOST & CDP_REDIS_HOST must clear to empty for native REDIS_URL fallback" unless svc_env.include?(ext_redis_ref.merge('name' => 'REDIS_URL')) &&
        env_value(svc_env, 'COOKIELESS_REDIS_HOST') == '' &&
        env_value(svc_env, 'CDP_REDIS_HOST') == ''
    end
    byo_hm_env = container_env(find_dep(byo_docs, 'ingestion-heatmaps-processor'))
    raise 'ingestion-heatmaps-processor COOKIELESS_REDIS_HOST must clear to empty for native REDIS_URL fallback' unless byo_hm_env.include?(ext_redis_ref.merge('name' => 'REDIS_URL')) &&
      env_value(byo_hm_env, 'COOKIELESS_REDIS_HOST') == ''
    byo_ff_env = container_env(find_dep(byo_docs, 'feature-flags'))
    raise 'feature-flags missing OBJECT_STORAGE_REGION' unless env_value(byo_ff_env, 'OBJECT_STORAGE_REGION') == 'ap-northeast-2'
    raise 'feature-flags missing SECRET_KEY secretKeyRef' unless byo_ff_env.include?({
      'name' => 'SECRET_KEY',
      'valueFrom' => { 'secretKeyRef' => { 'name' => 'ext-runtime', 'key' => 'SECRET_KEY' } }
    })

    # External plaintext Redis (tls=false, no urlSecretKey) should still set DATA_WAREHOUSE_REDIS_HOST/PORT.
    plain_redis_web = container_env(find_dep(render({ 'redis' => { 'enabled' => false, 'external' => { 'host' => 'plain-redis.internal', 'port' => 6389 } } }), 'web'))
    raise 'plaintext external Redis should set DATA_WAREHOUSE_REDIS_HOST/PORT' unless env_value(plain_redis_web, 'DATA_WAREHOUSE_REDIS_HOST') == 'plain-redis.internal' &&
      env_value(plain_redis_web, 'DATA_WAREHOUSE_REDIS_PORT') == '6389'

    byo_ch = byo_docs.find { |d| d['kind'] == 'ClickHouseCluster' }
    raise 'ClickHouse serviceAccountName missing' unless byo_ch.dig('spec', 'podTemplate', 'serviceAccountName') == 'ch-irsa'
    byo_cm = byo_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    xml_with_doc(byo_cm['clickhouse--server.xml']) do |byo_server_xml|
      raise 'ClickHouse global <s3><use_environment_credentials> must be true when s3UseEnvironmentCredentials=true' unless REXML::XPath.first(byo_server_xml, '//s3/use_environment_credentials')&.text == 'true'
      raise 'ClickHouse warehouse <use_environment_credentials> not rendered' unless REXML::XPath.first(byo_server_xml, '//s3/warehouse/use_environment_credentials')&.text == 'true'
      raise 'ClickHouse IRSA mode should omit static access_key_id when unset' if REXML::XPath.first(byo_server_xml, '//s3/warehouse/access_key_id')
      allow_hosts = REXML::XPath.match(byo_server_xml, '//remote_url_allow_hosts/host_regexp').map(&:text)
      raise "ClickHouse remoteUrlAllowHosts mismatch: #{allow_hosts}" unless allow_hosts == ['^.+\\.s3\\..+\\.amazonaws\\.com$', '^rustfs-storage$']
    end
    raise 'BYO rustfs.enabled=false must omit @rustfs-storage from Caddyfile' if byo_cm['Caddyfile'].include?('@rustfs-storage')

    # Also test global ClickHouse s3UseEnvironmentCredentials without warehouse endpoint, and empty remoteUrlAllowHosts.
    ch_global_irsa = render({ 'clickhouse' => { 'settings' => { 's3UseEnvironmentCredentials' => true, 'remoteUrlAllowHosts' => [] } } })
    xml_with_doc(ch_global_irsa.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml')) do |ch_irsa_xml|
      raise 'Global ClickHouse s3UseEnvironmentCredentials missing' unless REXML::XPath.first(ch_irsa_xml, '//s3/use_environment_credentials')&.text == 'true'
      raise 'Empty remoteUrlAllowHosts should emit empty element' unless REXML::XPath.match(ch_irsa_xml, '//remote_url_allow_hosts/host_regexp').empty?
    end

    # B2. HTTP Health Probes + preStop + Security Context Hygiene.
    probe_expectations = {
      'web' => { r: '/_readyz?role=web', l: '/_livez', port: 8000, prestop: true },
      'capture' => { r: '/_readiness', l: '/_liveness', port: 3000, prestop: true },
      'capture-ai' => { r: '/_readiness', l: '/_liveness', port: 3000, prestop: true },
      'replay-capture' => { r: '/_readiness', l: '/_liveness', port: 3000, prestop: true },
      'capture-logs' => { r: '/_readiness', l: '/_liveness', port: 8080, prestop: true },
      'feature-flags' => { r: '/_readiness', l: '/_liveness', port: 3001, prestop: true },
      'hypercache-server' => { r: '/_readiness', l: '/_liveness', port: 3002, prestop: true },
      'cymbal' => { r: '/_readiness', l: '/_liveness', port: 3302, prestop: true },
      'cymbal-resolution' => { r: '/_readiness', l: '/_liveness', port: 9101, prestop: true },
      'cymbal-notifications' => { r: '/_readiness', l: '/_liveness', port: 9102, prestop: true },
      'plugins' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'cdp-hogflow-scheduler' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'cdp-hogflow-matcher' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'cdp-data-warehouse-events' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'recording-api' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'recording-rasterizer' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'ingestion-ai' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'ingestion-analytics-processor' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'ingestion-heatmaps-processor' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'ingestion-warnings-processor' => { r: '/_ready', l: '/_health', port: 6738, prestop: true },
      'ingestion-analytics-main' => { r: '/_readiness', l: '/_liveness', port: 3301, prestop: true },
      'ingestion-analytics-historical' => { r: '/_readiness', l: '/_liveness', port: 3301, prestop: true },
      'ingestion-analytics-overflow' => { r: '/_readiness', l: '/_liveness', port: 3301, prestop: true },
      'ingestion-heatmaps-consumer' => { r: '/_readiness', l: '/_liveness', port: 3301, prestop: true },
      'ingestion-warnings-consumer' => { r: '/_readiness', l: '/_liveness', port: 3301, prestop: true },
      'livestream' => { r: '/metrics', l: '/metrics', port: 8080, prestop: true },
      'personhog-router' => { r: '/_readiness', l: '/_liveness', port: 9101, prestop: true },
      'personhog-router-leader' => { r: '/_readiness', l: '/_liveness', port: 9104, prestop: true },
      'personhog-replica' => { r: '/_readiness', l: '/_liveness', port: 9100, prestop: true },
      'personhog-leader' => { r: '/_readiness', l: '/_liveness', port: 9102, prestop: true },
      'personhog-identity' => { r: '/_readiness', l: '/_liveness', port: 9108, prestop: true },
      'personhog-writer' => { r: '/_readiness', l: '/_liveness', port: 9103, prestop: false },
      'personhog-publisher' => { r: '/_readiness', l: '/_liveness', port: 9105, prestop: false },
      'personhog-changelog-relay' => { r: '/_readiness', l: '/_liveness', port: 9106, prestop: false },
      'property-defs-rs' => { r: '/_readiness', l: '/_liveness', port: 3001, prestop: false },
      'property-defs-ai' => { r: '/_readiness', l: '/_liveness', port: 3001, prestop: false }
    }
    probe_expectations.each do |name, exp|
      c = find_dep(default_docs, name).dig('spec', 'template', 'spec', 'containers', 0)
      rp = c.dig('readinessProbe', 'httpGet')
      lp = c.dig('livenessProbe', 'httpGet')
      raise "#{name}: readinessProbe mismatch: #{rp}" unless rp == { 'path' => exp[:r], 'port' => exp[:port] }
      raise "#{name}: livenessProbe mismatch: #{lp}" unless lp == { 'path' => exp[:l], 'port' => exp[:port] }
      prestop = c.dig('lifecycle', 'preStop', 'sleep', 'seconds')
      if exp[:prestop]
        raise "#{name}: missing native preStop sleep 5" unless prestop == 5
      end
      ro_root_workloads = %w[
        capture capture-ai replay-capture capture-logs feature-flags hypercache-server
        cymbal cymbal-resolution cymbal-notifications livestream property-defs-rs property-defs-ai
        ingestion-analytics-main ingestion-analytics-historical ingestion-analytics-overflow
        ingestion-heatmaps-consumer ingestion-warnings-consumer
        personhog-router personhog-router-leader personhog-replica personhog-leader
        personhog-identity personhog-writer personhog-publisher personhog-changelog-relay
      ]
      sc = c['securityContext']
      expected_sc = if name == 'web'
                      { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'add' => %w[SETUID SETGID], 'drop' => ['ALL'] } }
                    elsif ro_root_workloads.include?(name)
                      { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] }, 'readOnlyRootFilesystem' => true }
                    else
                      { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] } }
                    end
      raise "#{name}: missing hardened securityContext: #{sc}" unless sc == expected_sc
    end

    caddy_dep = find_dep(default_docs, 'caddy-proxy')
    caddy_pod_sc = caddy_dep.dig('spec', 'template', 'spec', 'securityContext')
    caddy_c = caddy_dep.dig('spec', 'template', 'spec', 'containers', 0)
    raise "caddy-proxy must drop ALL without NET_BIND_SERVICE and set readOnlyRootFilesystem: #{caddy_c['securityContext']}" unless caddy_c['securityContext'] == {
      'allowPrivilegeEscalation' => false,
      'capabilities' => { 'drop' => ['ALL'] },
      'readOnlyRootFilesystem' => true
    }
    raise 'caddy-proxy missing /tmp emptyDir 64Mi' unless caddy_dep.dig('spec', 'template', 'spec', 'volumes').any? { |v| v['name'] == 'tmp' && v.dig('emptyDir', 'sizeLimit') == '64Mi' } &&
      caddy_c['volumeMounts'].any? { |m| m['name'] == 'tmp' && m['mountPath'] == '/tmp' }
    raise "caddy-proxy must run non-root with RuntimeDefault seccomp: #{caddy_pod_sc}" unless caddy_pod_sc == {
      'seccompProfile' => { 'type' => 'RuntimeDefault' },
      'runAsNonRoot' => true,
      'runAsUser' => 1000,
      'runAsGroup' => 1000
    }
    raise 'caddy-proxy container port must be 8080' unless caddy_c['ports'].find { |p| p['name'] == 'p80' }['containerPort'] == 8080
    raise "caddy-proxy readiness/liveness probes must use HTTP /_caddy/health on 8080: #{caddy_c['readinessProbe']} / #{caddy_c['livenessProbe']}" unless caddy_c.dig('readinessProbe', 'httpGet') == { 'path' => '/_caddy/health', 'port' => 8080 } &&
      caddy_c.dig('livenessProbe', 'httpGet') == { 'path' => '/_caddy/health', 'port' => 8080 }
    caddy_svc = default_docs.find { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'caddy-proxy' }
    p80_svc = caddy_svc.dig('spec', 'ports').find { |p| p['name'] == 'p80' }
    raise "caddy-proxy Service p80 must map 80 -> 8080: #{p80_svc}" unless p80_svc['port'] == 80 && p80_svc['targetPort'] == 8080
    raise 'caddy-proxy missing native preStop sleep 5' unless caddy_c.dig('lifecycle', 'preStop', 'sleep', 'seconds') == 5
    raise 'Caddyfile must disable admin API, bind :8080, set grace_period 30s, and serve /_caddy/health on :8080 and :8081' unless caddyfile.include?("admin off") && caddyfile.include?("grace_period 30s") && caddyfile.include?(":8080 {") && !caddyfile.include?(":80 {") && caddyfile.scan("handle /_caddy/health").length == 2

    # Bundled postgres/redis drop all non-entrypoint capabilities (keeping only chown/setuid/setgid for gosu/su-exec); stateless valkey runs strictly non-root + read-only.
    %w[postgres-db redis].each do |svc|
      sc = find_dep(default_docs, svc).dig('spec', 'template', 'spec', 'containers', 0, 'securityContext')
      raise "#{svc} missing scoped entrypoint capabilities: #{sc}" unless sc == {
        'allowPrivilegeEscalation' => false,
        'capabilities' => { 'add' => %w[CHOWN DAC_OVERRIDE FOWNER SETUID SETGID], 'drop' => ['ALL'] }
      }
    end
    vk_c_sec = find_dep(default_docs, 'valkey').dig('spec', 'template', 'spec', 'containers', 0, 'securityContext')
    raise "valkey missing hardened readOnlyRootFilesystem securityContext: #{vk_c_sec}" unless vk_c_sec == {
      'allowPrivilegeEscalation' => false,
      'capabilities' => { 'drop' => ['ALL'] },
      'readOnlyRootFilesystem' => true
    }
    etcd_c_sec = find_dep(default_docs, 'etcd').dig('spec', 'template', 'spec', 'containers', 0, 'securityContext')
    raise "etcd missing hardened readOnlyRootFilesystem securityContext: #{etcd_c_sec}" unless etcd_c_sec == {
      'allowPrivilegeEscalation' => false,
      'capabilities' => { 'drop' => ['ALL'] },
      'readOnlyRootFilesystem' => true
    }
    %w[rustfs-storage temporal].each do |svc|
      c = find_dep(default_docs, svc).dig('spec', 'template', 'spec', 'containers', 0)
      raise "#{svc} missing hardened securityContext" unless c['securityContext'] == { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] } }
    end

    # B3. Modular Feature Toggles (all optional features off).
    disabled_workloads = %w[
      replay-capture ingestion-sessionreplay recording-api recording-rasterizer
      cymbal cymbal-resolution cymbal-notifications ingestion-error-tracking
      capture-logs ingestion-logs ingestion-metrics ingestion-traces
      capture-ai ingestion-ai property-defs-ai temporal-worker-llma-evals
      cdp-data-warehouse-events warehouse-load-worker livestream browserless
    ]
    disabled_workloads.each do |w|
      raise "disabled feature workload #{w} Deployment must be omitted" if find_dep(min_docs, w)
      raise "disabled feature workload #{w} Service must be omitted" if min_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == w }
      raise "disabled feature workload #{w} ServiceMonitor must be omitted" if min_docs.any? { |d| d['kind'] == 'ServiceMonitor' && d.dig('metadata', 'name') == "arch-#{w}" }
    end
    raise 'disabled errorTracking must also omit cymbal-resolution-headless Service' if min_docs.any? { |d| d['kind'] == 'Service' && d.dig('metadata', 'name') == 'cymbal-resolution-headless' }
    %w[
      web capture feature-flags hypercache-server
      ingestion-analytics-processor ingestion-analytics-main ingestion-analytics-historical ingestion-analytics-overflow
      ingestion-heatmaps-processor ingestion-heatmaps-consumer ingestion-warnings-processor ingestion-warnings-consumer
      plugins cdp-hogflow-scheduler cdp-hogflow-matcher caddy-proxy personhog-router
    ].each do |w|
      raise "core workload #{w} must remain enabled" unless find_dep(min_docs, w)
    end
    min_cm = min_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
    %w[@replay-capture @capture-ai @capture-logs @livestream].each do |matcher|
      raise "Caddyfile must still declare #{matcher} to return explicit 404 when disabled" unless min_cm['Caddyfile'].include?(matcher)
    end
    %w[replay-capture:3000 capture-ai:3000 capture-logs:4318 livestream:8080].each do |upstream|
      raise "Caddyfile must omit disabled upstream #{upstream}" if min_cm['Caddyfile'].include?(upstream)
    end
    raise 'Caddyfile must return explicit 404 for disabled features ahead of @capture' unless min_cm['Caddyfile'].include?('respond 404')
    raise 'Caddyfile must omit :8081 when dataWarehouse is disabled' if min_cm['Caddyfile'].include?(':8081')
    raise 'caddy-proxy container must omit p8081 when dataWarehouse is disabled' if find_dep(min_docs, 'caddy-proxy').dig('spec', 'template', 'spec', 'containers', 0, 'ports').any? { |p| p['name'] == 'p8081' }
    min_ls = YAML.safe_load(min_cm['livestream.yaml'])
    raise 'livestream.yaml must disable session_recording consumer when sessionReplay is off' unless min_ls.dig('consumers', 'session_recording', 'enabled') == false
    min_cw_env = container_env(find_dep(min_docs, 'celery-worker'))
    min_tdw_env = container_env(find_dep(min_docs, 'temporal-django-worker'))
    raise 'web must clear LIVESTREAM_HOST when livestream feature is disabled' unless env_value(min_web_env, 'LIVESTREAM_HOST') == ''
    raise 'web must omit BROWSERLESS_* when browserless feature is disabled' if min_web_env.any? { |e| e['name'].start_with?('BROWSERLESS_', 'HEATMAP_BROWSERLESS_') }
    raise 'celery-worker must omit BROWSERLESS_* when browserless feature is disabled' if min_cw_env.any? { |e| e['name'].start_with?('BROWSERLESS_', 'HEATMAP_BROWSERLESS_') }
    raise 'temporal-django-worker must omit BROWSERLESS_* when browserless feature is disabled' if min_tdw_env.any? { |e| e['name'].start_with?('BROWSERLESS_', 'HEATMAP_BROWSERLESS_') }
    raise 'web must omit RECORDING_API_* when sessionReplay feature is disabled' if min_web_env.any? { |e| e['name'].start_with?('RECORDING_API_') }
    raise 'web must omit AI_BLOB_S3_BUCKET/AI_BLOB_S3_PREFIX when aiEvents feature is disabled' if min_web_env.any? { |e| %w[AI_BLOB_S3_BUCKET AI_BLOB_S3_PREFIX].include?(e['name']) }

    # Ultra-tiny Postgres (< 43Mi) effective_cache_size must stay strictly < 100% of container memory.
    ultra_pg_args = find_dep(render({ 'workloads' => { 'postgres-db' => { 'resources' => { 'requests' => { 'memory' => '16Mi' }, 'limits' => { 'memory' => '32Mi' } } } } }), 'postgres-db')
                      .dig('spec', 'template', 'spec', 'containers', 0, 'args')
    raise "ultra-tiny postgres effective_cache_size mismatch: #{ultra_pg_args}" unless ultra_pg_args.include?('effective_cache_size=24MB') && ultra_pg_args.include?('shared_buffers=16MB')

    # Feature toggles MUST NOT change the migration Job hash.
    min_hash = min_docs.find { |d| d['kind'] == 'Job' }.dig('metadata', 'annotations', 'posthog.com/migration-hash')
    raise 'Toggling features or ServiceMonitor must not change migration Job hash' unless default_hash == min_hash

    # B4. Per-Workload HPA, Scheduling, Annotations, and ServiceMonitor.
    web_dep = find_dep(ext_docs, 'web')
    raise 'Deployment must omit spec.replicas when autoscaling.enabled=true' if web_dep.fetch('spec').key?('replicas')
    web_pod = web_dep.dig('spec', 'template', 'spec')
    raise 'web nodeSelector override failed' unless web_pod['nodeSelector'] == { 'workload.pool' => 'web' }
    raise 'web tolerations override failed' unless web_pod['tolerations'].first['key'] == 'web'
    raise 'web topologySpreadConstraints missing or missing auto labelSelector' unless web_pod['topologySpreadConstraints'].first['topologyKey'] == 'topology.kubernetes.io/zone' &&
      web_pod['topologySpreadConstraints'].first.dig('labelSelector', 'matchLabels') == { 'app.kubernetes.io/component' => 'web', 'app.kubernetes.io/instance' => 'arch' }
    raise 'web podAnnotations missing' unless web_dep.dig('spec', 'template', 'metadata', 'annotations', 'custom.io/owner') == 'platform'
    raise 'web securityContext merge failed' unless web_pod.dig('containers', 0, 'securityContext', 'allowPrivilegeEscalation') == false &&
      web_pod.dig('containers', 0, 'securityContext', 'readOnlyRootFilesystem') == false

    capture_pod = find_dep(ext_docs, 'capture').dig('spec', 'template', 'spec')
    raise 'explicit empty nodeSelector {} must clear global nodeSelector' unless capture_pod['nodeSelector'] == {}

    web_hpa = ext_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-web' }
    raise 'web HPA mismatch' unless web_hpa && web_hpa['apiVersion'] == 'autoscaling/v2' &&
      web_hpa.dig('spec', 'minReplicas') == 2 && web_hpa.dig('spec', 'maxReplicas') == 8 &&
      web_hpa.dig('spec', 'metrics').size == 2
    raise 'web HPA minReplicas=2 must create PDB' unless ext_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-web' }

    cap_hpa = ext_docs.find { |d| d['kind'] == 'HorizontalPodAutoscaler' && d.dig('metadata', 'name') == 'arch-capture' }
    raise 'capture HPA should default CPU utilization to 80 when no metric specified' unless cap_hpa.dig('spec', 'metrics', 0, 'resource', 'target', 'averageUtilization') == 80
    raise 'capture HPA minReplicas=1 should not create PDB' if ext_docs.any? { |d| d['kind'] == 'PodDisruptionBudget' && d.dig('metadata', 'name') == 'arch-capture' }

    raise "Expected >= 20 ServiceMonitors when enabled, got #{sms.size}" unless sms.size >= 20
    router_sm = sms.find { |d| d.dig('metadata', 'name') == 'arch-personhog-router' }
    raise 'personhog-router ServiceMonitor mismatch' unless router_sm.dig('metadata', 'labels', 'release') == 'kube-prometheus' &&
      router_sm.dig('spec', 'endpoints', 0, 'port') == 'p9101' &&
      router_sm.dig('spec', 'endpoints', 0, 'path') == '/metrics' &&
      router_sm.dig('spec', 'endpoints', 0, 'interval') == '15s'
    plugins_sm = sms.find { |d| d.dig('metadata', 'name') == 'arch-plugins' }
    raise 'plugins ServiceMonitor path must be /_metrics on p6738' unless plugins_sm.dig('spec', 'endpoints', 0, 'port') == 'p6738' &&
      plugins_sm.dig('spec', 'endpoints', 0, 'path') == '/_metrics'

    # HPA / podAnnotations / ServiceMonitor must NOT change migration Job hash.
    ext_hash = ext_docs.find { |d| d['kind'] == 'Job' }.dig('metadata', 'annotations', 'posthog.com/migration-hash')
    raise 'Per-workload HPA/annotations/ServiceMonitor must not change migration Job hash' unless ext_hash == default_hash

    # ---------------------------------------------------------------------------
    # Negative Validation Checks
    # ---------------------------------------------------------------------------
    # Layered overlays with warehouseHttp.enabled=true on external RustFS simply omit the secondary warehouse-http Ingress.
    ext_rf_wh_ing = render({
      'auth' => { 'existingSecret' => 'ext' },
      'ingress' => { 'enabled' => true, 'host' => 'posthog.example.test', 'tlsSecretName' => 'tls', 'warehouseHttp' => { 'enabled' => true } },
      'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8'] },
      'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'useWorkloadIdentity' => true } },
      'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => 'false', 'DATAWAREHOUSE_BUCKET' => 'b', 'DATAWAREHOUSE_BUCKET_DOMAIN' => 'd', 'BUCKET_URL' => 's3://b/p', 'BUCKET_PATH' => 'p' } }
    })
    raise 'external RustFS must omit arch-warehouse-http Ingress' if ext_rf_wh_ing.any? { |d| d['kind'] == 'Ingress' && d.dig('metadata', 'name') == 'arch-warehouse-http' }

    # External postgres without existingSecret (e.g. envFrom / CSI / Cloud SQL proxy) and external RustFS without 4 hardcoded Django warehouse vars render cleanly.
    render({ 'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal' } } })
    render({ 'auth' => { 'existingSecret' => 'ext' }, 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'accessKey' => 'ak' } } })

    assert_errors([
      { values: { 'postgres' => { 'enabled' => false } }, error: 'postgres.enabled=false requires postgres.external.host' },
      { values: { 'redis' => { 'enabled' => false } }, error: 'redis.enabled=false requires redis.external.host' },
      { values: { 'redis' => { 'enabled' => false, 'external' => { 'host' => 'r.internal', 'urlSecretKey' => 'R_URL' } } }, error: 'redis.external.urlSecretKey requires auth.existingSecret' },
      { values: { 'valkey' => { 'enabled' => false } }, error: 'valkey.enabled=false requires valkey.external.host' },
      { values: { 'valkey' => { 'enabled' => false, 'external' => { 'host' => 'v.internal', 'passwordSecretKey' => 'V_PW' } } }, error: 'valkey.external.passwordSecretKey requires auth.existingSecret' },
      { values: { 'rustfs' => { 'enabled' => false } }, error: 'rustfs.enabled=false requires rustfs.external.endpoint' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com' } } }, error: 'rustfs.enabled=false requires rustfs.external.accessKey' },
      { values: { 'rustfs' => { 'enabled' => false, 'external' => { 'endpoint' => 'https://s3.example.com', 'accessKey' => 'ak' } } }, error: 'rustfs.enabled=false requires auth.existingSecret' },
      { values: { 'workloads' => { 'postgres-db' => { 'autoscaling' => { 'enabled' => true, 'maxReplicas' => 3 } } } }, error: 'postgres-db.autoscaling is not supported' }
    ], threads: 2)
  end
end
