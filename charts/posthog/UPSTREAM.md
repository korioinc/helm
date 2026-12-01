# Following Upstream PostHog

This chart adapts the self-hosted configuration from [PostHog/posthog](https://github.com/PostHog/posthog) to Kubernetes using official upstream container images (never rebuilt; all application Pods run unmodified, with a multi-node ClickHouse migration runner in `modules/clickhouse/migrate.py`).

## Upstream Sources

Compare against the exact commit revision matching your pinned image tags:

| Upstream source | What to compare |
| --- | --- |
| [`docker-compose.hobby.yml`](https://github.com/PostHog/posthog/blob/master/docker-compose.hobby.yml) | Self-hosted service selection, commands, and environment overrides |
| [`docker-compose.base.yml`](https://github.com/PostHog/posthog/blob/master/docker-compose.base.yml) and [`.env.services`](https://github.com/PostHog/posthog/blob/master/.env.services) | Inherited service settings, connections, and credentials |
| [`bin/migrate`](https://github.com/PostHog/posthog/blob/master/bin/migrate) and [Cyclotron migrations](https://github.com/PostHog/posthog/tree/master/rust/cyclotron-node-migrations) | Required migration commands, schema changes, and upgrade effects |
| [`docker/clickhouse`](https://github.com/PostHog/posthog/tree/master/docker/clickhouse) | Server settings, users, UDFs, and initialization |
| [`docker/kafka/topics.txt`](https://github.com/PostHog/posthog/blob/master/docker/kafka/topics.txt), [Python topics](https://github.com/PostHog/posthog/blob/master/posthog/kafka_client/topics.py), and [Node topics](https://github.com/PostHog/posthog/blob/master/nodejs/src/common/config/kafka-topics.ts) | Topics produced and consumed by deployed services |
| [`nodejs`](https://github.com/PostHog/posthog/tree/master/nodejs) and [`rust`](https://github.com/PostHog/posthog/tree/master/rust) | Service-specific configuration and build revisions |

## Chart Architecture Layout

| Location | Responsibility |
| --- | --- |
| `modules/server/` | PostHog application definitions (`workloads.yaml`, `django.yaml`, `Caddyfile.tpl`, `resource_status.py`, `personhog/`) |
| `modules/clickhouse/`, `modules/kafka/` | ClickHouse XML templates, Kafka topic list, and lightweight Operator readiness waiters |
| `modules/{postgres,redis,valkey,etcd,temporal,rustfs}/` | Toggleable bundled data services (all enforce `replicas <= 1` and `Recreate`) |
| `templates/workloads.yaml`, `etcd-defrag.yaml`, `_workload-pod.tpl`, `_workload-tuning.tpl`, `servicemonitor.yaml` | Declarative application (`RollingUpdate`, HPA, PDB, HTTP probes, `preStop`, `ServiceMonitor`/`PodMonitor`), toggleable data-service (`Recreate`), and optional etcd defragmentation CronJob renderers |
| `templates/kafka.yaml`, `kafka-topics.yaml`, `_kafka.tpl` | Strimzi 1.3.1 `Kafka`, `KafkaNodePool`, `KafkaTopic`, and optional `KafkaRebalance` CRs |
| `templates/clickhouse.yaml`, `_clickhouse.tpl` | ClickHouse Operator 0.0.7 `ClickHouseCluster`, `KeeperCluster`, Services, and memory auto-tuning |
| `templates/migration.yaml`, `_migration.tpl` | Deterministic content-hashed `<release>-migrate-<hash8>`, `<release>-temporal-schedules-<hash8>`, and `<release>-rustfs-lifecycle-<hash8>` Jobs and least-privilege RBAC |
| `values.yaml`, `values.schema.json` | Public configuration surface and open JSON Schema type validation |

## Updating Pinned Images

1. Pick verified multi-arch GHCR builds (`image.tag` for Django/migrations/UDFs; `images.<service>.tag` for Node, Rust, and SQLx builds). Clear `digest` whenever switching `tag`.
2. Audit upstream changes against the source table above (`modules/kafka/topics.txt`, `modules/clickhouse/user_defined_function.xml`, `modules/clickhouse/migrate.py` multi-node runner hooks, commands, env vars, feature-gated env lists in `templates/_env.tpl`, destructive migrations, and `tests/posthog/patch-upgrade.sh` on PostgreSQL version bumps).
3. Update `charts/posthog/values.yaml` and sync `Chart.yaml`:
   ```sh
   ruby scripts/update-posthog-images.rb
   ```
4. Run verification checks from the repository root:
   ```sh
   bash scripts/verify-charts.sh
   ```
   (Runs `helm lint --strict`, `kubeconform -strict`, `scripts/update-posthog-images.rb --check`, and `tests/posthog/{credentials,migrations,scaling,architecture,crds}.rb`, with `migrations.rb` also running `tests/posthog/bootstrap_scripts.py`.)
5. Back up PVCs and Secrets before upgrading a live cluster; review pending destructive upstream migrations (Helm rollback cannot undo DB migrations).

## Known Upstream Notes

- **Real-time cohorts (`plugins` consumer):** `migrate-behavioral-cohorts` applies `rust/behavioral_cohorts_migrations` via `sqlx-migrate` against `DATABASE_URL` (the shared `posthog` database).
- **BYO AWS S3 Session Replay path-style constraint:** Upstream `posthog-node` (`recording-api` and `ingestion-sessionreplay`) currently forces path-style S3 addressing whenever `SESSION_RECORDING_V2_S3_ENDPOINT` is non-empty, crashes on `""` (`Invalid URL` in `recording-api`), and disables S3 when unset (`ingestion-sessionreplay`). Accordingly, `_replay-s3-env` retains `@OBJECT_STORAGE_ENDPOINT@`, so external AWS S3 buckets used for Session Replay must tolerate path-style requests until upstream supports virtual-hosted mode.
- **Prometheus remote-write (`/i/v1/prometheus/*`):** Caddy routes `/i/v1/{logs,traces,metrics,prometheus}/*` to `capture-logs:4318` when `features.logsMetricsTraces.enabled` is true.
- **PostgreSQL 19.0:** Uses official `postgres:19.0` (inherits the image's versioned `PGDATA=/var/lib/postgresql/19/docker` on `/var/lib/postgresql` PVC so `images.postgres` overrides preserve the entrypoint's `OLD_DATABASES` guard).
- **Session Replay rasterizer (`recording-rasterizer`):** Upstream `ghcr.io/posthog/posthog-recording-rasterizer` currently publishes `linux/amd64` images only, and launches Chromium with its native user-namespace sandbox (`clone(CLONE_NEWUSER)`/`unshare`, blocked under Kubernetes Pod Security Standard `Baseline` `RuntimeDefault` seccomp and Ubuntu 24.04 AppArmor unprivileged-userns restrictions). Accordingly, the chart sets `workloads.recording-rasterizer.replicas: 0`, `RASTERIZER_USE_PROXY: 'false'`, and `TMPDIR: /tmp` by default to remain architecture-portable and `Baseline`-compliant. To opt in on `amd64` nodes, set `workloads.recording-rasterizer.replicas: 1` together with a node-level `Localhost` seccomp profile permitting user namespaces (or container-scoped `workloads.recording-rasterizer.securityContext.seccompProfile.type: Unconfined` on runtimes that allow user namespaces); override `workloads.recording-rasterizer.{env,extraContainers}` to attach an egress proxy (e.g. `smokescreen`) when rasterizing untrusted recordings.
- **LLM Analytics evaluation worker (`temporal-worker-llma-evals`):** `plugins` dispatches both `RunEvaluationWorkflow` and `EmitEvalSignalWorkflow` onto `llm-analytics-evals-task-queue`, whereas upstream `temporal/worker.py` sends `EmitEvalSignalWorkflow` to `VIDEO_EXPORT_TASK_QUEUE` unless single-task-queue collapsing is enabled. Accordingly, `temporal-worker-llma-evals` sets `TEMPORAL_USE_SINGLE_TASK_QUEUE: 'true'`, `TEMPORAL_TASK_QUEUE: llm-analytics-evals-task-queue`, and `TEMPORAL_PRELOAD_ALL_DATA_IMPORT_SOURCES: 'false'` (preventing source preloading while collapsing both queues).
- **Error-tracking embedding call (`error-tracking-issue-created`):** When an organization approves AI data processing, upstream `cymbal` posts to `http://embedding-api.posthog.svc.cluster.local/generate/ad_hoc` and fails open after 4 retries; there is no upstream disable flag. Leave `EMBEDDING_API_URL` unset/default rather than pointing it at a dummy HTTP 4xx endpoint unless verified safe.
