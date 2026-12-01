# Entrypoint for PostHog chart architecture, BYO, security, runtime, and regression tests.
# Pre-renders shared baseline manifests once, then runs the 5 domain suites concurrently.
require_relative 'test_helper'
require_relative 'architecture/core_byo'
require_relative 'architecture/networking_security'
require_relative 'architecture/hardening_runtime'
require_relative 'architecture/regressions'
require_relative 'architecture/regressions_recent'

include PosthogTestHelper

def default_release
  'arch'
end

def fast_secrets?
  true
end

baselines = parallel_map([
  -> { render({}, fast_secrets: false) },
  -> { render_notes({}, fast_secrets: false) },
  -> {
    render({
      'features' => {
        'sessionReplay' => { 'enabled' => false },
        'errorTracking' => { 'enabled' => false },
        'logsMetricsTraces' => { 'enabled' => false },
        'aiEvents' => { 'enabled' => false },
        'dataWarehouse' => { 'enabled' => false },
        'livestream' => { 'enabled' => false },
        'browserless' => { 'enabled' => false }
      },
      'metrics' => { 'serviceMonitor' => { 'enabled' => true } }
    })
  },
  -> {
    render({
      'workloads' => {
        'web' => {
          'nodeSelector' => { 'workload.pool' => 'web' },
          'tolerations' => [{ 'key' => 'web', 'operator' => 'Exists', 'effect' => 'NoSchedule' }],
          'topologySpreadConstraints' => [{ 'maxSkew' => 1, 'topologyKey' => 'topology.kubernetes.io/zone', 'whenUnsatisfiable' => 'ScheduleAnyway' }],
          'podAnnotations' => { 'custom.io/owner' => 'platform' },
          'securityContext' => { 'readOnlyRootFilesystem' => false },
          'autoscaling' => {
            'enabled' => true,
            'minReplicas' => 2,
            'maxReplicas' => 8,
            'targetCPUUtilizationPercentage' => 70,
            'targetMemoryUtilizationPercentage' => 80
          }
        },
        'capture' => {
          'nodeSelector' => {},
          'autoscaling' => { 'enabled' => true, 'minReplicas' => 1, 'maxReplicas' => 5 }
        }
      },
      'metrics' => {
        'serviceMonitor' => {
          'enabled' => true,
          'interval' => '15s',
          'scrapeTimeout' => '8s',
          'labels' => { 'release' => 'kube-prometheus' }
        }
      }
    })
  }
], threads: 4, &:call)

default_docs, default_notes, min_docs, ext_docs = baselines
default_cm = default_docs.find { |d| d['kind'] == 'ConfigMap' }.fetch('data')
default_srv_xml_str = default_cm.fetch('clickhouse--server.xml')
default_users_xml_str = default_cm.fetch('clickhouse--users.xml')
default_job = default_docs.find { |d| d['kind'] == 'Job' && d.dig('metadata', 'labels', 'app.kubernetes.io/component') == 'migration' }
ext_sms = ext_docs.select { |d| d['kind'] == 'ServiceMonitor' }

ctx = {
  default_docs: default_docs,
  default_notes: default_notes,
  default_cm: default_cm,
  caddyfile: default_cm.fetch('Caddyfile'),
  default_srv_xml_str: default_srv_xml_str,
  default_users_xml_str: default_users_xml_str,
  default_job: default_job,
  default_hash: default_job.dig('metadata', 'annotations', 'posthog.com/migration-hash'),
  ch_probe_cmd: default_docs.find { |d| d['kind'] == 'ClickHouseCluster' }.dig('spec', 'containerTemplate', 'readinessProbe', 'exec', 'command').join(' '),
  billing_grants: xml_texts(default_users_xml_str, '//users/billing/grants/query'),
  signals_grants: xml_texts(default_users_xml_str, '//users/signals/grants/query'),
  min_docs: min_docs,
  min_web_env: container_env(find_dep(min_docs, 'web')),
  ext_docs: ext_docs,
  ext_sms: ext_sms,
  ext_sm_names: ext_sms.map { |d| d.dig('metadata', 'name') },
  patched_rust_tls_images: {
    'capture' => { 'tag' => 'sha-patched', 'digest' => '' },
    'cymbal' => { 'tag' => 'sha-patched', 'digest' => '' },
    'feature-flags' => { 'tag' => 'sha-patched', 'digest' => '' },
    'hypercache-server' => { 'tag' => 'sha-patched', 'digest' => '' }
  }
}

suites = [
  ArchitectureCoreByo,
  ArchitectureNetworkingSecurity,
  ArchitectureHardeningRuntime,
  ArchitectureRegressions,
  ArchitectureRegressionsRecent
]
suites.each do |s|
  s.extend(PosthogTestHelper)
  s.define_singleton_method(:default_release) { 'arch' }
  s.define_singleton_method(:fast_secrets?) { true }
end

parallel_map(suites, threads: 5) { |suite| suite.run(ctx) }

puts 'PostHog chart architecture, BYO, security, and runtime behavioral tests passed'
