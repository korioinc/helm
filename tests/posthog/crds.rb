# Validate all 9 chart-emitted Custom Resources (ClickHouse, Strimzi, Gateway API, Prometheus Operator)
# against pinned upstream OpenAPI v3 CRDs and verify charts/posthog/values-{operator,strimzi}.yaml.
require 'digest'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative 'test_helper'

include PosthogTestHelper

ROOT = File.expand_path('../..', __dir__)
CLICKHOUSE_OP_REF = 'oci://ghcr.io/clickhouse/clickhouse-operator-helm'
CLICKHOUSE_OP_VER = '0.0.7'
CLICKHOUSE_OP_SHA256 = 'ea8a96beedfb19012964ca595d0648c198514e34cc9510ed71372679b08216eb'
STRIMZI_OP_REF = 'oci://quay.io/strimzi-helm/strimzi-kafka-operator'
STRIMZI_OP_VER = '1.3.1'
STRIMZI_OP_SHA256 = 'a244949a63447acc2630f00b89d3854f013cf84601654ae27b1c687cf1d70dfe'

PINNED_EXTERNAL_CRDS = [
  [
    'Gateway API v1.2.1 HTTPRoute',
    'https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.2.1/config/crd/standard/gateway.networking.k8s.io_httproutes.yaml',
    'db36230a2f54ca3f1733bebc9d303d4db16c958856bf2be941a2c6269b872014'
  ],
  [
    'Prometheus Operator v0.81.0 ServiceMonitor',
    'https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.81.0/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml',
    'aa2e63c7d0261ae49eab03c8c9a4b883a9cbf43ea3cc61e3aabf0487caf1cbe3'
  ],
  [
    'Prometheus Operator v0.81.0 PodMonitor',
    'https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.81.0/example/prometheus-operator-crd/monitoring.coreos.com_podmonitors.yaml',
    'cfa55fdba5f2de373de5aacf83277e000b3e0dd82ce9f0b61bb1cd51529bdd1a'
  ]
].freeze

MANAGED_CRD_GROUPS = %w[
  clickhouse.com/
  kafka.strimzi.io/
  gateway.networking.k8s.io/
  monitoring.coreos.com/
].freeze

EXPECTED_KINDS = %w[
  ClickHouseCluster
  KeeperCluster
  Kafka
  KafkaNodePool
  KafkaTopic
  KafkaRebalance
  HTTPRoute
  ServiceMonitor
  PodMonitor
].freeze

def run!(*cmd)
  out, err, status = Open3.capture3({ 'KUBECONFIG' => File::NULL }, *cmd)
  raise "Command failed (#{cmd.join(' ')}):\n#{err}\n#{out}" unless status.success?

  out
end

def run_with_retry!(*cmd, attempts: 3)
  last_err = nil
  attempts.times do |i|
    return run!(*cmd)
  rescue RuntimeError => e
    last_err = e
    break if i == attempts - 1

    sleep(2 * (i + 1))
  end
  raise last_err
end

def fetch_verified_crd(label, url, expected_sha256)
  body = run_with_retry!('curl', '-fsSL', '--connect-timeout', '10', '--max-time', '120', '--retry', '3', '--retry-delay', '2', url)
  actual = Digest::SHA256.hexdigest(body)
  raise "#{label} SHA-256 mismatch: expected #{expected_sha256}, got #{actual}" unless actual == expected_sha256

  body
end

def load_crds(yaml_streams)
  crds = {}
  yaml_streams.each do |content|
    YAML.load_stream(content).compact.each do |doc|
      next unless doc.is_a?(Hash) && doc['kind'] == 'CustomResourceDefinition'

      group = doc.dig('spec', 'group')
      kind = doc.dig('spec', 'names', 'kind')
      (doc.dig('spec', 'versions') || []).each do |ver|
        crds["#{group}/#{ver['name']}|#{kind}"] = ver.dig('schema', 'openAPIV3Schema')
      end
    end
  end
  crds
end

def compile_openapi_pattern(pattern)
  # Go RE2 / OpenAPI v3 anchors ^ and $ to start/end of string (not line boundaries like Ruby's default ^/$).
  out = +''
  escaped = false
  in_class = false
  class_start = false
  pattern.each_char do |ch|
    if escaped
      out << ch
      escaped = false
    elsif ch == '\\'
      out << ch
      escaped = true
    elsif in_class
      if ch == ']' && !class_start
        in_class = false
        class_start = false
      else
        class_start = class_start && ch == '^'
      end
      out << ch
    elsif ch == '['
      in_class = true
      class_start = true
      out << ch
    elsif ch == '^'
      out << '\\A'
    elsif ch == '$'
      out << '\\z'
    else
      out << ch
    end
  end
  Regexp.new(out)
end

def validate_numeric_bounds(val, schema, path, errs)
  if (min = schema['minimum'])
    if schema['exclusiveMinimum'] == true
      errs << "#{path}: #{val} <= exclusiveMinimum #{min}" if val <= min
    elsif val < min
      errs << "#{path}: #{val} < minimum #{min}"
    end
  end
  if schema['exclusiveMinimum'].is_a?(Numeric) && val <= schema['exclusiveMinimum']
    errs << "#{path}: #{val} <= exclusiveMinimum #{schema['exclusiveMinimum']}"
  end
  if (max = schema['maximum'])
    if schema['exclusiveMaximum'] == true
      errs << "#{path}: #{val} >= exclusiveMaximum #{max}" if val >= max
    elsif val > max
      errs << "#{path}: #{val} > maximum #{max}"
    end
  end
  if schema['exclusiveMaximum'].is_a?(Numeric) && val >= schema['exclusiveMaximum']
    errs << "#{path}: #{val} >= exclusiveMaximum #{schema['exclusiveMaximum']}"
  end
  if (mult = schema['multipleOf']).is_a?(Numeric) && mult > 0
    errs << "#{path}: #{val} is not a multipleOf #{mult}" unless (Rational(val.to_s) % Rational(mult.to_s)).zero?
  end
  case schema['format']
  when 'int32'
    errs << "#{path}: #{val} out of int32 range" unless val >= -2_147_483_648 && val <= 2_147_483_647
  when 'int64'
    errs << "#{path}: #{val} out of int64 range" unless val >= -9_223_372_036_854_775_808 && val <= 9_223_372_036_854_775_807
  end
end

def validate_schema(val, schema, path, errs)
  return unless schema.is_a?(Hash)
  return if val.nil? && schema['nullable']

  int_or_string = schema['x-kubernetes-int-or-string']
  if int_or_string && !(val.is_a?(Integer) || val.is_a?(String))
    errs << "#{path}: expected int-or-string, got #{val.class}"
    return
  end

  if (enum = schema['enum']) && !enum.include?(val)
    errs << "#{path}: value #{val.inspect} not in enum #{enum.inspect}"
  end

  if (all_of = schema['allOf']).is_a?(Array)
    all_of.each { |sub| validate_schema(val, sub, path, errs) }
  end
  if (any_of = schema['anyOf']).is_a?(Array) && !any_of.empty?
    matched = any_of.any? do |sub|
      sub_errs = []
      validate_schema(val, sub, path, sub_errs)
      sub_errs.empty?
    end
    errs << "#{path}: value #{val.inspect} did not match anyOf subschemas" unless matched
  end
  if (one_of = schema['oneOf']).is_a?(Array) && !one_of.empty?
    matches = one_of.count do |sub|
      sub_errs = []
      validate_schema(val, sub, path, sub_errs)
      sub_errs.empty?
    end
    errs << "#{path}: value #{val.inspect} matched #{matches} oneOf subschemas (expected 1)" unless matches == 1
  end
  if (not_schema = schema['not']).is_a?(Hash)
    sub_errs = []
    validate_schema(val, not_schema, path, sub_errs)
    errs << "#{path}: value #{val.inspect} matched forbidden 'not' schema" if sub_errs.empty?
  end

  return if int_or_string && schema['type'].nil?

  type = schema['type']
  if type == 'object' || (type.nil? && val.is_a?(Hash) && (schema.key?('properties') || schema.key?('required') || schema.key?('additionalProperties') || schema.key?('minProperties') || schema.key?('maxProperties') || schema.key?('dependencies')))
    unless val.is_a?(Hash)
      errs << "#{path}: expected object, got #{val.class}"
      return
    end
    errs << "#{path}: property count #{val.length} < minProperties #{schema['minProperties']}" if schema['minProperties'] && val.length < schema['minProperties']
    errs << "#{path}: property count #{val.length} > maxProperties #{schema['maxProperties']}" if schema['maxProperties'] && val.length > schema['maxProperties']
    props = schema['properties'] || {}
    addl = schema['additionalProperties']
    preserve = schema['x-kubernetes-preserve-unknown-fields']
    strict_unknown = (type == 'object' || addl == false)
    (schema['required'] || []).each do |req|
      errs << "#{path}: missing required key #{req}" unless val.key?(req)
    end
    if (deps = schema['dependencies']).is_a?(Hash)
      deps.each do |k, dep|
        next unless val.key?(k)
        if dep.is_a?(Array)
          dep.each { |req| errs << "#{path}: key #{k} requires #{req}" unless val.key?(req) }
        elsif dep.is_a?(Hash)
          validate_schema(val, dep, path, errs)
        end
      end
    end
    val.each do |k, v|
      if props.key?(k)
        validate_schema(v, props[k], "#{path}.#{k}", errs)
      elsif addl.is_a?(Hash)
        validate_schema(v, addl, "#{path}.#{k}", errs)
      elsif preserve || addl == true || !strict_unknown
        next
      else
        errs << "#{path}: unknown property #{k}"
      end
    end
    return
  end

  case type
  when 'array'
    unless val.is_a?(Array)
      errs << "#{path}: expected array, got #{val.class}"
      return
    end
    errs << "#{path}: length #{val.length} < minItems #{schema['minItems']}" if schema['minItems'] && val.length < schema['minItems']
    errs << "#{path}: length #{val.length} > maxItems #{schema['maxItems']}" if schema['maxItems'] && val.length > schema['maxItems']
    if (schema['uniqueItems'] || schema['x-kubernetes-list-type'] == 'set') && val.uniq.length != val.length
      errs << "#{path}: duplicate items in unique/set array"
    end
    if schema['x-kubernetes-list-type'] == 'map' && (map_keys = schema['x-kubernetes-list-map-keys']).is_a?(Array) && !map_keys.empty?
      seen = {}
      val.each_with_index do |item, i|
        next unless item.is_a?(Hash)
        key_tuple = map_keys.map { |mk| item[mk] }
        if seen.key?(key_tuple)
          errs << "#{path}[#{i}]: duplicate x-kubernetes-list-map-keys #{map_keys.inspect}=#{key_tuple.inspect}"
        else
          seen[key_tuple] = i
        end
      end
    end
    item_schema = schema['items']
    val.each_with_index { |item, i| validate_schema(item, item_schema, "#{path}[#{i}]", errs) } if item_schema
  when 'string'
    if !val.is_a?(String)
      errs << "#{path}: expected string, got #{val.class}"
    else
      errs << "#{path}: length #{val.length} < minLength #{schema['minLength']}" if schema['minLength'] && val.length < schema['minLength']
      errs << "#{path}: length #{val.length} > maxLength #{schema['maxLength']}" if schema['maxLength'] && val.length > schema['maxLength']
      if schema['pattern'] && !compile_openapi_pattern(schema['pattern']).match?(val)
        errs << "#{path}: #{val.inspect} does not match /#{schema['pattern']}/"
      end
    end
  when 'integer'
    if !val.is_a?(Integer)
      errs << "#{path}: expected integer, got #{val.class}"
    else
      validate_numeric_bounds(val, schema, path, errs)
    end
  when 'number'
    if !val.is_a?(Numeric)
      errs << "#{path}: expected number, got #{val.class}"
    else
      validate_numeric_bounds(val, schema, path, errs)
    end
  when 'boolean'
    errs << "#{path}: expected boolean, got #{val.class}" unless val == true || val == false
  end
end

def validate_cr_document(doc, schema, label, errs)
  prefix = "#{label}:#{doc['kind']}/#{doc.dig('metadata', 'name')}"
  meta = doc['metadata']
  if !meta.is_a?(Hash) || meta['name'].to_s.empty?
    errs << "#{prefix}: metadata.name must be a non-empty string"
  else
    %w[labels annotations].each do |field|
      next unless meta.key?(field)
      map = meta[field]
      if !map.is_a?(Hash)
        errs << "#{prefix}.metadata.#{field}: expected map, got #{map.class}"
      else
        map.each do |k, v|
          errs << "#{prefix}.metadata.#{field}.#{k}: expected string value, got #{v.class}" unless v.is_a?(String)
        end
      end
    end
  end
  top_props = schema['properties'] || {}
  allowed_top = %w[apiVersion kind metadata status] + top_props.keys
  doc.each_key do |k|
    errs << "#{prefix}: unknown top-level key #{k}" unless allowed_top.include?(k)
  end
  if (schema['required'] || []).include?('spec') && !doc.key?('spec')
    errs << "#{prefix}: missing required top-level key spec"
  end
  validate_schema(doc['spec'], top_props['spec'], "#{prefix}.spec", errs) if doc.key?('spec')
end

Dir.mktmpdir('posthog-crds-') do |dir|
  ch_dir = File.join(dir, 'ch-op')
  st_dir = File.join(dir, 'st-op')
  Dir.mkdir(ch_dir)
  Dir.mkdir(st_dir)
  # Fetch operator charts & external CRDs concurrently.
  fetch_tasks = [
    -> { run_with_retry!('helm', 'pull', CLICKHOUSE_OP_REF, '--version', CLICKHOUSE_OP_VER, '-d', ch_dir); nil },
    -> { run_with_retry!('helm', 'pull', STRIMZI_OP_REF, '--version', STRIMZI_OP_VER, '-d', st_dir); nil },
    *PINNED_EXTERNAL_CRDS.map { |label, url, sha| -> { fetch_verified_crd(label, url, sha) } }
  ]
  fetch_results = parallel_map(fetch_tasks, threads: 5) { |fn| fn.call }
  ext_crd_streams = fetch_results.drop(2)

  ch_tgz = File.join(ch_dir, "clickhouse-operator-helm-#{CLICKHOUSE_OP_VER}.tgz")
  st_tgz = File.join(st_dir, "strimzi-kafka-operator-#{STRIMZI_OP_VER}.tgz")
  [
    ['clickhouse-operator-helm', ch_tgz, CLICKHOUSE_OP_SHA256],
    ['strimzi-kafka-operator', st_tgz, STRIMZI_OP_SHA256]
  ].each do |label, tgz, expected|
    actual = Digest::SHA256.file(tgz).hexdigest
    raise "#{label} OCI chart SHA-256 mismatch: expected #{expected}, got #{actual}" unless actual == expected
  end
  run!('tar', '-xzf', ch_tgz, '-C', ch_dir)
  run!('tar', '-xzf', st_tgz, '-C', st_dir)

  ch_chart = File.join(ch_dir, 'clickhouse-operator-helm')
  st_chart = File.join(st_dir, 'strimzi-kafka-operator')

  # 1. Verify charts/posthog/values-operator.yaml renders cleanly against ClickHouse Operator 0.0.7.
  ch_op_yaml = run!('helm', 'template', 'ch-op', ch_chart, '-n', 'clickhouse-operator', '-f', File.join(CHART, 'values-operator.yaml'))
  ch_op_docs = YAML.load_stream(ch_op_yaml).compact
  raise 'values-operator.yaml must not render NetworkPolicy resources' if ch_op_docs.any? { |d| d['kind'] == 'NetworkPolicy' }
  ch_mgr = ch_op_docs.find { |d| d['kind'] == 'Deployment' }
  ch_env = (ch_mgr.dig('spec', 'template', 'spec', 'containers', 0, 'env') || []).each_with_object({}) { |e, h| h[e['name']] = e['value'] }
  raise "values-operator.yaml mismatch: #{ch_env.inspect}" unless ch_env['WATCH_NAMESPACE'] == 'tools-posthog' &&
    ch_env['ENABLE_PDB'] == 'true' && ch_env['ENABLE_WEBHOOKS'] == 'true'

  # 2. Verify charts/posthog/values-strimzi.yaml renders cleanly against Strimzi 1.3.1.
  st_op_yaml = run!('helm', 'template', 'strimzi-op', st_chart, '-n', 'strimzi', '-f', File.join(CHART, 'values-strimzi.yaml'))
  st_op_docs = YAML.load_stream(st_op_yaml).compact
  raise 'values-strimzi.yaml must not render NetworkPolicy resources' if st_op_docs.any? { |d| d['kind'] == 'NetworkPolicy' }
  st_mgr = st_op_docs.find { |d| d['kind'] == 'Deployment' }
  st_env = (st_mgr.dig('spec', 'template', 'spec', 'containers', 0, 'env') || []).each_with_object({}) { |e, h| h[e['name']] = e['value'] }
  raise "values-strimzi.yaml mismatch: #{st_env.inspect}" unless st_env['STRIMZI_NAMESPACE'].to_s.split(',').include?('tools-posthog') &&
    st_env['STRIMZI_NETWORK_POLICY_GENERATION'] == 'false' &&
    st_mgr.dig('spec', 'template', 'spec', 'nodeSelector') == { 'kubernetes.io/os' => 'linux' }

  # 3. Extract OpenAPI v3 schemas for all 9 CRD kinds (ClickHouse, Strimzi, Gateway API, Prometheus Operator).
  crd_streams = [ch_op_yaml] + Dir.glob(File.join(st_chart, 'crds', '*.yaml')).map { |p| File.read(p) } + ext_crd_streams
  crds = load_crds(crd_streams)
  EXPECTED_KINDS.each do |kind|
    raise "Missing CRD schema for #{kind}" unless crds.keys.any? { |k| k.end_with?("|#{kind}") }
  end

  # 4. Render PostHog manifests across default, sizing overlays, and full-featured flags and validate every CR.
  renders = {
    'default' => ['helm', 'template', 'crd', CHART, '-n', 'tools-posthog', '--set', 'siteUrl=https://posthog.example.test'],
    'small' => ['helm', 'template', 'crd', CHART, '-n', 'tools-posthog', '-f', File.join(CHART, 'examples/values.small.yaml'), '--set', 'siteUrl=https://posthog.example.test'],
    'medium' => ['helm', 'template', 'crd', CHART, '-n', 'tools-posthog', '-f', File.join(CHART, 'examples/values.medium.yaml'), '--set', 'siteUrl=https://posthog.example.test'],
    'large' => ['helm', 'template', 'crd', CHART, '-n', 'tools-posthog', '-f', File.join(CHART, 'examples/values.large.yaml'), '--set', 'siteUrl=https://posthog.example.test'],
    'full' => [
      'helm', 'template', 'crd-full', CHART, '-n', 'tools-posthog',
      '--set', 'siteUrl=https://posthog.example.test',
      '--set', 'imagePullSecrets[0].name=regcred',
      '--set', 'nodeSelector=null',
      '--set', 'metrics.serviceMonitor.enabled=true',
      '--set', 'metrics.serviceMonitor.relabelings[0].action=replace',
      '--set', 'metrics.serviceMonitor.relabelings[0].targetLabel=env',
      '--set', 'metrics.serviceMonitor.relabelings[0].replacement=prod',
      '--set', 'metrics.serviceMonitor.metricRelabelings[0].action=keep',
      '--set', 'metrics.serviceMonitor.metricRelabelings[0].sourceLabels[0]=__name__',
      '--set', 'metrics.serviceMonitor.metricRelabelings[0].regex=.*',
      '--set', 'httpRoute.enabled=true',
      '--set', 'httpRoute.parentRefs[0].name=gw',
      '--set', 'httpRoute.hostnames[0]=APP.Example.Test',
      '--set', 'httpRoute.warehouseHttpRedirect.enabled=true',
      '--set', 'httpRoute.warehouseHttpRedirect.parentRefs[0].name=gw-http',
      '--set', 'httpRoute.timeouts.request=60s',
      '--set', 'httpRoute.timeouts.backendRequest=30s',
      '--set', 'httpRoute.livestreamTimeouts.request=0s',
      '--set', 'httpRoute.livestreamTimeouts.backendRequest=0s',
      '--set', 'caddy-proxy.trustedProxyCIDRs[0]=10.0.0.0/8',
      '--set', 'kafka.brokers.replicas=2',
      '--set', 'kafka.brokers.nodeSelector.pool=broker',
      '--set', 'kafka.brokers.podLabels.team=streaming',
      '--set', 'kafka.brokers.affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].weight=100',
      '--set', 'kafka.brokers.affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].podAffinityTerm.topologyKey=kubernetes.io/hostname',
      '--set', 'kafka.brokers.affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].podAffinityTerm.labelSelector.matchLabels.app=kafka',
      '--set', 'kafka.brokers.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=topology.kubernetes.io/zone',
      '--set', 'kafka.brokers.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=In',
      '--set', 'kafka.brokers.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].values[0]=ap-northeast-2a',
      '--set', 'kafka.rack.topologyKey=topology.kubernetes.io/zone',
      '--set', 'kafka.metrics.allowList[0]=kafka_server_.*',
      '--set', 'kafka.entityOperator.podLabels.team=eo',
      '--set', 'kafka.cruiseControl.enabled=true',
      '--set', 'kafka.cruiseControl.autoRebalance=true',
      '--set', 'kafka.cruiseControl.goals[0]=com.linkedin.kafka.cruisecontrol.analyzer.goals.ReplicaCapacityGoal',
      '--set', 'kafka.cruiseControl.podLabels.team=cc',
      '--set', 'kafka.exporter.enabled=true',
      '--set', 'kafka.exporter.podLabels.team=exp',
      '--set', 'clickhouse.serviceAccountName=clickhouse-irsa',
      '--set-string', 'clickhouse.existingStateSecret=12345',
      '--set', 'clickhouse.topologyZoneKey=topology.kubernetes.io/zone',
      '--set', 'clickhouse.terminationGracePeriodSeconds=120',
      '--set', 'clickhouse.podLabels.team=data',
      '--set', 'clickhouse.env.TZ=UTC',
      '--set', 'clickhouse.secretEnv.CUSTOM_TOKEN=custom_token_key',
      '--set', 'clickhouse.extraVolumes[0].name=ch-ca',
      '--set', 'clickhouse.extraVolumes[0].configMap.name=corp-ca',
      '--set', 'clickhouse.extraVolumeMounts[0].name=ch-ca',
      '--set', 'clickhouse.extraVolumeMounts[0].mountPath=/etc/ssl/corp',
      '--set', 'clickhouse.extraVolumeMounts[0].readOnly=true',
      '--set', 'clickhouse.settings.extraConfig.max_table_size_to_drop=0',
      '--set', 'clickhouse.settings.extraUsersConfig.profiles.default.max_execution_time=300',
      '--set', 'keeper.replicas=3',
      '--set', 'keeper.podDisruptionBudget.minAvailable=2',
      '--set', 'keeper.topologyZoneKey=topology.kubernetes.io/zone',
      '--set', 'keeper.terminationGracePeriodSeconds=45',
      '--set', 'keeper.podLabels.team=data',
      '--set', 'keeper.podAnnotations.keeper\\.io/role=quorum',
      '--set', 'podAnnotations.global\\.io/mesh=on',
      '--set', 'kafka.brokers.podAnnotations.pool\\.io/role=broker'
    ],
    'entity_op_null' => [
      'helm', 'template', 'crd-eo', CHART, '-n', 'tools-posthog',
      '--set', 'siteUrl=https://posthog.example.test',
      '--set', 'kafka.entityOperator=null',
      '--set', 'kafka.config.log\\.retention\\.ms=null',
      '--set', 'persistence.postgres-db.storageClass=-',
      '--set', 'clickhouse.storage.storageClass=-',
      '--set', 'keeper.storage.storageClass=-',
      '--set', 'kafka.brokers.storage.storageClass=-'
    ],
    'kf_empty_secctx' => [
      'helm', 'template', 'crd-kf', CHART, '-n', 'tools-posthog',
      '--set', 'siteUrl=https://posthog.example.test',
      '--set', 'podSecurityContext.fsGroup=null',
      '--set', 'podSecurityContext.seccompProfile=null'
    ]
  }

  checked = 0
  by_kind = Hash.new(0)
  errs = []
  rendered_streams = parallel_map(renders.to_a, threads: 7) { |(label, cmd)| [label, YAML.load_stream(run!(*cmd)).compact] }
  rendered_streams.each do |label, docs|
    docs.each do |doc|
      api_ver = doc['apiVersion'].to_s
      key = "#{api_ver}|#{doc['kind']}"
      schema = crds[key]
      unless schema
        if MANAGED_CRD_GROUPS.any? { |prefix| api_ver.start_with?(prefix) }
          errs << "#{label}:#{doc['kind']}/#{doc.dig('metadata', 'name')}: no CRD schema matched #{key}"
        end
        next
      end

      checked += 1
      by_kind[doc['kind']] += 1
      validate_cr_document(doc, schema, label, errs)
    end
  end

  EXPECTED_KINDS.each do |kind|
    errs << "Expected at least one validated #{kind} CR, got 0" unless by_kind[kind] > 0
  end
  raise 'Expected validated CR count > 0' if checked == 0
  raise "CRD OpenAPI v3 validation errors:\n#{errs.join("\n")}" unless errs.empty?

  summary = by_kind.map { |k, v| "#{k}=#{v}" }.sort.join(', ')
  puts "Operator overlay & OpenAPI v3 CRD validation passed (#{checked} CRs across all 9 CRD kinds: #{summary})"
end
