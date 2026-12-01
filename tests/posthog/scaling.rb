# Verify Kafka (Strimzi 1.3.1) and ClickHouse/Keeper (Operator 0.0.7) scaling,
# auto-memory tuning, XML validity & config precedence, sizing examples, and validations.
require_relative 'test_helper'
include PosthogTestHelper

def default_release
  'scale'
end

def fast_secrets?
  true
end

# 1. All bundled sizing overlays render cleanly (in parallel) with valid XML, precedence, and expected Operator topologies.
overlay_specs = {
  'examples/values.small.yaml' => { ch_shards: 1, ch_replicas: 1, keeper: 1, brokers: 1, cc: false, mark_cache: '536870912', max_mem: '2576980378' },
  'examples/values.medium.yaml' => { ch_shards: 2, ch_replicas: 2, keeper: 3, brokers: 3, cc: true, mark_cache: '2147483648', max_mem: '10307921510' },
  'examples/values.large.yaml' => { ch_shards: 3, ch_replicas: 2, keeper: 3, brokers: 5, cc: true, mark_cache: '8589934592', max_mem: '41231686042' }
}
expected_topics = File.readlines(File.expand_path('../../charts/posthog/modules/kafka/topics.txt', __dir__), chomp: true)
                      .map(&:strip)
                      .reject { |line| line.empty? || line.start_with?('#') }
overlay_docs = parallel_map(overlay_specs.keys, threads: 3) { |ov| [ov, render(files: [ov])] }.to_h
overlay_specs.each do |overlay, expect|
  docs = overlay_docs.fetch(overlay)
  ch = docs.find { |d| d['kind'] == 'ClickHouseCluster' }
  kp = docs.find { |d| d['kind'] == 'KeeperCluster' }
  kf = docs.find { |d| d['kind'] == 'Kafka' }
  broker_pool = docs.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
  topics = docs.select { |d| d['kind'] == 'KafkaTopic' }
  rebal = docs.find { |d| d['kind'] == 'KafkaRebalance' }

  raise "#{overlay}: ClickHouse shards/replicas mismatch" unless ch.dig('spec', 'shards') == expect[:ch_shards] && ch.dig('spec', 'replicas') == expect[:ch_replicas]
  raise "#{overlay}: Keeper replicas mismatch" unless kp.dig('spec', 'replicas') == expect[:keeper]
  raise "#{overlay}: Kafka broker replicas mismatch" unless broker_pool.dig('spec', 'replicas') == expect[:brokers]
  topic_names = topics.map { |d| d.dig('spec', 'topicName') }
  raise "#{overlay}: KafkaTopic CRs mismatch against modules/kafka/topics.txt" unless topic_names.sort == expected_topics.sort
  missing_topics = %w[cdp_intake_dlq cdp_intake_transactional_email cdp_intake_workflow_webhook] - topic_names
  raise "#{overlay}: missing CDP intake KafkaTopic CRs: #{missing_topics}" unless missing_topics.empty?
  pl_env = container_env(find_dep(docs, 'plugins'))
  raise "#{overlay}: plugins must set CDP_DLQ_ENABLED=true and UV_THREADPOOL_SIZE=128" unless env_value(pl_env, 'CDP_DLQ_ENABLED') == 'true' && env_value(pl_env, 'UV_THREADPOOL_SIZE') == '128'
  raise "#{overlay}: Cruise Control expectation mismatch" unless !kf.dig('spec', 'cruiseControl').nil? == expect[:cc]
  raise "#{overlay}: KafkaRebalance template mismatch" unless !rebal.nil? == expect[:cc]

  # Chart XML mounts must sort strictly before Operator 99-extra-*.yaml and never mount root /etc/clickhouse-server.
  ch.dig('spec', 'podTemplate', 'volumes').select { |v| %w[posthog-server-config posthog-users-config].include?(v['name']) }.each do |v|
    v.dig('configMap', 'items').each do |item|
      raise "#{overlay}: #{item['path']} does not sort before 99-extra-*.yaml" unless item['path'] < '99-'
    end
  end
  mounts = ch.dig('spec', 'containerTemplate', 'volumeMounts')
  raise "#{overlay}: functions mount must not overlap /etc/clickhouse-server root" if mounts.any? { |m| m['mountPath'] == '/etc/clickhouse-server' }

  if overlay != 'examples/values.small.yaml'
    %w[caddy-proxy web capture feature-flags personhog-router].each do |wk|
      tsc = find_dep(docs, wk).dig('spec', 'template', 'spec', 'topologySpreadConstraints')
      raise "#{overlay} #{wk} missing zone topologySpreadConstraints with auto labelSelector: #{tsc}" unless tsc&.dig(0, 'topologyKey') == 'topology.kubernetes.io/zone' &&
        tsc.dig(0, 'labelSelector', 'matchLabels', 'app.kubernetes.io/component') == wk
    end
  end

  # Validate ClickHouse XML well-formedness, no <engine>+<ttl> conflict, readonly inheritance, and non-scientific integers.
  cm = docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
  cm.select { |k, _| k.end_with?('.xml') }.each { |_, v| REXML::Document.new(v) }
  cluster_doc = REXML::Document.new(cm['clickhouse--cluster.xml'])
  sharded_aliases = %w[posthog posthog_migrations posthog_writable events]
  single_shard_aliases = %w[posthog_single_shard ai_events aux ops sessions logs metrics]
  (sharded_aliases + single_shard_aliases + ['posthog_primary_replica']).each do |alias_name|
    el = REXML::XPath.first(cluster_doc, "//remote_servers/#{alias_name}")
    raise "#{overlay}: missing ClickHouse cluster alias #{alias_name}" unless el
    shards = REXML::XPath.match(el, './shard')
    expected_shards = (sharded_aliases.include?(alias_name) || alias_name == 'posthog_primary_replica') ? expect[:ch_shards] : 1
    expected_replicas = alias_name == 'posthog_primary_replica' ? 1 : expect[:ch_replicas]
    raise "#{overlay}: #{alias_name} expected #{expected_shards} shard(s), got #{shards.size}" unless shards.size == expected_shards
    shards.each do |shard_el|
      replicas = REXML::XPath.match(shard_el, './replica')
      raise "#{overlay}: #{alias_name} expected #{expected_replicas} replica(s) per shard, got #{replicas.size}" unless replicas.size == expected_replicas
    end
  end
  mark = xml_text(cm['clickhouse--server.xml'], '//mark_cache_size')
  max_mem = xml_text(cm['clickhouse--users.xml'], '//profiles/default/max_memory_usage')
  raise "#{overlay}: scientific notation in XML (#{mark}, #{max_mem})" if mark.include?('e') || max_mem.include?('e')
  raise "#{overlay}: expected mark_cache_size=#{expect[:mark_cache]}, got #{mark}" unless mark == expect[:mark_cache]
  raise "#{overlay}: expected max_memory_usage=#{expect[:max_mem]}, got #{max_mem}" unless max_mem == expect[:max_mem]
  raise "#{overlay}: text_log must not default to trace" if xml_text(cm['clickhouse--server.xml'], '//text_log/level') == 'trace'

  # opentelemetry_span_log MUST place TTL inside <engine>, never as sibling <ttl> (causes ClickHouse startup crash).
  server_doc = REXML::Document.new(cm['clickhouse--server.xml'])
  raise "#{overlay}: opentelemetry_span_log must not have sibling <ttl>" if REXML::XPath.first(server_doc, '//opentelemetry_span_log/ttl')
  raise "#{overlay}: opentelemetry_span_log must embed TTL inside <engine>" unless xml_text(cm['clickhouse--server.xml'], '//opentelemetry_span_log/engine').include?('TTL finish_date + INTERVAL')
  raise "#{overlay}: readonly profile must inherit default memory guardrails" unless xml_text(cm['clickhouse--users.xml'], '//profiles/readonly/profile') == 'default'
  raise "#{overlay}: users.xml missing ClickHouse 26.9 compatibility settings" unless xml_text(cm['clickhouse--users.xml'], '//profiles/default/compatibility') == '26.9' &&
    xml_text(cm['clickhouse--users.xml'], '//profiles/default/load_marks_asynchronously') == '0' &&
    xml_text(cm['clickhouse--users.xml'], '//profiles/default/network_compression_method') == 'LZ4' &&
    xml_text(cm['clickhouse--users.xml'], '//profiles/default/s3_allow_server_credentials_in_user_queries') == '1'
  raise "#{overlay}: users.xml must omit obsolete allow_experimental_window_functions" if cm['clickhouse--users.xml'].include?('allow_experimental_window_functions')
  raise "#{overlay}: users.xml must omit number_of_mutations_to_throw=1 override" if cm['clickhouse--users.xml'].include?('number_of_mutations_to_throw')
  raise "#{overlay}: server.xml missing <kafka> 10 MiB message limits" unless xml_text(cm['clickhouse--server.xml'], '//kafka/fetch_message_max_bytes') == '10485760' &&
    xml_text(cm['clickhouse--server.xml'], '//kafka/message_max_bytes') == '10485760'
  named_collections = REXML::XPath.match(cluster_doc, '//named_collections/*')
  raise "#{overlay}: cluster.xml named_collections count mismatch (#{named_collections.size})" unless named_collections.size == 9
  named_collections.each do |nc|
    unless nc.elements['kafka/fetch_message_max_bytes']&.text == '10485760' &&
           nc.elements['kafka/message_max_bytes']&.text == '10485760'
      raise "#{overlay}: cluster.xml named collection #{nc.name} missing 10 MiB <kafka> limits"
    end
  end
  raise "#{overlay}: server.xml missing allow_dimensions_outside_sorting_key=1" unless xml_text(cm['clickhouse--server.xml'], '//merge_tree/allow_dimensions_outside_sorting_key') == '1'
  raise "#{overlay}: user_defined_function.xml missing JSONCleanPostHogEventForExport" unless cm['clickhouse--user_defined_function.xml'].include?('<name>JSONCleanPostHogEventForExport</name>')

  if expect[:cc]
    cc_cfg = kf.dig('spec', 'cruiseControl', 'config')
    kf_cfg = kf.dig('spec', 'kafka', 'config')
    %w[hard.goals default.goals anomaly.detection.goals].each do |goal_key|
      raise "#{overlay}: Cruise Control missing #{goal_key} without rack.topologyKey" unless cc_cfg.key?(goal_key)
      raise "#{overlay}: Cruise Control #{goal_key} must omit RackAwareGoal when rack.topologyKey is unset" if cc_cfg[goal_key].to_s.include?('RackAwareGoal')
    end
    default_goals = cc_cfg['default.goals'].split(',').map(&:strip)
    hard_goals = cc_cfg['hard.goals'].split(',').map(&:strip)
    anomaly_goals = cc_cfg['anomaly.detection.goals'].split(',').map(&:strip)
    raise "#{overlay}: hard.goals must be a subset of default.goals" unless (hard_goals - default_goals).empty?
    raise "#{overlay}: anomaly.detection.goals must be a subset of default.goals" unless (anomaly_goals - default_goals).empty?
    raise "#{overlay}: Kafka missing cruise.control.metrics.topic.replication.factor" unless kf_cfg['cruise.control.metrics.topic.replication.factor'] == 3
  end
  if overlay == 'examples/values.large.yaml'
    raise "#{overlay}: ClickHouse PDB should honor explicit minAvailable" unless ch.dig('spec', 'podDisruptionBudget') == { 'minAvailable' => 1 }
  else
    raise "#{overlay}: ClickHouse PDB should omit empty {} to use Operator defaults" if ch.fetch('spec').key?('podDisruptionBudget')
  end
  raise "#{overlay}: Keeper PDB should omit empty {} to use Operator quorum defaults" if kp.fetch('spec').key?('podDisruptionBudget')
end

# 2. Verify rack topologyKey restores Strimzi default goals and sets spec.kafka.rack.
racked = render({
  'kafka' => {
    'brokers' => { 'replicas' => 3 },
    'replicationFactor' => 3,
    'minInSyncReplicas' => 2,
    'rack' => { 'topologyKey' => 'topology.kubernetes.io/zone' },
    'cruiseControl' => { 'enabled' => true, 'autoRebalance' => true }
  }
})
racked_kf = racked.find { |d| d['kind'] == 'Kafka' }
raise 'kafka.rack.topologyKey not propagated' unless racked_kf.dig('spec', 'kafka', 'rack', 'topologyKey') == 'topology.kubernetes.io/zone'
%w[hard.goals default.goals anomaly.detection.goals].each do |goal_key|
  raise "#{goal_key} should not override Strimzi RackAware defaults when rack is set" if racked_kf.dig('spec', 'cruiseControl', 'config').key?(goal_key)
end

# 3. Verify small/medium/large KafkaTopic overrides, personhog_updates default=1, topicConfigs, log.segment defaults, etcd-defrag, and JBOD/scheduling.
small = overlay_docs.fetch('examples/values.small.yaml')
medium = overlay_docs.fetch('examples/values.medium.yaml')
large = overlay_docs.fetch('examples/values.large.yaml')
events_topic = large.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'clickhouse_events_json' }
logs_ch_topic = large.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'clickhouse_logs' }
replay_topic = large.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'session_recording_snapshot_item_events' }
dlq_topic = large.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'events_dead_letter_queue' }
ph_topic = large.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'personhog_updates' }
raise 'clickhouse_events_json should have 24 partitions, RF=3' unless events_topic.dig('spec', 'partitions') == 24 && events_topic.dig('spec', 'replicas') == 3
raise 'large clickhouse_logs should have 12 partitions' unless logs_ch_topic.dig('spec', 'partitions') == 12
raise 'large replay topic should cap retention at 24h' unless replay_topic.dig('spec', 'config', 'retention.ms') == 86_400_000
raise 'large DLQ topic should retain 14d' unless dlq_topic.dig('spec', 'config', 'retention.ms') == 1_209_600_000
raise 'personhog_updates must stay at 1 partition unless explicitly overridden' unless ph_topic.dig('spec', 'partitions') == 1
raise 'small Kafka log.retention.bytes/log.segment.bytes must fit within 20Gi PVC' unless small.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.retention.bytes') == 67_108_864 &&
  small.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.segment.bytes') == 67_108_864
raise 'medium Kafka log.retention.bytes/log.segment.bytes must stay below Cruise Control 80% disk threshold' unless medium.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.retention.bytes') == 134_217_728 &&
  medium.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.segment.bytes') == 67_108_864
raise 'large Kafka log.retention.bytes must fit within 500Gi JBOD' unless large.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.retention.bytes') == 1_073_741_824
raise 'Kafka default log.segment.bytes/log.roll.ms missing' unless large.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.segment.bytes') == 134_217_728 &&
  small.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'kafka', 'config', 'log.roll.ms') == 43_200_000
raise 'medium/large Cruise Control must declare explicit brokerCapacity.cpu for burstable brokers' unless medium.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'cruiseControl', 'brokerCapacity', 'cpu') == '2' &&
  large.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'cruiseControl', 'brokerCapacity', 'cpu') == '4'
raise 'medium and large overlays must enable etcd-defrag CronJob' unless medium.any? { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'scale-etcd-defrag' } &&
  large.any? { |d| d['kind'] == 'CronJob' && d.dig('metadata', 'name') == 'scale-etcd-defrag' }
raise 'medium ClickHouse maxBytesToMergeAtMaxSpaceInPool must be 16GiB' unless xml_text(medium.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//merge_tree/max_bytes_to_merge_at_max_space_in_pool') == '17179869184'
raise 'large ClickHouse maxBytesToMergeAtMaxSpaceInPool must be 32GiB' unless xml_text(large.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'clickhouse--server.xml'), '//merge_tree/max_bytes_to_merge_at_max_space_in_pool') == '34359738368'
raise 'large Temporal defaultNamespaceRetention must be 168h' unless large.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-temporal' }.dig('spec', 'template', 'spec', 'containers', 0, 'env').include?({ 'name' => 'DEFAULT_NAMESPACE_RETENTION', 'value' => '168h' })
broker_pool = large.find { |d| d['kind'] == 'KafkaNodePool' && d.dig('metadata', 'name') == 'kafka-broker' }
raise 'large broker pool missing JBOD volume id=1' unless broker_pool.dig('spec', 'storage', 'volumes').map { |v| v['id'] } == [0, 1]
raise 'large broker pool missing jvmOptions' unless broker_pool.dig('spec', 'jvmOptions', '-Xmx') == '4g'
raise 'large overlay should not enforce unschedulable custom workload.pool taints by default' if Array(broker_pool.dig('spec', 'template', 'pod', 'tolerations')).any? { |t| t['key'] == 'workload.pool' }

# 4. Verify ClickHouse memory edge cases: 128Gi cap, requests fallback (Burstable QoS), scientific notation, explicit 0, decimal CPU (.5).
big_ch = render({ 'clickhouse' => { 'resources' => { 'requests' => { 'cpu' => '.5' }, 'limits' => { 'memory' => '128Gi' } }, 'settings' => { 'extraConfig' => { 'custom_flag' => 1 }, 'extraUsersConfig' => { 'profiles' => { 'default' => { 'max_execution_time' => 300 } } } } } })
cm_big = big_ch.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
raise 'mark_cache_size must cap at 10GiB' unless xml_text(cm_big['clickhouse--server.xml'], '//mark_cache_size') == '10737418240'
ch_cr = big_ch.find { |d| d['kind'] == 'ClickHouseCluster' }
raise 'extraConfig pass-through missing' unless ch_cr.dig('spec', 'settings', 'extraConfig', 'custom_flag') == 1
raise 'extraUsersConfig pass-through missing' unless ch_cr.dig('spec', 'settings', 'extraUsersConfig', 'profiles', 'default', 'max_execution_time') == 300

burstable = render({ 'clickhouse' => { 'resources' => { 'requests' => { 'memory' => '16e9' }, 'limits' => { 'memory' => nil } } } })
cm_burst = burstable.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
raise 'Burstable QoS must fall back to requests.memory' unless xml_text(cm_burst['clickhouse--users.xml'], '//profiles/default/max_memory_usage') == '9600000000'

explicit_zero = render({ 'clickhouse' => { 'settings' => { 'maxMemoryUsage' => 0, 'maxBytesBeforeExternalGroupBy' => 0 } } })
cm_zero = explicit_zero.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
raise 'explicit maxMemoryUsage=0 must be honored' unless xml_text(cm_zero['clickhouse--users.xml'], '//profiles/default/max_memory_usage') == '0'
raise 'explicit maxBytesBeforeExternalGroupBy=0 should omit external group by tag' if cm_zero['clickhouse--users.xml'].include?('max_bytes_before_external_group_by')

# 4b. Verify resource-aware PostgreSQL/Redis/Valkey tuning, /dev/shm mount, and Temporal production dynamicconfig.
default_docs = render
pg_dep = default_docs.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-postgres-db' }
pg_values_tag = YAML.safe_load_file(File.expand_path('../../charts/posthog/values.yaml', __dir__))
                    .dig('images', 'postgres', 'tag').to_s
pg_major = pg_values_tag[/\A(\d+)(?:[.-]|\z)/, 1]
raise "unexpected images.postgres.tag: #{pg_values_tag.inspect}" unless pg_major
pg_env = pg_dep.dig('spec', 'template', 'spec', 'containers', 0, 'env')
raise "postgres-db must inherit image default PGDATA (found explicit override: #{pg_env.inspect})" if pg_env.any? { |e| e['name'] == 'PGDATA' }
pg_args = pg_dep.dig('spec', 'template', 'spec', 'containers', 0, 'args')
pg_vols = pg_dep.dig('spec', 'template', 'spec', 'volumes')
pg_mounts = pg_dep.dig('spec', 'template', 'spec', 'containers', 0, 'volumeMounts')
raise "postgres default args mismatch: #{pg_args}" unless pg_args == [
  'postgres',
  '-c', 'checkpoint_completion_target=0.9',
  '-c', 'effective_cache_size=1536MB',
  '-c', 'idle_in_transaction_session_timeout=60000',
  '-c', 'max_connections=1000',
  '-c', 'random_page_cost=1.1',
  '-c', 'shared_buffers=512MB'
]
raise 'postgres missing /dev/shm memory emptyDir' unless pg_vols.include?({ 'name' => 'dshm', 'emptyDir' => { 'medium' => 'Memory', 'sizeLimit' => '512Mi' } }) &&
  pg_mounts.include?({ 'name' => 'dshm', 'mountPath' => '/dev/shm' })

large_pg = large.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-postgres-db' }
large_pg_args = large_pg.dig('spec', 'template', 'spec', 'containers', 0, 'args')
large_pg_shm = large_pg.dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }
raise "large postgres args mismatch: #{large_pg_args}" unless large_pg_args == [
  'postgres',
  '-c', 'checkpoint_completion_target=0.9',
  '-c', 'effective_cache_size=12288MB',
  '-c', 'idle_in_transaction_session_timeout=60000',
  '-c', 'max_connections=2000',
  '-c', 'random_page_cost=1.1',
  '-c', 'shared_buffers=4096MB'
]
raise 'large postgres /dev/shm should scale to 4096Mi' unless large_pg_shm.dig('emptyDir', 'sizeLimit') == '4096Mi'

custom_pg = render({ 'postgres' => { 'config' => { 'shared_buffers' => '768MB', 'work_mem' => '16MB', 'statement_timeout' => 1_800_000, 'random_page_cost' => 1.5 }, 'shmSizeLimit' => '1Gi' } })
custom_pg_dep = custom_pg.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-postgres-db' }
custom_pg_args = custom_pg_dep.dig('spec', 'template', 'spec', 'containers', 0, 'args')
raise "postgres.config override mismatch: #{custom_pg_args}" unless custom_pg_args.include?('shared_buffers=768MB') &&
  custom_pg_args.include?('work_mem=16MB') &&
  custom_pg_args.include?('statement_timeout=1800000') &&
  custom_pg_args.include?('random_page_cost=1.5')
raise 'postgres.shmSizeLimit override not applied' unless custom_pg_dep.dig('spec', 'template', 'spec', 'volumes').find { |v| v['name'] == 'dshm' }.dig('emptyDir', 'sizeLimit') == '1Gi'

redis_args = default_docs.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-redis' }
                         .dig('spec', 'template', 'spec', 'containers', 0, 'args')
valkey_args = default_docs.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-valkey' }
                          .dig('spec', 'template', 'spec', 'containers', 0, 'args')
raise "redis missing volatile-lru and --maxmemory 1228mb: #{redis_args}" unless redis_args.last(4) == %w[--maxmemory-policy volatile-lru --maxmemory 1228mb]
raise "valkey missing --save '' --appendonly no and --maxmemory 768mb: #{valkey_args}" unless valkey_args.include?('--save') && valkey_args.include?('') &&
  valkey_args.include?('--appendonly') && valkey_args.include?('no') &&
  valkey_args.last(2) == %w[--maxmemory 768mb]

scaled_cache = render({
  'redis' => { 'maxmemoryPolicy' => 'noeviction' },
  'workloads' => {
    'redis' => { 'resources' => { 'limits' => { 'memory' => '4Gi' } } },
    'valkey' => { 'resources' => { 'limits' => { 'memory' => '2Gi' } } }
  }
})
raise 'redis maxmemoryPolicy override & --maxmemory 2457mb failed' unless scaled_cache.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-redis' }.dig('spec', 'template', 'spec', 'containers', 0, 'args').last(4) == %w[--maxmemory-policy noeviction --maxmemory 2457mb]
raise 'valkey --maxmemory did not scale to 1536mb' unless scaled_cache.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == 'scale-valkey' }.dig('spec', 'template', 'spec', 'containers', 0, 'args').last(2) == %w[--maxmemory 1536mb]

temporal_cfg = YAML.safe_load(default_docs.find { |d| d['kind'] == 'ConfigMap' }.dig('data', 'temporal.yaml'))
raise 'Temporal forceSearchAttributesCacheRefreshOnRead must be false for production' unless temporal_cfg.dig('system.forceSearchAttributesCacheRefreshOnRead', 0, 'value') == false

# 5. Verify chart-level validation rejections (in parallel) and relaxed operational configs.
cleared_ch_kf = render({
  'clickhouse' => { 'resources' => { 'requests' => { 'memory' => '16Gi' }, 'limits' => nil } },
  'kafka' => {
    'topicConfig' => { 'preallocate' => true, 'delete.retention.ms' => 86_400_000 },
    'topicConfigs' => { 'clickhouse_events_json' => { 'preallocate' => false, 'delete.retention.ms' => 0 } }
  }
})
raise 'clickhouse limits: null failed to clear default 8Gi limit' unless cleared_ch_kf.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'resources') == { 'requests' => { 'cpu' => '1', 'memory' => '16Gi' } }
ev_cfg = cleared_ch_kf.find { |d| d['kind'] == 'KafkaTopic' && d.dig('spec', 'topicName') == 'clickhouse_events_json' }.dig('spec', 'config')
raise "kafka.topicConfigs dropped falsy overrides: #{ev_cfg}" unless ev_cfg['preallocate'] == false && ev_cfg['delete.retention.ms'] == 0

# Relaxed guardrails: RF==minISR warns in NOTES instead of failing; cruiseControl.autoRebalance=true with enabled=false renders cleanly; root anchors allowed; uppercase siteUrl normalized; personhog-leader allows explicit strategy override.
rf_eq_notes = render_notes({ 'kafka' => { 'brokers' => { 'replicas' => 2 }, 'replicationFactor' => 2, 'minInSyncReplicas' => 2 } })
raise 'RF==minISR must emit availability warning in NOTES.txt' unless rf_eq_notes.include?('minInSyncReplicas equals kafka.replicationFactor')
cc_off_docs = render({
  '_anchors' => { 'common' => true },
  'siteUrl' => 'HTTPS://PostHog.Example.COM/',
  'kafka' => { 'cruiseControl' => { 'enabled' => false, 'autoRebalance' => true } },
  'caddy-proxy' => { 'trustedProxyCIDRs' => ['10.0.0.0/8', '192.0.2.0/24', 'fd00::/48', '::1/128'] },
  'workloads' => { 'personhog-leader' => { 'strategy' => { 'type' => 'RollingUpdate' } } }
})
raise 'cruiseControl.enabled=false with autoRebalance=true must omit KafkaRebalance' if cc_off_docs.any? { |d| d['kind'] == 'KafkaRebalance' }
raise 'uppercase trailing-slash siteUrl must normalize cleanly' unless env_value(container_env(find_dep(cc_off_docs, 'web')), 'SITE_URL') == 'https://posthog.example.com'
raise 'personhog-leader must allow explicit RollingUpdate override' unless find_dep(cc_off_docs, 'personhog-leader').dig('spec', 'strategy', 'type') == 'RollingUpdate'

# Relaxed guardrails: keeper even replicas, kafka.config overrides, single-broker Cruise Control, extra topicPartitions/images keys, numeric USE_LOCAL_SETUP='1', underscore dev siteUrl all render cleanly.
relaxed_docs = render({
  'siteUrl' => 'http://posthog_dev:8000',
  'keeper' => { 'replicas' => 2 },
  'images' => { 'custom-sidecar' => { 'repository' => 'ghcr.io/example/tool', 'tag' => '1.0.0' } },
  'warehouse' => { 'env' => { 'USE_LOCAL_SETUP' => '1' } },
  'kafka' => {
    'config' => { 'min.insync.replicas' => 1, 'default.replication.factor' => 1 },
    'cruiseControl' => { 'enabled' => true },
    'topicPartitions' => { 'nonexistent_topic' => 4 }
  }
})
raise 'relaxed keeper.replicas=2 failed' unless relaxed_docs.find { |d| d['kind'] == 'KeeperCluster' }.dig('spec', 'replicas') == 2
raise 'relaxed kafka.cruiseControl on 1 broker failed' unless relaxed_docs.find { |d| d['kind'] == 'Kafka' }.dig('spec', 'cruiseControl')
raise 'USE_LOCAL_SETUP=1 must normalize to true' unless env_value(container_env(find_dep(relaxed_docs, 'web')), 'USE_LOCAL_SETUP') == 'true'

assert_errors([
  { values: { 'kafka' => { 'replicationFactor' => 3 } }, error: 'kafka.replicationFactor cannot exceed kafka.brokers.replicas' },
  { values: { 'kafka' => { 'minInSyncReplicas' => 2 } }, error: 'kafka.minInSyncReplicas cannot exceed kafka.replicationFactor' },
  { values: { 'clickhouse' => { 'resources' => { 'limits' => { 'memory' => 'bogus-mem' } } } }, error: 'Unsupported ClickHouse memory quantity' },
  { values: { 'workloads' => { 'postgres-db' => { 'replicas' => 2 } } }, error: 'must be 1' },
  { values: { 'workloads' => { 'postgres-db' => { 'strategy' => { 'type' => 'RollingUpdate' } } } }, error: 'strategy.type must be Recreate' },
  { values: { 'siteUrl' => 'https://posthog.example.com/subpath' }, error: 'siteUrl is required' },
  { values: { 'siteUrl' => 'ftp://posthog.example.com' }, error: 'siteUrl is required' },
  { values: { 'django' => { 'proxyTrust' => { 'mode' => 'explicit', 'trustedIPs' => [] } } }, error: 'django.proxyTrust.mode=explicit requires trustedIPs' },
  { values: { 'rustfs' => { 'accessKey' => 'ab' } }, error: 'rustfs.accessKey must be at least 3 characters' },
  { values: {}, release: 'a' * 32, error: 'at most 31 characters' }
])

puts 'Kafka & ClickHouse scaling, XML precedence, Cruise Control, and validations passed'
