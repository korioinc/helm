# Refresh (or --check) the static Artifact Hub inventory and appVersion from values.yaml.
require 'yaml'

unexpected = ARGV - ['--check']
abort "Usage: ruby #{$PROGRAM_NAME} [--check] (unexpected arguments: #{unexpected.join(', ')})" unless unexpected.empty?
check_only = ARGV.include?('--check')
root = File.expand_path('../charts/posthog', __dir__)
file = File.join(root, 'Chart.yaml')
metadata = File.read(file)
values = YAML.safe_load_file(File.join(root, 'values.yaml'))
abort 'values.yaml must be a mapping' unless values.is_a?(Hash)
posthog_image = values['image']
abort 'values.yaml image must be a mapping' unless posthog_image.is_a?(Hash)
extra_images = values['images']
abort 'values.yaml images must be a mapping' unless extra_images.is_a?(Hash)
abort 'values.yaml images must not define reserved key "posthog" (use top-level image)' if extra_images.key?('posthog')
posthog_tag = posthog_image.fetch('tag', '').to_s.strip
abort 'values.yaml image.tag must be a non-empty PostHog commit SHA for Chart.yaml appVersion' if posthog_tag.empty?
abort "values.yaml image.tag #{posthog_tag.inspect} contains unsupported characters" unless posthog_tag.match?(/\A[A-Za-z0-9._-]+\z/)
images = { 'posthog' => posthog_image }.merge(extra_images)
catalog = images.map do |name, pin|
  abort "values.yaml image #{name} must be a mapping" unless pin.is_a?(Hash)
  repo = pin.fetch('repository', '').to_s.strip
  abort "values.yaml image #{name} must set a non-empty repository" if repo.empty?
  digest = pin.fetch('digest', '').to_s.strip
  tag = pin.fetch('tag', '').to_s.strip
  abort "values.yaml image #{name} must set either tag or digest" if digest.empty? && tag.empty?
  reference = digest.empty? ? ":#{tag}" : "@#{digest}"
  { 'name' => name, 'image' => repo + reference }
end
app_version = /^appVersion: .*$/
inventory = /^(  artifacthub\.io\/images: \|\n)(?:    [^\n]*(?:\n|\z))+/
abort 'Chart.yaml is missing appVersion or the Artifact Hub image list' unless metadata.match?(app_version) && metadata.match?(inventory)
updated = metadata.sub(app_version) { "appVersion: #{posthog_tag.dump}" }
yaml = catalog.to_yaml.delete_prefix("---\n").lines.map { |line| '    ' + line }.join
updated = updated.sub(inventory) { Regexp.last_match(1) + yaml }
if check_only
  abort 'Chart.yaml is out of sync with values.yaml; run: ruby scripts/update-posthog-images.rb' unless metadata == updated
  puts 'Chart.yaml is in sync with values.yaml'
else
  File.write(file, updated) unless metadata == updated
end
