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
    puts "pgdata=#{Shellwords.escape(env.fetch("PGDATA"))}"
    puts "pguser=#{Shellwords.escape(env.fetch("POSTGRES_USER"))}"
    puts "pgdb=#{Shellwords.escape(env.fetch("POSTGRES_DB"))}"
    puts "mount_path=#{Shellwords.escape(mount)}"
    puts "shm_size=#{Shellwords.escape(shm)}"
    puts "pg_args=(#{c.fetch("args", []).map { |a| Shellwords.escape(a) }.join(" ")})"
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
    -e "PGDATA=$pgdata" -e "POSTGRES_USER=$pguser" -e "POSTGRES_DB=$pgdb" -e POSTGRES_PASSWORD=fixture)
  if [[ -n "$shm_size" ]]; then run_args+=(--shm-size "$shm_size"); fi
  server=$(docker run -d "${run_args[@]}" "$1" ${pg_args[@]+"${pg_args[@]}"})
  # initdb's temporary server accepts only Unix sockets. Wait for the final TCP listener.
  docker exec "$server" sh -ec 'for i in $(seq 60); do
    pg_isready -qh 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" && exit 0; sleep 1; done; exit 1'
}
sql() { docker exec "$server" psql -XAtq -v ON_ERROR_STOP=1 -U "$pguser" -d "$pgdb" -c "$1"; }
start_postgres postgres:18.6
old_version=$(sql 'SHOW server_version_num')
sql 'CREATE TABLE retained (id integer PRIMARY KEY); INSERT INTO retained VALUES (187)'
docker stop "$server" >/dev/null
docker rm -v "$server" >/dev/null
server=''
start_postgres "$target"
new_version=$(sql 'SHOW server_version_num')
if ! (( new_version > old_version && new_version / 10000 == old_version / 10000 )); then
  printf 'Expected newer PostgreSQL patch in same major family: old=%s new=%s\n' "$old_version" "$new_version" >&2
  exit 1
fi
retained=$(sql 'SELECT id FROM retained')
if [[ "$retained" != '187' ]]; then
  printf 'Expected retained row 187, got %q\n' "$retained" >&2
  exit 1
fi
printf 'PostgreSQL %s -> %s: original row retained\n' "$old_version" "$new_version"
