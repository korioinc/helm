# Shared Helm render & manifest lookup helpers for tests/posthog/*.rb.
require 'open3'
require 'rexml/document'
require 'tmpdir'
require 'yaml'

module PosthogTestHelper
  CHART = File.expand_path('../../charts/posthog', __dir__)
  REXML_LOCK = Mutex.new

  def fast_secrets?
    false
  end

  def apply_fast_secrets(payload, release, fast_secrets, error: nil)
    use_fast = fast_secrets.nil? ? fast_secrets? : fast_secrets
    external_store_auth = %w[postgres redis valkey temporal rustfs].any? do |store|
      ext = payload[store].is_a?(Hash) && payload[store]['external']
      ext.is_a?(Hash) && (ext['existingSecret'] || ext['useWorkloadIdentity'] == true)
    end
    return payload unless use_fast && error.nil? && !payload.key?('auth') && !payload.key?('gitops') && !external_store_auth

    payload['auth'] = { 'existingSecret' => "#{release}-runtime" }
    if !payload.key?('clickhouse')
      payload['clickhouse'] = { 'existingStateSecret' => "#{release}-clickhouse-state" }
    elsif payload['clickhouse'].is_a?(Hash) && !payload['clickhouse'].key?('existingStateSecret')
      payload['clickhouse'] = payload['clickhouse'].merge('existingStateSecret' => "#{release}-clickhouse-state")
    end
    payload
  end

  def render_raw(values = {}, files: [], release: default_release, namespace: 'tools-posthog', chart: CHART, error: nil, debug: false, fast_secrets: nil)
    args = ['helm', 'template', release, chart, '-n', namespace]
    args << '--debug' if debug
    files.each { |f| args += ['-f', File.join(chart, f)] }
    args += ['-f', '-']
    payload = apply_fast_secrets({ 'siteUrl' => 'https://posthog.example.test' }.merge(values), release, fast_secrets, error: error)
    out, err, status = Open3.capture3({ 'KUBECONFIG' => File::NULL }, *args, stdin_data: payload.to_yaml)
    if error
      raise "expected failure containing #{error.inspect}, got success" if status.success?
      raise "expected #{error.inspect}, got:\n#{err}" unless err.include?(error)
      return nil
    end
    raise err unless status.success?
    out
  end

  def render(values = {}, files: [], release: default_release, namespace: 'tools-posthog', chart: CHART, error: nil, fast_secrets: nil)
    out = render_raw(values, files: files, release: release, namespace: namespace, chart: chart, error: error, fast_secrets: fast_secrets)
    out && YAML.load_stream(out).compact
  end

  def render_layers(*layers, release: default_release, namespace: 'tools-posthog', chart: CHART, fast_secrets: nil)
    raise ArgumentError, 'render_layers requires at least one layer' if layers.empty?

    Dir.mktmpdir do |td|
      args = ['helm', 'template', release, chart, '-n', namespace]
      layers.each_with_index do |layer, i|
        payload = i.zero? ? apply_fast_secrets({ 'siteUrl' => 'https://posthog.example.test' }.merge(layer), release, fast_secrets) : layer
        path = File.join(td, "layer-#{i}.yaml")
        File.write(path, payload.to_yaml)
        args += ['-f', path]
      end
      out, err, status = Open3.capture3({ 'KUBECONFIG' => File::NULL }, *args)
      raise err unless status.success?
      YAML.load_stream(out).compact
    end
  end

  def render_notes(values = {}, files: [], release: default_release, namespace: 'tools-posthog', chart: CHART, fast_secrets: nil)
    args = ['helm', 'install', '--dry-run=client', release, chart, '-n', namespace]
    files.each { |f| args += ['-f', File.join(chart, f)] }
    args += ['-f', '-']
    payload = apply_fast_secrets({ 'siteUrl' => 'https://posthog.example.test' }.merge(values), release, fast_secrets)
    out, err, status = Open3.capture3({ 'KUBECONFIG' => File::NULL }, *args, stdin_data: payload.to_yaml)
    raise err unless status.success?
    parts = out.split("\nNOTES:\n", 2)
    raise 'helm install --dry-run=client output missing NOTES section' unless parts.length == 2
    parts.last.to_s
  end

  def find_dep(docs, name, release: default_release)
    docs.find { |d| d['kind'] == 'Deployment' && d.dig('metadata', 'name') == "#{release}-#{name}" }
  end

  def container_env(dep)
    dep.dig('spec', 'template', 'spec', 'containers', 0, 'env')
  end

  def env_value(env_list, key)
    entry = env_list.find { |e| e['name'] == key }
    entry && entry['value']
  end

  # REXML::XPathParser mutates class-level XPath state and REXML::Text#value mutates DOM nodes;
  # serialize all XML parsing/XPath calls across parallel test threads.
  def xml_with_doc(xml_str)
    REXML_LOCK.synchronize { yield REXML::Document.new(xml_str) }
  end

  def xml_first_text(xml_str, xpath)
    xml_with_doc(xml_str) { |doc| REXML::XPath.first(doc, xpath)&.text }
  end

  def xml_texts(xml_str, xpath)
    xml_with_doc(xml_str) { |doc| REXML::XPath.match(doc, xpath).map(&:text) }
  end

  def xml_text(xml_str, xpath)
    val = xml_first_text(xml_str, xpath)
    raise "missing XML element #{xpath}" if val.nil?
    val.to_s.strip
  end

  def default_release
    'test'
  end

  def parallel_map(items, threads: 6)
    return items.map { |item| yield(item) } if items.size <= 1
    results = Array.new(items.size)
    queue = Queue.new
    items.each_with_index { |item, i| queue << [i, item] }
    err = nil
    lock = Mutex.new
    workers = [threads, items.size].min.times.map do
      Thread.new do
        loop do
          idx, item = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          break if err
          begin
            results[idx] = yield(item)
          rescue => e
            lock.synchronize { err ||= e }
            break
          end
        end
      end
    end
    workers.each(&:join)
    raise err if err
    results
  end

  def assert_errors(cases, threads: 6)
    parallel_map(cases, threads: threads) do |c|
      render(c.fetch(:values, {}), files: c.fetch(:files, []), release: c.fetch(:release, default_release), namespace: c.fetch(:namespace, 'tools-posthog'), error: c.fetch(:error))
    end
  end
end
