# Verify ClickHouse credential isolation, least-privilege tokens, and deterministic GitOps rendering.
require_relative 'test_helper'
include PosthogTestHelper

gitops_values = {
  'auth' => { 'existingSecret' => 'runtime' },
  'clickhouse' => { 'existingStateSecret' => 'ch-state' },
  'warehouse' => {
    'existingSecret' => 'warehouse',
    'env' => {
      'WAREHOUSE_CLICKHOUSE_S3_ENDPOINT' => 'https://s3.example.test/',
      'AWS_REGION' => 'us-east-1',
      'AWS_ACCESS_KEY_ID' => 'fixture'
    },
    'secretEnv' => {
      'AWS_SECRET_ACCESS_KEY' => 's3-key',
      'DJANGO_ONLY' => 'private-key',
      'CLICKHOUSE_APP_PASSWORD' => 'not-the-db-password'
    }
  }
}

out1 = render_raw(gitops_values)
out2 = render_raw(gitops_values)
abort 'GitOps render with external Secrets must be 100% deterministic' unless out1 == out2

docs = YAML.load_stream(out1).compact
abort 'GitOps mode must not generate Secret manifests' if docs.any? { |d| d['kind'] == 'Secret' }

cluster = docs.find { |obj| obj['kind'] == 'ClickHouseCluster' }
abort 'ClickHouseCluster did not bind existingStateSecret' unless cluster.dig('spec', 'externalSecret', 'name') == 'ch-state' &&
  cluster.dig('spec', 'settings', 'defaultUserPassword', 'secret', 'name') == 'ch-state'

server = cluster.fetch('spec').fetch('containerTemplate')
if Array(server['envFrom']).any? { |source| %w[warehouse runtime ch-state].include?(source.dig('secretRef', 'name')) }
  abort 'ClickHouse must not receive whole runtime, warehouse, or state Secrets'
end

env = server.fetch('env')
refs = env.filter_map { |e| e.dig('valueFrom', 'secretKeyRef') }
allowed_runtime_keys = YAML.safe_load_file(File.join(CHART, 'modules/clickhouse/secrets.yaml')).keys
runtime_keys = refs.select { |r| r['name'] == 'runtime' }.map { |r| r.fetch('key') }
abort 'ClickHouse received another service’s runtime credential' unless (runtime_keys - allowed_runtime_keys).empty?

warehouse_keys = refs.select { |r| r['name'] == 'warehouse' }.map { |r| r.fetch('key') }
abort 'ClickHouse must only receive the requested warehouse S3 credential' unless warehouse_keys == ['s3-key']

passwords = env.select { |e| e['name'] == 'CLICKHOUSE_APP_PASSWORD' }
abort 'warehouse override replaced the runtime database password' unless passwords.map { |e| e.dig('valueFrom', 'secretKeyRef') } == [
  { 'name' => 'runtime', 'key' => 'CLICKHOUSE_APP_PASSWORD' }
]

# Verify no NetworkPolicy resources or Kafka networkPolicyPeers are rendered.
abort 'Chart must not render NetworkPolicy resources' if docs.any? { |d| d['kind'] == 'NetworkPolicy' }
kafka = docs.find { |d| d['kind'] == 'Kafka' }
if kafka.dig('spec', 'kafka', 'listeners').any? { |l| l.key?('networkPolicyPeers') }
  abort 'Kafka listeners must not configure networkPolicyPeers when NetworkPolicy is removed'
end

assets = docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == 'test-assets' }.fetch('data')
ls_cfg = YAML.safe_load(assets.fetch('livestream.yaml'))
abort 'livestream.yaml must read GeoIP from /share/GeoLite2-City.mmdb' unless ls_cfg.dig('mmdb', 'path') == '/share/GeoLite2-City.mmdb'

%w[plugins recording-api].each do |svc|
  svc_env = container_env(find_dep(docs, svc))
  abort "#{svc} missing CLICKHOUSE_USER=app" unless svc_env.include?({ 'name' => 'CLICKHOUSE_USER', 'value' => 'app' })
  abort "#{svc} missing CLICKHOUSE_PASSWORD secretKeyRef" unless svc_env.include?({
    'name' => 'CLICKHOUSE_PASSWORD',
    'valueFrom' => { 'secretKeyRef' => { 'name' => 'runtime', 'key' => 'CLICKHOUSE_APP_PASSWORD' } }
  })
end
%w[ingestion-analytics-processor ingestion-ai].each do |svc|
  if container_env(find_dep(docs, svc)).any? { |e| e['name'] == 'CLICKHOUSE_PASSWORD' }
    abort "#{svc} must not mount unused CLICKHOUSE_PASSWORD"
  end
end

# Verify rustfs.accessKey defaults to non-default 'posthog' and no unused assets volumes are declared.
abort 'Rendered manifests must not use default rustfsadmin access key' if out1.include?('rustfsadmin')
abort 'rustfs-storage missing RUSTFS_ACCESS_KEY=posthog' unless container_env(find_dep(docs, 'rustfs-storage')).include?({ 'name' => 'RUSTFS_ACCESS_KEY', 'value' => 'posthog' })

custom_rustfs = render(gitops_values.merge('rustfs' => { 'accessKey' => 'custom-s3-user' }))
abort 'rustfs.accessKey override not applied on rustfs-storage' unless container_env(find_dep(custom_rustfs, 'rustfs-storage')).include?({ 'name' => 'RUSTFS_ACCESS_KEY', 'value' => 'custom-s3-user' })
custom_web_env = container_env(find_dep(custom_rustfs, 'web'))
abort 'rustfs.accessKey override not expanded on web' unless custom_web_env.include?({ 'name' => 'OBJECT_STORAGE_ACCESS_KEY_ID', 'value' => 'custom-s3-user' }) &&
  custom_web_env.include?({ 'name' => 'DATAWAREHOUSE_LOCAL_ACCESS_KEY', 'value' => 'custom-s3-user' })
custom_init_env = custom_rustfs.find { |d| d['kind'] == 'Job' }
                               .dig('spec', 'template', 'spec', 'initContainers')
                               .find { |c| c['name'] == 'rustfs-init' }.fetch('env')
abort 'rustfs.accessKey override not expanded on rustfs-init' unless custom_init_env.include?({ 'name' => 'OBJECT_STORAGE_ACCESS_KEY_ID', 'value' => 'custom-s3-user' })

# Verify no application container mounts a Kubernetes API token and no Deployment declares an unmounted assets volume.
docs.select { |d| d['kind'] == 'Deployment' }.each do |dep|
  pod = dep.dig('spec', 'template', 'spec')
  abort "#{dep.dig('metadata', 'name')} must disable automountServiceAccountToken" unless pod['automountServiceAccountToken'] == false
  vols = Array(pod['volumes']).map { |v| v['name'] }
  mounted = (Array(pod['initContainers']) + pod.fetch('containers')).flat_map { |c| Array(c['volumeMounts']).map { |m| m['name'] } }
  if vols.include?('assets') && !mounted.include?('assets')
    abort "#{dep.dig('metadata', 'name')} declares unused assets ConfigMap volume"
  end
  pod.fetch('containers').each do |c|
    if Array(c['volumeMounts']).any? { |m| m['name'].include?('api') }
      abort "App container #{c['name']} must not mount a Kubernetes API token"
    end
  end
end

puts 'Credentials, token isolation, and deterministic GitOps rendering passed'
