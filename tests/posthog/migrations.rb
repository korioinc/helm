# Verify deterministic content-hashed migration Jobs, decoupling from Kafka/ClickHouse scaling,
# rolling-upgrade Job/RBAC retention, and runtime behavior of readiness waiters and bootstrap scripts.
require 'fileutils'
require 'json'
require_relative 'test_helper'

include PosthogTestHelper

def fast_secrets?
  true
end

def migration_info(docs, sync_schema: true)
  job = docs.find { |obj| obj['kind'] == 'Job' && obj.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
  raise 'missing migration Job' unless job
  name = job.dig('metadata', 'name')
  hash = job.dig('metadata', 'annotations', 'posthog.com/migration-hash')
  raise "unexpected migration Job name #{name}" unless name == "test-migrate-#{hash[0, 8]}"
  raise 'migration Job must preserve completed history with resource-policy keep' unless job.dig('metadata', 'annotations', 'helm.sh/resource-policy') == 'keep'

  wait_role = docs.find { |obj| obj['kind'] == 'Role' && obj.dig('metadata', 'name') == 'test-migration-wait' }
  rule = wait_role.fetch('rules').first
  raise 'migration-wait Role must not restrict resourceNames to a single Job hash (breaks old ReplicaSet Pods)' if rule.key?('resourceNames')

  mig_role = docs.find { |obj| obj['kind'] == 'Role' && obj.dig('metadata', 'name') == 'test-migration' }
  raise 'migration Role must grant batch/jobs list for wait-for-prior-migration' unless mig_role.fetch('rules').include?({ 'apiGroups' => ['batch'], 'resources' => ['jobs'], 'verbs' => ['list'] })

  steps = job.dig('spec', 'template', 'spec', 'initContainers')
  step_names = steps.map { |c| c['name'] }
  expected_order = %w[
    wait-for-prior-migration wait-for-kafka personhog-etcd-init rustfs-init
    clickhouse-operator-ready clickhouse-init wait-for-postgres
    migrate-cyclotron migrate-behavioral-cohorts migrate-postgres postgres-patches migrate-clickhouse migrate-persons-async
  ]
  raise "unexpected initContainer order: #{step_names}" unless step_names == expected_order

  prior_step = steps.first
  raise 'wait-for-prior-migration missing CURRENT_JOB_NAME downward API' unless prior_step.fetch('env').include?(
    { 'name' => 'CURRENT_JOB_NAME', 'valueFrom' => { 'fieldRef' => { 'fieldPath' => "metadata.labels['batch.kubernetes.io/job-name']" } } }
  )

  lc_job = docs.find { |obj| obj['kind'] == 'Job' && obj.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
  raise 'missing standalone rustfs-lifecycle Job' unless lc_job &&
    lc_job.dig('metadata', 'name') == "test-rustfs-lifecycle-#{lc_job.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash')[0, 8]}" &&
    !lc_job.dig('metadata', 'annotations').key?('helm.sh/resource-policy') &&
    lc_job.dig('spec', 'activeDeadlineSeconds') >= 1200 &&
    lc_job.dig('spec', 'template', 'spec', 'serviceAccountName') == 'test-default'

  ch_cr = docs.find { |obj| obj['kind'] == 'ClickHouseCluster' }
  multi_node_ch = ch_cr.dig('spec', 'shards').to_i * ch_cr.dig('spec', 'replicas').to_i > 1
  migrations = steps.drop_while { |c| c['name'] != 'migrate-cyclotron' }
  ch_cmd = if multi_node_ch
             sync_schema ? %w[python /opt/posthog/migrate-clickhouse.py --sync-replicated-schema] : %w[python /opt/posthog/migrate-clickhouse.py]
           else
             sync_schema ? %w[./bin/migrate --scope=clickhouse] : %w[python manage.py migrate_clickhouse]
           end
  expected_cmds = {
    'migrate-cyclotron' => %w[cyclotron-node],
    'migrate-behavioral-cohorts' => %w[sqlx migrate run --source /migrations/behavioral_cohorts_migrations],
    'migrate-postgres' => %w[./bin/migrate --scope=postgres],
    'migrate-clickhouse' => ch_cmd,
    'migrate-persons-async' => %w[./bin/migrate --scope=persons --scope=async]
  }
  django_steps = %w[migrate-postgres migrate-clickhouse migrate-persons-async]
  migrations.each do |container|
    step_name = container['name']
    cmd = Array(container['command']) + Array(container['args'])
    if step_name == 'migrate-behavioral-cohorts'
      raise 'migrate-behavioral-cohorts must use sqlx-migrate image' unless container['image'].to_s.include?('sqlx-migrate')
      bc_sc = container.fetch('securityContext')
      raise "migrate-behavioral-cohorts must run non-root 65534:65534: #{bc_sc}" unless bc_sc['runAsNonRoot'] == true && bc_sc['runAsUser'] == 65534 && bc_sc['runAsGroup'] == 65534
      bc_env = Array(container['env'])
      raise 'migrate-behavioral-cohorts missing DATABASE_URL secretKeyRef' unless bc_env.any? do |e|
        e['name'] == 'DATABASE_URL' && e.dig('valueFrom', 'secretKeyRef', 'key') == 'DATABASE_URL'
      end
    end
    if step_name == 'postgres-patches'
      raise 'postgres-patches must use postgres image' unless container['image'].to_s.include?('postgres')
      script = cmd[2].to_s
      sh_out, sh_status = Open3.capture2e('sh', '-n', stdin_data: script)
      raise "postgres-patches script failed POSIX sh -n syntax check: #{sh_out}" unless sh_status.success?
      script_norm = script.gsub(/\s*\\\n\s*/, ' ')
      raise "unexpected postgres-patches command: #{cmd}" unless cmd.first(2) == %w[sh -ec] &&
        script_norm.include?('set -u') &&
        script_norm.include?('[ -z "${DATABASE_URL:-}" ]') &&
        script_norm.include?('unset LC_ALL') &&
        script_norm.include?('export LC_COLLATE=C') &&
        script_norm.include?('for patch in /opt/posthog/patches/*.sql; do') &&
        script_norm.include?('psql --no-psqlrc --dbname "$DATABASE_URL" --set=ON_ERROR_STOP=1 --file="$patch"')
      pg_env = container.fetch('env')
      raise 'postgres-patches missing PGCONNECT_TIMEOUT=10' unless pg_env.include?({ 'name' => 'PGCONNECT_TIMEOUT', 'value' => '10' })
      raise 'postgres-patches missing DATABASE_URL secretKeyRef' unless pg_env.any? do |e|
        e['name'] == 'DATABASE_URL' && e.dig('valueFrom', 'secretKeyRef', 'key') == 'DATABASE_URL'
      end
      pg_mounts = Array(container['volumeMounts']).map { |m| [m['subPath'], m['mountPath'], m['readOnly']] }
      raise "postgres-patches missing SQL patch mount: #{pg_mounts}" unless pg_mounts.include?(
        ['postgres-patch--001-event-definition-default.sql', '/opt/posthog/patches/001-event-definition-default.sql', true]
      )
      patch_paths = pg_mounts.map { |m| m[1] }.select { |p| p.start_with?('/opt/posthog/patches/') }
      raise "postgres-patches mounts must be sorted: #{patch_paths}" unless patch_paths == patch_paths.sort
      next
    end
    suffix = expected_cmds.fetch(step_name)
    if django_steps.include?(step_name)
      env = container.fetch('env')
      expected_ch_host = 'test-clickhouse-0-0-0.test-clickhouse-headless.tools-posthog.svc.cluster.local'
      %w[CLICKHOUSE_HOST CLICKHOUSE_MIGRATIONS_HOST CLICKHOUSE_LOGS_CLUSTER_HOST].each do |k|
        raise "migration #{step_name} missing #{k}=#{expected_ch_host}" unless env.include?({ 'name' => k, 'value' => expected_ch_host })
      end
      raise 'migration Django container missing default DEPLOYMENT=hobby' unless env.include?({ 'name' => 'DEPLOYMENT', 'value' => 'hobby' })
      runtime_only = %w[
        GRANIAN_WORKERS POSTHOG_GRANIAN_SHARED_SOCKET CSP_REPORT_ENDPOINT DISABLE_SECURE_SSL_REDIRECT
        LIVESTREAM_HOST FLAGS_BILLING_COUNTERS_ENABLED FEATURE_FLAGS_SERVICE_URL INTERNAL_REQUEST_TOKEN
        RECORDING_API_URL RECORDING_API_JWT_SECRET ANTHROPIC_API_KEY API_QUERIES_PER_TEAM OPENAI_MODEL
        OPENAI_API_KEY OPENAI_BASE_URL POSTHOG_SKIP_MIGRATION_CHECKS
        BATCH_EXPORT_INTERNAL_STAGING_BUCKET BATCH_EXPORT_OBJECT_STORAGE_ENDPOINT BATCH_EXPORT_OBJECT_STORAGE_REGION
        DATA_DELETION_STAGING_S3_ENDPOINT DICTIONARY_STAGING_S3_ENDPOINT IDENTITY_MATCHING_S3_ENDPOINT
        NOTEBOOKS_FRAME_STORE_S3_ENDPOINT BROWSERLESS_CDP_URL LIVESTREAM_AUTHORIZATION_SIGNING_KEYS
        CDP_LIQUID_VALIDATE_JWT_SECRET CONVERSATIONS_TICKETS_JWT_SECRET CUSTOMER_ANALYTICS_ACCOUNTS_JWT_SECRET TASKS_CREATE_JWT_SECRET
        WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET WORKFLOW_CLASSIFY_JWT_SECRET WORKFLOW_MESSAGE_OPT_OUT_JWT_SECRET
        WORKFLOW_SCOUT_RUN_JWT_SECRET WORKFLOW_SLACK_DM_TEAM_MEMBER_JWT_SECRET WORKFLOW_VISION_REQUEST_JWT_SECRET WORKFLOWS_CANCEL_JWT_SECRET
        WORKFLOWS_RESCHEDULE_JWT_SECRET WORKFLOWS_STEP_RESUME_JWT_SECRET WORKFLOWS_TRANSACTIONAL_EMAIL_JWT_SECRET
        BATCH_EXPORT_WORKFLOWS_API_URL CAPTURE_INTERNAL_URL CAPTURE_AI_INTERNAL_URL
        CAPTURE_REPLAY_INTERNAL_URL METRICS_RECORDING_RULES_INGEST_URL
        AI_BLOB_S3_BUCKET AI_BLOB_S3_PREFIX
      ]
      leaked = env.map { |e| e['name'] } & runtime_only
      raise "runtime-only vars leaked into migration Job: #{leaked.join(', ')}" unless leaked.empty?
    end
    if step_name == 'migrate-clickhouse'
      mounts = Array(container['volumeMounts']).map { |m| m['subPath'] }
      if multi_node_ch
        raise 'multi-node migrate-clickhouse must mount clickhouse--migrate.py' unless mounts == ['clickhouse--migrate.py']
      else
        raise 'single-node migrate-clickhouse must not mount clickhouse--migrate.py' unless mounts.empty?
      end
    end
    raise "unexpected #{step_name} command: #{cmd}" unless cmd == suffix
  end

  web_dep = docs.find { |o| o['kind'] == 'Deployment' && o.dig('metadata', 'name') == 'test-web' }
  web_pod = web_dep.dig('spec', 'template', 'spec')
  waiter = web_pod.fetch('initContainers').find { |c| c['name'] == 'wait-for-migration' }
  raise 'web missing wait-for-migration initContainer' unless waiter && waiter['args'].include?(name)
  raise 'web must skip duplicate startup migration checks' unless web_pod.fetch('containers').first.fetch('env').any? { |e|
    e == { 'name' => 'POSTHOG_SKIP_MIGRATION_CHECKS', 'value' => '1' }
  }
  hash
end

docs = render
baseline = migration_info(docs)
raise 'deterministic hash failed across identical renders' unless migration_info(render) == baseline

# These operational/capacity changes MUST NOT change the migration Job or restart all app Pods:
unchanged_cases = {
  'web replicas & env' => { 'workloads' => { 'web' => { 'replicas' => 4, 'env' => { 'GRANIAN_WORKERS' => '8' } } } },
  'kafka broker scale & resources' => { 'kafka' => { 'brokers' => { 'replicas' => 3, 'storage' => { 'size' => '200Gi' }, 'resources' => { 'limits' => { 'memory' => '8Gi' } } } } },
  'kafka topic partitions (default & busy topics)' => { 'kafka' => { 'defaultPartitions' => 6, 'topicPartitions' => { 'clickhouse_events_json' => 24 } } },
  'kafka broker config & cruiseControl (3 brokers)' => {
    'kafka' => {
      'brokers' => { 'replicas' => 3 },
      'config' => { 'log.retention.ms' => 604800000 },
      'cruiseControl' => { 'enabled' => true, 'autoRebalance' => true }
    }
  },
  'clickhouse resources, storage, settings & deltaKernel' => {
    'clickhouse' => {
      'deltaKernelEnabled' => true,
      'resources' => { 'limits' => { 'memory' => '64Gi' } },
      'storage' => { 'size' => '500Gi' },
      'settings' => { 'backgroundPoolSize' => 16, 'textLogLevel' => 'error' }
    }
  },
  'clickhouse & keeper image tags' => {
    'images' => {
      'clickhouse' => { 'tag' => '26.9.6', 'digest' => '' },
      'keeper' => { 'tag' => '26.9.6', 'digest' => '' }
    }
  },
  'keeper HA 3 replicas' => { 'keeper' => { 'replicas' => 3 } },
  'postgres maxConnections' => { 'postgres' => { 'maxConnections' => 2000 } },
  'mutable migration Job jobAnnotations & Deployment metadata' => {
    'deploymentAnnotations' => { 'reloader.stakater.com/auto' => 'true' },
    'revisionHistoryLimit' => 5,
    'migration' => {
      'jobAnnotations' => { 'example.com/team' => 'platform' }
    }
  },
  'rustfs lifecycle change (decoupled standalone Job)' => {
    'rustfs' => {
      'lifecycle' => { 'expirationDays' => { 'replay' => 30 } }
    }
  }
}
replay_lc_docs = nil
unchanged_results = parallel_map(unchanged_cases.to_a) do |(label, values)|
  [label, render(values)]
end
unchanged_results.each do |label, rendered|
  replay_lc_docs = rendered if label.start_with?('rustfs lifecycle')
  h = migration_info(rendered)
  raise "#{label} unexpectedly changed migration Job hash (would restart all app Pods)" unless h == baseline
end

# Changing rustfs.lifecycle or retryNonce must produce a new standalone rustfs-lifecycle Job hash without touching migration Job hash.
base_lc_job = docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
base_lc_hash = base_lc_job.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash')
default_lc_json = JSON.parse(base_lc_job.dig('spec', 'template', 'spec', 'containers', 0, 'env').find { |e| e['name'] == 'RUSTFS_LIFECYCLE_JSON' }.fetch('value'))
raise "default rustfs-lifecycle missing dataWarehouseExtractExpirationDays=8: #{default_lc_json}" unless default_lc_json['dataWarehouseExtractExpirationDays'] == 8
new_lc_hash = replay_lc_docs
              .find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
              .dig('metadata', 'annotations', 'posthog.com/lifecycle-hash')
raise 'rustfs.lifecycle change must produce a new standalone rustfs-lifecycle Job hash' if new_lc_hash == base_lc_hash
nonce_docs = render({ 'rustfs' => { 'lifecycle' => { 'retryNonce' => '2026-11-23-1' } } })
raise 'rustfs.lifecycle.retryNonce must change rustfs-lifecycle Job hash without touching migration Job hash' unless migration_info(nonce_docs) == baseline &&
  nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash') != base_lc_hash
dw_ext_lc_docs = render({ 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => 14 } } })
dw_ext_nil_docs = render({ 'rustfs' => { 'lifecycle' => { 'dataWarehouseExtractExpirationDays' => nil } } })
dw_ext_null_parent_docs = render({ 'rustfs' => { 'lifecycle' => nil } })
raise 'dataWarehouseExtractExpirationDays change or nil unset must roll rustfs-lifecycle hash without touching migration Job hash' unless migration_info(dw_ext_lc_docs) == baseline &&
  migration_info(dw_ext_nil_docs) == baseline &&
  dw_ext_lc_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash') != base_lc_hash &&
  dw_ext_nil_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash') != base_lc_hash &&
  dw_ext_null_parent_docs.any? { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }

# These changes MUST produce a new migration Job hash:
changed_cases = {
  'posthog image tag' => { 'image' => { 'tag' => 'next-sha', 'digest' => '' } },
  'clickhouse shards 1 -> 2' => { 'clickhouse' => { 'shards' => 2 } },
  'clickhouse replicas 1 -> 2' => { 'clickhouse' => { 'replicas' => 2 } },
  'clickhouse 2x2 syncReplicatedSchema false' => { 'clickhouse' => { 'shards' => 2, 'replicas' => 2, 'syncReplicatedSchema' => false } },
  'clickhouse syncReplicatedSchema false' => { 'clickhouse' => { 'syncReplicatedSchema' => false } },
  'migration retryNonce' => { 'migration' => { 'retryNonce' => '2026-11-22-1' } },
  'warehouse env change' => { 'warehouse' => { 'env' => { 'DATA_WAREHOUSE_REDIS_HOST' => 'warehouse-redis' } } },
  'migration env & secretEnv' => { 'migration' => { 'env' => { 'MIGRATE_MAX_RETRIES' => '5' }, 'secretEnv' => { 'EXTRA_SECRET' => 'extra-key' } } },
  'migration immutable resources' => { 'migration' => { 'resources' => { 'requests' => { 'cpu' => '1', 'memory' => '4Gi' }, 'limits' => { 'memory' => '8Gi' } } } },
  'migration immutable podAnnotations' => { 'migration' => { 'podAnnotations' => { 'sidecar.istio.io/inject' => 'false' } } },
  'migration immutable backoffLimit' => { 'migration' => { 'backoffLimit' => 5 } },
  'personhog_updates partitions override' => { 'kafka' => { 'topicPartitions' => { 'personhog_updates' => 4 } } }
}
multi_sync_false = nil
changed_results = parallel_map(changed_cases.to_a) do |(label, values)|
  [label, values, render(values)]
end
changed_results.each do |label, values, rendered|
  sync = values.dig('clickhouse', 'syncReplicatedSchema')
  sync = true if sync.nil?
  h = migration_info(rendered, sync_schema: sync)
  multi_sync_false = h if label == 'clickhouse 2x2 syncReplicatedSchema false'
  raise "#{label} did not trigger a new migration Job hash" if h == baseline
end

# Toggling syncReplicatedSchema on multi-node ClickHouse must also produce distinct migration Job hashes.
multi_docs = render({ 'clickhouse' => { 'shards' => 2, 'replicas' => 2 } })
multi_sync_true = migration_info(multi_docs, sync_schema: true)
raise 'multi-node syncReplicatedSchema toggle did not change migration Job hash' if multi_sync_true == multi_sync_false

# Every Deployment except bundled data services (postgres-db, redis, valkey, etcd, temporal, rustfs-storage) and default-Recreate workloads (personhog-leader) must use RollingUpdate.
recreate_services = %w[postgres-db redis valkey etcd rustfs-storage temporal personhog-leader]
docs.select { |o| o['kind'] == 'Deployment' }.each do |dep|
  comp = dep.dig('spec', 'template', 'metadata', 'labels', 'app.kubernetes.io/component')
  expected_strategy = recreate_services.include?(comp) ? 'Recreate' : 'RollingUpdate'
  actual = dep.dig('spec', 'strategy', 'type')
  raise "#{comp} expected strategy #{expected_strategy}, got #{actual}" unless actual == expected_strategy
end

# Migration routing keys can be overridden via migration.env/secretEnv, active Job omits TTL, and migration.env reaches bootstrap initContainers without overwriting extraEnv.
ov_ch_docs = render({ 'migration' => { 'env' => { 'CLICKHOUSE_MIGRATIONS_HOST' => 'alternate' }, 'secretEnv' => { 'DATABASE_URL' => 'DIRECT_DB_URL' }, 'ttlSecondsAfterFinished' => 3600 } })
ov_mig_job = ov_ch_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
ov_mig_ch_env = ov_mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-clickhouse' }.fetch('env')
ov_mig_bc_env = ov_mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-behavioral-cohorts' }.fetch('env')
ov_mig_pa_env = ov_mig_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-persons-async' }.fetch('env')
raise 'migration.env.CLICKHOUSE_MIGRATIONS_HOST override not applied' unless ov_mig_ch_env.include?({ 'name' => 'CLICKHOUSE_MIGRATIONS_HOST', 'value' => 'alternate' })
raise 'migration.secretEnv.DATABASE_URL override not applied on migrate-behavioral-cohorts' unless ov_mig_bc_env.include?({ 'name' => 'DATABASE_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'DIRECT_DB_URL' } } })
%w[DATABASE_URL PERSONS_DB_READER_URL PERSONS_DB_WRITER_URL].each do |k|
  raise "migration.secretEnv.DATABASE_URL override not propagated to #{k} on migrate-persons-async" unless ov_mig_pa_env.include?({ 'name' => k, 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'DIRECT_DB_URL' } } })
end
ext_pg_mig_docs = render({
  'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.internal', 'existingSecret' => 'pg-sec' } },
  'migration' => { 'secretEnv' => { 'DATABASE_URL' => 'DIRECT_PG_URL' } }
})
ext_pg_pa_env = ext_pg_mig_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                               .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-persons-async' }.fetch('env')
%w[DATABASE_URL PERSONS_DB_READER_URL PERSONS_DB_WRITER_URL].each do |k|
  raise "external postgres existingSecret override failed on migrate-persons-async #{k}: #{ext_pg_pa_env.select { |e| e['name'] == k }}" unless ext_pg_pa_env.include?({ 'name' => k, 'valueFrom' => { 'secretKeyRef' => { 'name' => 'pg-sec', 'key' => 'DIRECT_PG_URL' } } })
end
literal_db_mig_docs = render({
  'migration' => {
    'env' => { 'DATABASE_URL' => 'postgres://direct:5432/posthog' },
    'secretEnv' => { 'PERSONS_DB_WRITER_URL' => 'DIRECT_WRITER_URL' }
  }
})
lit_pa_env = literal_db_mig_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-persons-async' }.fetch('env')
raise 'literal migration.env.DATABASE_URL must propagate to PERSONS_DB_READER_URL while respecting explicit PERSONS_DB_WRITER_URL' unless lit_pa_env.include?({ 'name' => 'PERSONS_DB_READER_URL', 'value' => 'postgres://direct:5432/posthog' }) &&
  lit_pa_env.include?({ 'name' => 'PERSONS_DB_WRITER_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'DIRECT_WRITER_URL' } } })
ext_pg_secretless_mig_docs = render({
  'postgres' => { 'enabled' => false, 'external' => { 'host' => 'pg.secretless.internal' } },
  'migration' => {
    'env' => { 'DATABASE_URL' => 'postgres://ext:5432/posthog' },
    'secretEnv' => { 'PERSONS_DB_WRITER_URL' => 'EXT_WRITER_KEY' }
  }
})
ext_pg_secretless_pa_env = ext_pg_secretless_mig_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                                                     .dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'migrate-persons-async' }.fetch('env')
raise 'secretless external PG migration.env.DATABASE_URL must propagate to PERSONS_DB_READER_URL while respecting explicit PERSONS_DB_WRITER_URL' unless ext_pg_secretless_pa_env.include?({ 'name' => 'PERSONS_DB_READER_URL', 'value' => 'postgres://ext:5432/posthog' }) &&
  ext_pg_secretless_pa_env.include?({ 'name' => 'PERSONS_DB_WRITER_URL', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'EXT_WRITER_KEY' } } })
raise 'active migration Job must omit ttlSecondsAfterFinished' if docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.fetch('spec').key?('ttlSecondsAfterFinished') || ov_mig_job.fetch('spec').key?('ttlSecondsAfterFinished')

mig_env_docs = render({
  'migration' => {
    'env' => { 'SSL_CERT_FILE' => '/etc/ssl/corp/ca.crt', 'PGSSLROOTCERT' => '/etc/ssl/corp/ca.crt', 'PERSONHOG_PARTITIONS' => '999', 'RUSTFS_LIFECYCLE_JSON' => '{}', 'RUSTFS_SKIP_LIFECYCLE' => 'false' },
    'secretEnv' => { 'EXTRA_BOOTSTRAP_SECRET' => 'custom-key' }
  },
  'rustfs' => { 'lifecycle' => { 'abortIncompleteMultipartUploadDays' => 14, 'expirationDays' => { 'replay' => 30 } } }
})
mig_inits = mig_env_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers')
%w[wait-for-kafka personhog-etcd-init rustfs-init clickhouse-operator-ready clickhouse-init wait-for-postgres migrate-cyclotron migrate-behavioral-cohorts postgres-patches].each do |step|
  env = mig_inits.find { |c| c['name'] == step }.fetch('env')
  raise "#{step} missing forwarded migration.env SSL_CERT_FILE" unless env.include?({ 'name' => 'SSL_CERT_FILE', 'value' => '/etc/ssl/corp/ca.crt' })
  raise "#{step} missing forwarded migration.secretEnv" unless env.include?({ 'name' => 'EXTRA_BOOTSTRAP_SECRET', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'custom-key' } } })
end
etcd_init_env = mig_inits.find { |c| c['name'] == 'personhog-etcd-init' }.fetch('env')
raise 'migration.env must not overwrite chart-managed extraEnv PERSONHOG_PARTITIONS' unless etcd_init_env.include?({ 'name' => 'PERSONHOG_PARTITIONS', 'value' => '1' })
rustfs_init_env = mig_inits.find { |c| c['name'] == 'rustfs-init' }.fetch('env')
raise 'migration rustfs-init must set RUSTFS_SKIP_LIFECYCLE=true and blank RUSTFS_LIFECYCLE_JSON' unless rustfs_init_env.include?({ 'name' => 'RUSTFS_SKIP_LIFECYCLE', 'value' => 'true' }) &&
  rustfs_init_env.include?({ 'name' => 'RUSTFS_LIFECYCLE_JSON', 'value' => '' })
lc_job_env = mig_env_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }
                         .dig('spec', 'template', 'spec', 'containers', 0, 'env')
lc_entry = lc_job_env.find { |e| e['name'] == 'RUSTFS_LIFECYCLE_JSON' }
raise 'rustfs-lifecycle Job missing chart-managed RUSTFS_LIFECYCLE_JSON' unless lc_entry && JSON.parse(lc_entry['value'])['abortIncompleteMultipartUploadDays'] == 14 && JSON.parse(lc_entry['value']).dig('expirationDays', 'replay') == 30

# Empty rustfs.lifecycle {} must still protect RUSTFS_LIFECYCLE_JSON on both migration rustfs-init and standalone rustfs-lifecycle Job.
empty_lc_docs = render({
  'rustfs' => { 'lifecycle' => { 'abortIncompleteMultipartUploadDays' => nil, 'expirationDays' => {} } },
  'migration' => { 'env' => { 'RUSTFS_LIFECYCLE_JSON' => '{"tampered":true}' } }
})
empty_mig_rf_env = empty_lc_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'rustfs-init' }.fetch('env')
raise 'migration rustfs-init must protect RUSTFS_LIFECYCLE_JSON from tampering' if empty_mig_rf_env.find { |e| e['name'] == 'RUSTFS_LIFECYCLE_JSON' }['value'].include?('tampered')
empty_lc_env = empty_lc_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('spec', 'template', 'spec', 'containers', 0, 'env')
raise 'standalone rustfs-lifecycle Job must ignore migration.env tampering' if empty_lc_env.find { |e| e['name'] == 'RUSTFS_LIFECYCLE_JSON' }['value'].include?('tampered')

# Verify shared resource_status.py mount, wait-for-kafka, wait-for-operator, wait-for-prior-migration, wait-for-migration, clickhouse bootstrap, and rustfs lifecycle reconciliation.
cymbal_inits = multi_docs.find { |o| o['kind'] == 'Deployment' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'cymbal' }.dig('spec', 'template', 'spec', 'initContainers')
raise 'cymbal should not carry removed cymbal-resolution-ready inline Python waiter' if cymbal_inits.any? { |c| c['name'] == 'cymbal-resolution-ready' }
ch_op_ready = multi_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'clickhouse-operator-ready' }
raise 'clickhouse-operator-ready should not mount CLICKHOUSE_APP_PASSWORD' if Array(ch_op_ready['env']).any? { |e| e['name'] == 'CLICKHOUSE_APP_PASSWORD' }
raise 'clickhouse-operator-ready must mount shared server--resource_status.py' unless Array(ch_op_ready['volumeMounts']).any? { |m| m['subPath'] == 'server--resource_status.py' && m['mountPath'] == '/opt/posthog/resource_status.py' }
assets = multi_docs.find { |o| o['kind'] == 'ConfigMap' }.fetch('data')
raise 'assets ConfigMap missing postgres-patch--001-event-definition-default.sql repair SQL' unless assets.fetch('postgres-patch--001-event-definition-default.sql').include?("ALTER COLUMN enforcement_mode SET DEFAULT 'allow'")
fixture = {
  'resource_status' => assets.fetch('server--resource_status.py'),
  'wait_prior' => assets.fetch('server--wait-for-prior-migration.py'),
  'wait_mig' => assets.fetch('server--wait-for-migration.py'),
  'wait_ch' => assets.fetch('clickhouse--wait-for-operator.py'),
  'wait_kafka' => assets.fetch('kafka--wait-for-kafka.py'),
  'topics_txt' => assets.fetch('kafka--topics.txt'),
  'ch_bootstrap' => assets.fetch('clickhouse--bootstrap.py'),
  'ch_migrate' => assets.fetch('clickhouse--migrate.py'),
  'rustfs_init' => assets.fetch('rustfs--init-buckets.py'),
  'personhog_etcd_init' => assets.fetch('personhog--etcd-init.py'),
  'reconcile_schedules' => assets.fetch('temporal--reconcile-schedules.py'),
  'topology' => JSON.parse(assets.fetch('clickhouse--topology.json')),
  'cluster' => multi_docs.find { |o| o['kind'] == 'ClickHouseCluster' },
  'topic_names' => multi_docs.select { |o| o['kind'] == 'KafkaTopic' }.map { |o| o.dig('metadata', 'name') }
}
raise 'missing cdp-ses-webhooks KafkaTopic CR' unless fixture['topic_names'].include?('cdp-ses-webhooks')
ts_default_job = docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
ts_default_env = ts_default_job && ts_default_job.dig('spec', 'template', 'spec', 'containers', 0, 'env')
raise 'default render missing standalone temporal-schedules Job' unless ts_default_job &&
  ts_default_job.dig('spec', 'template', 'spec', 'serviceAccountName') == 'test-default' &&
  ts_default_env.include?({ 'name' => 'TEMPORAL_SCHEDULES_MODE', 'value' => 'self-hosted' }) &&
  ts_default_env.include?({ 'name' => 'TEMPORAL_SEARCH_ATTRIBUTES_STRICT', 'value' => 'true' })
ts_nonce_docs = render({ 'temporal' => { 'schedules' => { 'retryNonce' => 'r2' } } })
ts_nonce_job = ts_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
raise 'temporal.schedules.retryNonce must rotate temporal-schedules hash without changing migration Job hash' unless ts_nonce_job.dig('metadata', 'name') != ts_default_job.dig('metadata', 'name') &&
  ts_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'name') == docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'name')
ts_int_nonce_docs = render({ 'temporal' => { 'schedules' => { 'retryNonce' => 2 } } })
ts_int_nonce_job = ts_int_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
raise 'integer temporal.schedules.retryNonce must pass schema validation and rotate temporal-schedules hash without changing migration Job hash' unless ts_int_nonce_job.dig('metadata', 'name') != ts_default_job.dig('metadata', 'name') &&
  ts_int_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'name') == docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'name')
ts_zero_nonce_docs = render({ 'temporal' => { 'schedules' => { 'retryNonce' => 0 } } })
ts_zero_nonce_job = ts_zero_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
raise 'temporal.schedules.retryNonce=0 must not collide with unset/empty retryNonce hash' unless ts_zero_nonce_job.dig('metadata', 'name') != ts_default_job.dig('metadata', 'name')
mig_zero_nonce_docs = render({ 'migration' => { 'retryNonce' => 0 } })
raise 'migration.retryNonce=0 must not collide with unset/empty retryNonce hash' unless migration_info(mig_zero_nonce_docs) != baseline
lc_zero_nonce_docs = render({ 'rustfs' => { 'lifecycle' => { 'retryNonce' => 0 } } })
raise 'rustfs.lifecycle.retryNonce=0 must not collide with unset/empty retryNonce hash' unless lc_zero_nonce_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'rustfs-lifecycle' }.dig('metadata', 'annotations', 'posthog.com/lifecycle-hash') != base_lc_hash
ts_disabled_docs = render({ 'temporal' => { 'schedules' => { 'mode' => 'disabled' } } })
raise 'temporal.schedules.mode=disabled must omit temporal-schedules Job' if ts_disabled_docs.any? { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
ts_null_docs = render({ 'temporal' => { 'schedules' => nil } })
raise 'temporal.schedules: null must render cleanly' unless ts_null_docs.any? { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
ts_wh_docs = render({ 'warehouse' => { 'env' => { 'AWS_REGION' => 'ap-south-1' } } })
raise 'warehouse.env must not change temporal-schedules Job hash' unless ts_wh_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('metadata', 'name') == ts_default_job.dig('metadata', 'name')
ts_ext_docs = render({ 'temporal' => { 'enabled' => false, 'external' => { 'host' => 'temporal.ext' } } })
ts_ext_env = ts_ext_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec', 'containers', 0, 'env')
raise 'external temporal must set TEMPORAL_SEARCH_ATTRIBUTES_STRICT=false' unless ts_ext_env.include?({ 'name' => 'TEMPORAL_SEARCH_ATTRIBUTES_STRICT', 'value' => 'false' })
ts_byo_base = {
  'postgres' => { 'enabled' => false, 'external' => { 'host' => '127.0.0.1' } },
  'serviceAccount' => { 'annotations' => { 'eks.amazonaws.com/role-arn' => 'arn:aws:iam::123456789012:role/posthog-app' } },
  'migration' => {
    'env' => { 'CUSTOM_MIG_ENV' => 'from-mig', 'TEMPORAL_SCHEDULES_MODE' => 'disabled' },
    'secretEnv' => { 'CUSTOM_MIG_SEC' => 'MIG_SEC_KEY', 'FEATURE_SESSION_REPLAY' => 'EVIL_SECRET' },
    'envFrom' => [{ 'secretRef' => { 'name' => 'pg-envfrom' } }],
    'extraInitContainers' => [{ 'name' => 'cloudsql-proxy', 'image' => 'proxy:1', 'restartPolicy' => 'Always' }],
    'extraVolumes' => [{ 'name' => 'corp-ca', 'emptyDir' => {} }],
    'extraVolumeMounts' => [{ 'name' => 'corp-ca', 'mountPath' => '/etc/ssl/corp' }]
  }
}
ts_byo_docs = render(ts_byo_base)
ts_byo_job = ts_byo_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }
ts_byo_pod = ts_byo_job.dig('spec', 'template', 'spec')
ts_byo_env = ts_byo_pod.dig('containers', 0, 'env')
ts_default_sa = ts_byo_docs.find { |o| o['kind'] == 'ServiceAccount' && o.dig('metadata', 'name') == 'test-default' }
ts_mig_sa = ts_byo_docs.find { |o| o['kind'] == 'ServiceAccount' && o.dig('metadata', 'name') == 'test-migration' }
raise 'temporal-schedules must use unannotated test-default SA when only serviceAccount.annotations is set while inheriting migration config and protecting control envs' unless ts_byo_pod['serviceAccountName'] == 'test-default' &&
  !ts_default_sa.dig('metadata', 'annotations') &&
  ts_mig_sa.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == 'arn:aws:iam::123456789012:role/posthog-app' &&
  ts_byo_pod['initContainers'].map { |c| c['name'] } == %w[cloudsql-proxy wait-for-postgres] &&
  ts_byo_pod.dig('containers', 0, 'envFrom') == [{ 'secretRef' => { 'name' => 'pg-envfrom' } }] &&
  ts_byo_pod['volumes'].any? { |v| v['name'] == 'corp-ca' } &&
  ts_byo_pod.dig('containers', 0, 'volumeMounts').any? { |m| m['name'] == 'corp-ca' } &&
  ts_byo_env.include?({ 'name' => 'CUSTOM_MIG_ENV', 'value' => 'from-mig' }) &&
  ts_byo_env.include?({ 'name' => 'CUSTOM_MIG_SEC', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'MIG_SEC_KEY' } } }) &&
  ts_byo_env.include?({ 'name' => 'TEMPORAL_SCHEDULES_MODE', 'value' => 'self-hosted' }) &&
  ts_byo_env.include?({ 'name' => 'FEATURE_SESSION_REPLAY', 'value' => 'true' })
ts_null_ov_docs = render_layers(ts_byo_base.merge('migration' => ts_byo_base['migration'].merge('serviceAccountName' => 'mig-custom-sa')), {
  'temporal' => {
    'schedules' => {
      'serviceAccountName' => 'ts-custom-sa',
      'env' => { 'TEMPORAL_SEARCH_ATTRIBUTES_STRICT' => 'false' },
      'secretEnv' => { 'CUSTOM_TS_SEC' => 'TS_SEC_KEY' },
      'envFrom' => nil,
      'extraInitContainers' => nil,
      'extraVolumes' => nil,
      'extraVolumeMounts' => nil
    }
  }
})
ts_null_ov_pod = ts_null_ov_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec')
ts_null_ov_env = ts_null_ov_pod.dig('containers', 0, 'env')
raise 'temporal.schedules null overlay keys must preserve migration inheritance while serviceAccountName overrides and protected envs stay protected' unless ts_null_ov_pod['serviceAccountName'] == 'ts-custom-sa' &&
  render(ts_byo_base.merge('migration' => ts_byo_base['migration'].merge('serviceAccountName' => 'mig-custom-sa'))).find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec', 'serviceAccountName') == 'mig-custom-sa' &&
  ts_null_ov_pod['initContainers'].map { |c| c['name'] } == %w[cloudsql-proxy wait-for-postgres] &&
  ts_null_ov_pod.dig('containers', 0, 'envFrom') == [{ 'secretRef' => { 'name' => 'pg-envfrom' } }] &&
  ts_null_ov_pod['volumes'].any? { |v| v['name'] == 'corp-ca' } &&
  ts_null_ov_pod.dig('containers', 0, 'volumeMounts').any? { |m| m['name'] == 'corp-ca' } &&
  ts_null_ov_env.include?({ 'name' => 'CUSTOM_MIG_ENV', 'value' => 'from-mig' }) &&
  ts_null_ov_env.include?({ 'name' => 'CUSTOM_MIG_SEC', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'MIG_SEC_KEY' } } }) &&
  ts_null_ov_env.include?({ 'name' => 'CUSTOM_TS_SEC', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'TS_SEC_KEY' } } }) &&
  ts_null_ov_env.include?({ 'name' => 'TEMPORAL_SEARCH_ATTRIBUTES_STRICT', 'value' => 'true' })
ts_empty_ov_docs = render_layers(ts_byo_base, {
  'temporal' => {
    'schedules' => {
      'envFrom' => [],
      'extraInitContainers' => [],
      'extraVolumes' => [],
      'extraVolumeMounts' => []
    }
  }
})
ts_empty_ov_pod = ts_empty_ov_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec')
raise 'explicit empty arrays on temporal.schedules must clear migration inheritance' unless ts_empty_ov_pod['initContainers'].map { |c| c['name'] } == %w[wait-for-postgres] &&
  ts_empty_ov_pod.dig('containers', 0, 'envFrom').nil? &&
  ts_empty_ov_pod['volumes'].map { |v| v['name'] } == %w[assets] &&
  ts_empty_ov_pod.dig('containers', 0, 'volumeMounts').map { |m| m['name'] } == %w[assets]
ts_cross_null_docs = render_layers({
  'migration' => {
    'env' => { 'CUSTOM_MIG_ENV' => 'from-mig', 'SAME_K' => 'mig-val' },
    'secretEnv' => { 'CUSTOM_MIG_SEC' => 'MIG_SEC_KEY', 'SWITCH_K' => 'MIG_SWITCH_KEY', 'DEBUG' => 'DBG_SEC_KEY' }
  }
}, {
  'temporal' => {
    'schedules' => {
      'env' => { 'CUSTOM_MIG_SEC' => nil, 'SAME_K' => 'ts-val', 'SWITCH_K' => nil, 'DEBUG' => nil },
      'secretEnv' => { 'CUSTOM_MIG_ENV' => nil, 'SAME_K' => nil, 'SWITCH_K' => 'TS_SWITCH_KEY' }
    }
  }
})
ts_cross_null_env = ts_cross_null_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'temporal-schedules' }.dig('spec', 'template', 'spec', 'containers', 0, 'env')
raise "temporal.schedules cross-map null override mismatch: #{ts_cross_null_env}" if ts_cross_null_env.any? { |e| %w[CUSTOM_MIG_SEC CUSTOM_MIG_ENV DEBUG].include?(e['name']) } ||
  !ts_cross_null_env.include?({ 'name' => 'SAME_K', 'value' => 'ts-val' }) ||
  !ts_cross_null_env.include?({ 'name' => 'SWITCH_K', 'valueFrom' => { 'secretKeyRef' => { 'name' => 'test-runtime', 'key' => 'TS_SWITCH_KEY' } } })
out, status = Open3.capture2e('python3', File.join(__dir__, 'bootstrap_scripts.py'), stdin_data: fixture.to_json)
raise out unless status.success?

# Auto-discovery (0-patch, multi-patch 001/002/010 sorting, invalid filename, migration hash rolling, ClickHouse decoupling) & POSIX sh runner behavior.
base_mig_hash = docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'annotations', 'posthog.com/migration-hash')
base_ch_checksum = docs.find { |o| o['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets')

Dir.mktmpdir do |td|
  tmp_chart = File.join(td, 'posthog')
  FileUtils.cp_r(PosthogTestHelper::CHART, tmp_chart)
  patch_dir = File.join(tmp_chart, 'modules', 'postgres', 'patches')

  p10 = File.join(patch_dir, '010-tenth.sql')
  p02 = File.join(patch_dir, '002-second.sql')
  File.write(p10, "SELECT 10;\n")
  File.write(p02, "SELECT 2;\n")

  multi_patch_docs = render({}, chart: tmp_chart)
  mp_cm = multi_patch_docs.find { |o| o['kind'] == 'ConfigMap' }.fetch('data')
  mp_patch_keys = mp_cm.keys.select { |k| k.start_with?('postgres-patch--') }
  expected_keys = %w[
    postgres-patch--001-event-definition-default.sql
    postgres-patch--002-second.sql
    postgres-patch--010-tenth.sql
  ]
  raise "multi-patch ConfigMap keys mismatch: #{mp_patch_keys}" unless mp_patch_keys == expected_keys

  mp_job = multi_patch_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
  mp_pp = mp_job.dig('spec', 'template', 'spec', 'initContainers').find { |c| c['name'] == 'postgres-patches' }
  mp_mount_paths = mp_pp.fetch('volumeMounts').map { |m| m['mountPath'] }.select { |p| p.start_with?('/opt/posthog/patches/') }
  expected_mount_paths = %w[
    /opt/posthog/patches/001-event-definition-default.sql
    /opt/posthog/patches/002-second.sql
    /opt/posthog/patches/010-tenth.sql
  ]
  raise "multi-patch mount order mismatch: #{mp_mount_paths}" unless mp_mount_paths == expected_mount_paths
  mp_hash = mp_job.dig('metadata', 'annotations', 'posthog.com/migration-hash')
  mp_ch_checksum = multi_patch_docs.find { |o| o['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets')
  raise 'adding postgres patch must roll migration hash without changing ClickHouse assets checksum' if mp_hash == base_mig_hash || mp_ch_checksum != base_ch_checksum

  File.write(p02, "SELECT 22;\n")
  edited_patch_docs = render({}, chart: tmp_chart)
  edited_hash = edited_patch_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }.dig('metadata', 'annotations', 'posthog.com/migration-hash')
  edited_ch_checksum = edited_patch_docs.find { |o| o['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets')
  raise 'editing postgres patch body must roll migration hash without changing ClickHouse assets checksum' if edited_hash == mp_hash || edited_ch_checksum != base_ch_checksum

  bad_patch = File.join(patch_dir, 'Bad_Patch.sql')
  File.write(bad_patch, "SELECT 1;\n")
  render({}, chart: tmp_chart, error: 'must match NNN-name.sql')
  FileUtils.rm_f(bad_patch)

  Dir.glob(File.join(patch_dir, '*.sql')).each { |f| File.delete(f) }
  zero_docs = render({}, chart: tmp_chart)
  zero_job = zero_docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
  zero_inits = zero_job.dig('spec', 'template', 'spec', 'initContainers')
  raise '0-patch dir must omit postgres-patches initContainer' if zero_inits.any? { |c| c['name'] == 'postgres-patches' }
  zero_cm = zero_docs.find { |o| o['kind'] == 'ConfigMap' }.fetch('data')
  raise '0-patch dir must emit zero postgres-patch-- ConfigMap keys' if zero_cm.keys.any? { |k| k.start_with?('postgres-patch--') }
  zero_hash = zero_job.dig('metadata', 'annotations', 'posthog.com/migration-hash')
  zero_ch_checksum = zero_docs.find { |o| o['kind'] == 'ClickHouseCluster' }.dig('spec', 'annotations', 'checksum/posthog-assets')
  raise 'removing all postgres patches must roll migration hash without changing ClickHouse assets checksum' if zero_hash == base_mig_hash || zero_ch_checksum != base_ch_checksum

  # Execute the rendered postgres-patches POSIX sh -ec script against mock dirs and stub psql.
  runner_script = docs.find { |o| o['kind'] == 'Job' && o.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
                      .dig('spec', 'template', 'spec', 'initContainers')
                      .find { |c| c['name'] == 'postgres-patches' }
                      .fetch('args').first
  mock_bin = File.join(td, 'bin')
  mock_patches = File.join(td, 'mock-patches')
  empty_patches = File.join(td, 'empty-patches')
  FileUtils.mkdir_p([mock_bin, mock_patches, empty_patches])
  stub_psql = File.join(mock_bin, 'psql')
  File.write(stub_psql, <<~'SH')
    #!/bin/sh
    printf "LC_COLLATE=%s|LC_ALL=%s|ARGS=%s\n" "${LC_COLLATE:-}" "${LC_ALL-unset}" "$*" >> "$STUB_LOG"
    if [ -n "${FAIL_ON:-}" ]; then
      for a in "$@"; do
        if [ "$a" = "--file=$FAIL_ON" ]; then
          exit 2
        fi
      done
    fi
    exit 0
  SH
  File.chmod(0o755, stub_psql)
  ['010-tenth.sql', '002-second.sql', '001-first.sql', 'README.md'].each { |f| File.write(File.join(mock_patches, f), "-- #{f}\n") }

  test_path = "#{mock_bin}:#{ENV.fetch('PATH')}"
  ok_log = File.join(td, 'ok.log')
  ok_script = runner_script.gsub('/opt/posthog/patches', mock_patches)
  _out, err, st = Open3.capture3({ 'PATH' => test_path, 'DATABASE_URL' => 'postgres://u:p@h/db', 'LC_ALL' => 'en_US.UTF-8', 'STUB_LOG' => ok_log }, 'sh', '-ec', ok_script)
  raise "postgres-patches script failed on sorted patches: #{err}" unless st.success?
  calls = File.readlines(ok_log, chomp: true)
  expected_calls = %w[001-first.sql 002-second.sql 010-tenth.sql].map do |f|
    "LC_COLLATE=C|LC_ALL=unset|ARGS=--no-psqlrc --dbname postgres://u:p@h/db --set=ON_ERROR_STOP=1 --file=#{File.join(mock_patches, f)}"
  end
  raise "postgres-patches runtime order/locale/flags mismatch: #{calls}" unless calls == expected_calls

  empty_script = runner_script.gsub('/opt/posthog/patches', empty_patches)
  _out, err, st = Open3.capture3({ 'PATH' => test_path, 'DATABASE_URL' => 'postgres://u:p@h/db', 'STUB_LOG' => File.join(td, 'empty.log') }, 'sh', '-ec', empty_script)
  raise "postgres-patches must fail non-zero when patch dir is empty (err=#{err})" if st.success? || !err.include?('Expected at least one PostgreSQL patch')

  _out, err, st = Open3.capture3({ 'PATH' => test_path, 'DATABASE_URL' => '', 'STUB_LOG' => File.join(td, 'blank_db.log') }, 'sh', '-ec', ok_script)
  raise "postgres-patches must fail non-zero when DATABASE_URL is empty (err=#{err})" if st.success? || !err.include?('DATABASE_URL must be set and non-empty')

  fail_log = File.join(td, 'fail.log')
  _out, _err, st = Open3.capture3({ 'PATH' => test_path, 'DATABASE_URL' => 'postgres://u:p@h/db', 'STUB_LOG' => fail_log, 'FAIL_ON' => File.join(mock_patches, '002-second.sql') }, 'sh', '-ec', ok_script)
  fail_calls = File.readlines(fail_log, chomp: true)
  raise "postgres-patches must abort immediately on failing patch: status=#{st.exitstatus} calls=#{fail_calls}" if st.exitstatus != 2 || fail_calls.size != 2 || fail_calls.any? { |l| l.include?('010-tenth.sql') }
end

puts 'Migration decoupling, rolling-upgrade retention, and readiness waiters passed'
