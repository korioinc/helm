#!/usr/bin/env bash
# Check an in-family PostgreSQL patch upgrade on a disposable volume.
set -euo pipefail
cd "$(dirname "$0")/../.."
cfg=$(KUBECONFIG=/dev/null helm template fixture charts/posthog --set siteUrl=https://posthog.example.test --show-only templates/workloads.yaml |
  ruby -ryaml -rshellwords -e '
    d = YAML.load_stream(STDIN.read).compact.find { |o| o["kind"] == "Deployment" && o.dig("metadata", "name") == "fixture-postgres-db" }
    spec = d.fetch("spec").fetch("template").fetch("spec")
    c = spec.fetch("containers").first
    env = c.fetch("env").each_with_object({}) { |e, h| h[e["name"]] = e["value"] if e.key?("value") }
    mount = c.fetch("volumeMounts").find { |m| m["name"] == "data" }.fetch("mountPath")
    shm = spec.fetch("volumes").find { |v| v["name"] == "dshm" }&.dig("emptyDir", "sizeLimit").to_s
    shm = shm.sub(/Mi\z/, "m").sub(/Gi\z/, "g").sub(/Ki\z/, "k")
    puts "target=#{Shellwords.escape(c.fetch("image"))}"
    puts "pgdata=#{Shellwords.escape(env["PGDATA"].to_s)}"
    puts "pguser=#{Shellwords.escape(env.fetch("POSTGRES_USER"))}"
    puts "pgdb=#{Shellwords.escape(env.fetch("POSTGRES_DB"))}"
    puts "mount_path=#{Shellwords.escape(mount)}"
    puts "shm_size=#{Shellwords.escape(shm)}"
    puts "pg_args=(#{c.fetch("args", []).map { |a| Shellwords.escape(a) }.join(" ")})"
    pg_tag = YAML.safe_load_file("charts/posthog/values.yaml").dig("images", "postgres", "tag").to_s
    m = pg_tag.match(/\A(\d+)\.(\d+)/) or abort("Unsupported images.postgres.tag: #{pg_tag.inspect}")
    puts "pg_major=#{m[1]}"
    puts "pg_minor=#{m[2]}"
  ')
eval "$cfg"
volume=$(docker volume create)
server=''
cleanup() {
  if [[ -n "$server" ]]; then docker rm -fv "$server" >/dev/null 2>&1 || true; fi
  docker volume rm "$volume" >/dev/null 2>&1 || true
}
trap cleanup EXIT
start_postgres() {
  local run_args=(--network none --mount "type=volume,src=$volume,dst=$mount_path"
    -e "POSTGRES_USER=$pguser" -e "POSTGRES_DB=$pgdb" -e POSTGRES_PASSWORD=fixture)
  if [[ -n "$pgdata" ]]; then run_args+=(-e "PGDATA=$pgdata"); fi
  if [[ -n "$shm_size" ]]; then run_args+=(--shm-size "$shm_size"); fi
  server=$(docker run -d "${run_args[@]}" "$1" ${pg_args[@]+"${pg_args[@]}"})
  # initdb's temporary server accepts only Unix sockets. Wait for the final TCP listener.
  docker exec "$server" sh -ec 'for i in $(seq 60); do
    pg_isready -qh 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" && exit 0; sleep 1; done; exit 1'
}
sql() { docker exec "$server" psql -XAtq -v ON_ERROR_STOP=1 -U "$pguser" -d "$pgdb" -c "$1"; }
if [[ -n "${PG_FROM_IMAGE:-}" ]]; then
  from_image="$PG_FROM_IMAGE"
  require_strict_bump=true
elif (( 10#$pg_minor > 0 )); then
  from_image="postgres:${pg_major}.$((10#$pg_minor - 1))"
  require_strict_bump=true
else
  # Initial .0 major release has no prior GA patch in the same family; verify Recreate volume persistence.
  from_image="$target"
  require_strict_bump=false
fi
expected_version=$((10#$pg_major * 10000 + 10#$pg_minor))
expected_data_dir="${pgdata:-/var/lib/postgresql/${pg_major}/docker}"
sentinel=$((10#$pg_major * 100 + 10#$pg_minor))
start_postgres "$from_image"
old_version=$(sql 'SHOW server_version_num')
sql "CREATE TABLE retained (id integer PRIMARY KEY); INSERT INTO retained VALUES ($sentinel)"
docker stop "$server" >/dev/null
docker rm -v "$server" >/dev/null
server=''
start_postgres "$target"
new_version=$(sql 'SHOW server_version_num')
actual_data_dir=$(sql 'SHOW data_directory')
if [[ "$actual_data_dir" != "$expected_data_dir" ]]; then
  printf 'Expected PostgreSQL data_directory %s, got %s\n' "$expected_data_dir" "$actual_data_dir" >&2
  exit 1
fi
if (( new_version != expected_version )); then
  printf 'Expected PostgreSQL server_version_num %s for tag %s.%s, got %s\n' "$expected_version" "$pg_major" "$pg_minor" "$new_version" >&2
  exit 1
fi
if [[ "$require_strict_bump" == true ]]; then
  if ! (( new_version > old_version && new_version / 10000 == old_version / 10000 )); then
    printf 'Expected newer PostgreSQL patch in same major family: old=%s new=%s\n' "$old_version" "$new_version" >&2
    exit 1
  fi
else
  if ! (( new_version == old_version && new_version / 10000 == 10#$pg_major )); then
    printf 'Expected PostgreSQL major %s persistence on initial .0 release: old=%s new=%s\n' "$pg_major" "$old_version" "$new_version" >&2
    exit 1
  fi
fi
retained=$(sql 'SELECT id FROM retained')
if [[ "$retained" != "$sentinel" ]]; then
  printf 'Expected retained row %s, got %q\n' "$sentinel" "$retained" >&2
  exit 1
fi
printf 'PostgreSQL %s -> %s (%s): original row retained\n' "$old_version" "$new_version" "$actual_data_dir"
