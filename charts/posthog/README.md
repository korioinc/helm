# PostHog Helm Chart

Run self-hosted PostHog on Kubernetes using official upstream container images.
The chart bundles PostHog applications, PostgreSQL, Redis, Valkey, etcd, Temporal, and RustFS, while delegating Apache Kafka to the **Strimzi Operator** and ClickHouse + Keeper to the **ClickHouse Operator**.

> This is a community chart. PostHog does not provide official support for this Kubernetes deployment.
> Designed as a clean, declarative chart for GitOps compatibility, low-friction upgrades, and Operator-native scaling.

## Requirements

- Kubernetes 1.32+.
- **cert-manager**, **ClickHouse Operator `0.0.7`** ([values-operator.yaml](values-operator.yaml)), and **Strimzi `1.3.1`** ([values-strimzi.yaml](values-strimzi.yaml)) installed beforehand and watching the PostHog namespace.
  - This chart does **not** use `NetworkPolicy` (both `values-operator.yaml` and `values-strimzi.yaml` also disable operator-generated `NetworkPolicy` resources) because authoring and maintaining policies across all PostHog workloads and operators adds excessive complexity.
  - If using a custom cluster DNS domain, set `clusterDomain` in this chart and `kubernetesServiceDnsDomain` in Strimzi to the same value.
- One dedicated namespace per PostHog release (release name <= 31 characters so ClickHouse Keeper StatefulSets, Strimzi Cruise Control auto-rebalance names, and Kubernetes labels stay within 63 characters; combined `namespace` + `release` <= 47 characters when using auto-created PVCs, or set `persistence.*.existingClaim`), persistent storage (`allowVolumeExpansion: true` recommended for online disk growth), and an Ingress controller, Kubernetes Gateway API controller (`httpRoute.enabled: true`), or external HTTPS gateway.

## Quick Install

```sh
helm repo add korioinc https://korioinc.github.io/helm
helm repo update
```

Create a site `values.yaml` (example with Traefik):

```yaml
siteUrl: https://posthog.example.com

ingress:
  enabled: true
  className: traefik
  host: posthog.example.com
  tlsSecretName: posthog-tls
  annotations:
    traefik.ingress.kubernetes.io/router.entrypoints: websecure
    traefik.ingress.kubernetes.io/router.tls: "true"
  warehouseHttp:
    enabled: true
    annotations:
      traefik.ingress.kubernetes.io/router.entrypoints: web

caddy-proxy:
  trustedProxyCIDRs:
    - "192.0.2.0/24" # Replace with your verified proxy CIDR.
```

Install with a sizing overlay downloaded from this repository ([small](examples/values.small.yaml), [medium](examples/values.medium.yaml), [large](examples/values.large.yaml)) or from a local checkout:

```sh
# From the published Helm repository (download or copy the sizing overlay locally first):
helm install posthog korioinc/posthog \
  --namespace tools-posthog --create-namespace \
  -f values.yaml -f values.medium.yaml \
  --wait --timeout 120m

# Or from a local checkout of this repository:
helm install posthog ./charts/posthog \
  --namespace tools-posthog --create-namespace \
  -f values.yaml -f charts/posthog/examples/values.medium.yaml \
  --wait --timeout 120m
```

> **Local Data Warehouse HTTP Ingress & Gateway API (`HTTPRoute`):** When `ingress.warehouseHttp.enabled: true` is used with a host-merging Ingress controller (e.g. `ingress-nginx`), set `caddy-proxy.trustedProxyCIDRs` so `:8081` serves forwarded HTTPS (`X-Forwarded-Proto: https`) directly instead of 307-looping `/data-warehouse` and `/data-warehouse/*`, or restrict `ingress.warehouseHttp` to an HTTP-only entrypoint (such as Traefik `router.entrypoints: web`).
>
> **Gateway API (`HTTPRoute`):** Instead of `ingress`, you can set `httpRoute.enabled: true` with `httpRoute.parentRefs` (plus optional `httpRoute.timeouts`, `httpRoute.livestreamTimeouts`, and `httpRoute.warehouseHttpRedirect` for local RustFS HTTP→HTTPS 307 redirects — pin `httpRoute.warehouseHttpRedirect.parentRefs[].sectionName` to your HTTP listener or set `caddy-proxy.trustedProxyCIDRs`) to render native `gateway.networking.k8s.io/v1` `HTTPRoute` resources. You can also expose `caddy-proxy` directly via `caddy-proxy.service.{type,annotations,externalTrafficPolicy,loadBalancerClass,loadBalancerSourceRanges,ipFamilyPolicy,ipFamilies,allocateLoadBalancerNodePorts,nodePort}` (`nodePort` pins port `80`; set `externalTrafficPolicy: Local` on `LoadBalancer` Services to preserve client IPs for GeoIP; note that Kubernetes treats `loadBalancerClass` as immutable once set, and changing `service.type` from `LoadBalancer`/`NodePort` back to `ClusterIP` requires clearing the allocated `nodePort` or recreating the Service to avoid HTTP 422).

Check cluster readiness:

```sh
kubectl -n tools-posthog wait clickhousecluster/posthog keepercluster/posthog-clickhouse \
  --for=condition=Ready --timeout=1200s
kubectl -n tools-posthog wait kafka/posthog --for=condition=Ready --timeout=1200s
kubectl -n tools-posthog get kafkatopic,jobs,pods,pvc
```

## Architecture & Upgrade Model

- **Pure Declarative & GitOps-Friendly:** No `lookup` state machines in workloads, migrations, ClickHouse, or Kafka templates. Supply `auth.existingSecret` and `clickhouse.existingStateSecret` (and set `gitops.requireExternalSecrets: true` in ArgoCD/Flux to fail fast if either is omitted) for 100% deterministic rendering. When HPA or KEDA (`autoscaling.enabled` / `managedExternally`) is used under ArgoCD, configure `ignoreDifferences` on `/spec/replicas` for scaled Deployments. Keep all chart resources in the same ArgoCD sync wave (do **not** assign `argocd.argoproj.io/sync-wave` to `migration.jobAnnotations`, because the migration Job depends on same-wave RBAC, ConfigMap, Secrets, and data stores while app Deployments wait via `wait-for-migration`), and set `kafka.keepTopics: false` (or manually delete leftover unprefixed `KafkaTopic` CRs) before reinstalling under a different release name in the same namespace.
- **Decoupled Content-Hashed Migrations:** Migrations run in a deterministic `<release>-migrate-<hash8>` Job whose hash covers the full `Job.spec` (PostHog app/SQLx images, ClickHouse shard/replica topology, shared Django/warehouse settings, `migration.*` Pod template/backoff/timeout settings, `retryNonce`, and `personhog_updates` partition count) so upgrades never hit Kubernetes 422 `field is immutable`.
  - Scaling application `replicas`, changing `workloads.web.env`, growing Kafka brokers/partitions/config, tuning ClickHouse CPU/memory/storage/settings, or adjusting mutable Job annotations (`migration.jobAnnotations`) **does not re-run migrations and does not restart PostHog application Pods**.
  - Active migration Jobs carry `helm.sh/resource-policy: keep` and intentionally omit `ttlSecondsAfterFinished` so `wait-for-migration` never hits 404 on later pod restarts or HPA scale-ups (and GitOps controllers never loop recreating expired Jobs). `waitForBootstrap` Deployments set `progressDeadlineSeconds: migration.timeoutSeconds + 600` to prevent premature `ProgressDeadlineExceeded` / ArgoCD `Degraded` alerts. **Never delete the active migration Job while Pods still reference it**; prune older superseded `<release>-migrate-<oldhash>` Jobs after upgrades stabilize. If a failed upgrade leaves a superseded migration Job stuck in `Pending` or `ImagePullBackOff`, suspend or delete that Job so the next upgrade's `wait-for-prior-migration` does not wait up to `activeDeadlineSeconds`. Before running `helm rollback` or reverting a migration-hashed value (including clearing `migration.retryNonce`), delete any kept `<release>-migrate-<oldhash>` Job for the target revision so Helm/Flux does not hit `409 AlreadyExists`, and never revert `migration.retryNonce` back to a value whose kept Job ended `Failed` (use a fresh `retryNonce` string instead).
  - Because `ClickHouseCluster`'s `copy-posthog-assets` initContainer copies UDF/IDL files from `.Values.image`, upgrading `image.tag` also rolls ClickHouse Pods before migrations run; avoid combining ClickHouse/Kafka version or major config upgrades in the same `helm upgrade` as a PostHog image migration.
  - Set `migration.retryNonce` to any new string to force a fresh migration Job run.
- **No Runtime Image Patching:** Official upstream images run unmodified for all application Pods. On multi-node ClickHouse (`shards × replicas > 1`), only the `migrate-clickhouse` initContainer invokes `modules/clickhouse/migrate.py` to serialize fan-out `ALTER TABLE` statements (`alter_sync=2`) and retry transient ClickHouse replica/Keeper races (`Code: 159`, `341`, `517`, `999`).

## Scaling Kafka & ClickHouse

Keep one chart and size each deployment with a values overlay. Operators reconcile CR changes directly; never patch Operator-generated StatefulSets or PVCs by hand.

### Kafka (Strimzi 1.3.1)

| Dimension | Values | Behavior |
|---|---|---|
| **CPU / Memory / JVM** | `kafka.brokers.resources`, `kafka.brokers.jvmOptions`, `kafka.controllers.*` | Strimzi performs a rolling update of the pool. Does not restart PostHog apps. |
| **Disk / JBOD** | `kafka.brokers.storage.size`, `kafka.brokers.storage.extraVolumes` | Expands existing PVCs (requires `allowVolumeExpansion`) or attaches additional JBOD disks (`id >= 1`). |
| **Topic Partitions & Config** | `kafka.defaultPartitions`, `kafka.topicPartitions.<topic>`, `kafka.topicConfig`, `kafka.topicConfigs.<topic>` | Reconciled live via **Strimzi Topic Operator (`KafkaTopic` CRs)** without restarting brokers or PostHog apps. Partition counts can only increase. `personhog_updates` defaults to `1` and is **install-time only** unless `/personhog/config/changelog` in etcd is migrated with a coordinated epoch update. |
| **Brokers & Rebalancing** | `kafka.brokers.replicas`, `kafka.cruiseControl.enabled: true`, `kafka.cruiseControl.autoRebalance: true`, `kafka.cruiseControl.skipHardGoalCheck`, `kafka.cruiseControl.brokerCapacity`, `kafka.rack.topologyKey` | Requires `brokers.replicas >= 2`. Adds broker nodes and triggers Strimzi `KafkaRebalance` (`add-brokers` / `remove-brokers`). `skipHardGoalCheck` defaults to `false` to preserve hard capacity goals (configure `brokerCapacity.cpu` explicitly when `kafka.brokers.resources` has no `limits.cpu`, plus `brokerCapacity` above 10 MB/s throughput); when `kafka.rack.topologyKey` is empty, `RackAwareGoal` is omitted automatically so rebalancing works without rack labels. |
| **Broker Config** | `kafka.config` | Merged onto broker defaults (`message.max.bytes` and `replica.fetch.max.bytes` default to `10 MiB` — raising `message.max.bytes` above `10 MiB` automatically raises `replica.fetch.max.bytes` to match unless explicitly overridden; `log.retention.ms` to `24h`, `log.segment.bytes` to `128 MiB`, `log.roll.ms` to `12h` so retention caps reclaim disk space promptly; set any default key to `null` to omit it, or add `log.retention.bytes`, `compression.type`, etc.). JVM heap overrides (`jvmOptions.-Xms`/`-Xmx`) use OpenJDK suffixes (`1g`, `2g`, `4g`, `512m` — not Kubernetes `Gi`/`Mi`). |
| **Dedicated Node Pool & HA** | `kafka.brokers.{nodeSelector,tolerations,topologySpreadConstraints,priorityClassName}`, `kafka.controllers.*` | Isolates brokers/controllers onto dedicated nodes and spreads pods across zones/hosts (omit to inherit global values). When `replicationFactor >= 2`, prefer `minInSyncReplicas < replicationFactor` so a single broker roll does not pause writes (`NOTES.txt` warns if they are equal). |
| **Metrics & Kafka Exporter** | `metrics.exporters.enabled`, `metrics.serviceMonitor.enabled`, `kafka.metrics.allowList`, `kafka.exporter.enabled` | When `metrics.exporters.enabled: true` (or `null` with `metrics.serviceMonitor.enabled: true`), enables Strimzi's built-in `strimziMetricsReporter` on Kafka brokers/controllers (`:9404/metrics`, optional `kafka.metrics.allowList`); setting `metrics.serviceMonitor.enabled: true` additionally renders Prometheus Operator `PodMonitor`/`ServiceMonitor` CRs, and `kafka.exporter.enabled: true` enables `Kafka.spec.kafkaExporter` for consumer-group lag metrics. |

> **KRaft Controllers & Upgrades:** Strimzi 1.3.1 cannot resize `kafka.controllers.replicas` after initial installation; choose `1` (dev/small) or `3` (production HA) before installing. Advancing `kafka.metadataVersion` is also irreversible (`helm rollback` cannot downgrade KRaft metadata), and changing `kafka.version` must be paired with updating or clearing `images.kafka.digest` so the pinned digest does not override the requested version.
>
> **Growing an existing 1-broker cluster to 3 brokers (phased):** Do not raise `brokers.replicas`, `replicationFactor`, and `minInSyncReplicas` in a single upgrade, or existing RF=1 topics (including `__consumer_offsets` and Cruise Control internal topics) will reject writes with `NOT_ENOUGH_REPLICAS`. Instead: (1) scale `brokers.replicas: 3` + `cruiseControl.enabled: true` + `autoRebalance: true` while keeping `minInSyncReplicas: 1` (and set `kafka.config["cruise.control.metrics.topic.replication.factor"]: 3` + `kafka.cruiseControl.config["sample.store.topic.replication.factor"]: 3` so Cruise Control creates its internal topics at RF=3); (2) raise `replicationFactor: 3` and reassign `__consumer_offsets`, `__transaction_state`, and any RF=1 Cruise Control internal topics to RF=3; (3) raise `minInSyncReplicas: 2`.

### ClickHouse & Keeper (ClickHouse Operator 0.0.7)

| Dimension | Values | Behavior |
|---|---|---|
| **CPU / Memory** | `clickhouse.resources` | ClickHouse memory settings **auto-scale** from usable ClickHouse memory (`memory_limit × maxServerMemoryUsageToRamRatio`, defaulting to `0.8`): `max_memory_usage` (`75%` of usable = `60%` of limit at ratio `0.8`), `max_bytes_before_external_group_by/sort` (`37.5%` of usable = `30%` of limit), `mark_cache_size` (`12.5%` of limit, clamped to `min(25% of usable, max(256MiB, ...))` and `<= 10GiB`), `uncompressed_cache_size: 0`. Applied to `default` and `readonly` profiles. Override any field under `clickhouse.settings.*` or pass raw config via `extraConfig` / `extraUsersConfig` (chart XML mounts with a `50-` prefix so Operator `99-extra-*.yaml` always wins). Does not restart PostHog apps. |
| **Disk** | `clickhouse.storage.size`, `keeper.storage.size` | Expands per-member PVCs when supported by the StorageClass. |
| **Shards & Replicas** | `clickhouse.shards`, `clickhouse.replicas`, `clickhouse.{podAnnotations,podLabels,terminationGracePeriodSeconds,env,secretEnv,extraVolumes,extraVolumeMounts}` | Works directly on fresh installs (e.g. `2 × 2`, `3 × 2`). ClickHouse Kafka engine ingestion runs on shard 0, replica 0 (`0-0-0`) and `Service/clickhouse-query` targets shard 0 coordinators. On **live scale-out** or PVC loss of an already-initialized `Atomic` database, ClickHouse's `readinessProbe` keeps uninitialized empty members (`0` tables while Keeper has `>= 5`) out of `clickhouse-query` (while `clickhouse-operator-ready` logs a scale-out DDL reminder and `clickhouse-init` guards against uninitialized members). To recover or join an empty replica on an existing shard, create the `posthog` (`Atomic`) database on that pod and apply the `SHOW CREATE TABLE` DDLs from a healthy sibling replica (or restore with `clickhouse-backup`) so Keeper catches up; adding new shards leaves historical data on existing shards until resharded externally. Use `clickhouse.extraVolumes`/`extraVolumeMounts` to inject custom CA bundles for private S3 endpoints. |
| **Keeper HA** | `keeper.replicas` (`1`, `3`, `5`, `7`, ...) | Set `3` for production quorum HA; supports dedicated `keeper.nodeSelector`, `tolerations`, `nodeHostnameKey`, `topologyZoneKey`, `priorityClassName`, `terminationGracePeriodSeconds`, `podAnnotations`, `podLabels`, and `extraConfig`. |
| **Dedicated Node Pool & Zone Spread** | `clickhouse.nodeSelector`, `clickhouse.tolerations`, `clickhouse.nodeHostnameKey`, `clickhouse.topologyZoneKey`, `clickhouse.priorityClassName` | Set `nodeHostnameKey: kubernetes.io/hostname` for hard anti-affinity across ClickHouse Pods and/or `topologyZoneKey: topology.kubernetes.io/zone` for AZ spread. |
| **System Logs & Metrics** | `clickhouse.settings.textLogLevel` (`warning`), `systemLogTtlDays` (`7`), `metrics.exporters.enabled`, `metrics.serviceMonitor.enabled` | Prevents trace-level disk bloat and applies daily partitions (`toYYYYMMDD`) + TTLs to all system log tables (including `opentelemetry_span_log` inside `<engine>`). When `metrics.exporters.enabled: true` (or `null` with `metrics.serviceMonitor.enabled: true`), both ClickHouse and ClickHouse Keeper enable their native Prometheus endpoints on `:9363/metrics`; setting `metrics.serviceMonitor.enabled: true` additionally renders `ServiceMonitor` resources. |

## External Secrets for GitOps

For 100% deterministic `helm template` / ArgoCD / Flux deployments, pre-provision these two Secrets in the release namespace and reference them via `auth.existingSecret` and `clickhouse.existingStateSecret`:

| Secret | Required Keys | Format / Notes |
|---|---|---|
| `auth.existingSecret` | `SECRET_KEY`, `INTERNAL_API_SECRET`, `INTERNAL_REQUEST_TOKEN`, `RECORDING_API_JWT_SECRET`, `BROWSERLESS_SECRET`, `POSTGRES_PASSWORD`, `OBJECT_STORAGE_SECRET_ACCESS_KEY` (omit when `rustfs.enabled: false` and `rustfs.external.useWorkloadIdentity: true`, or supply via `rustfs.external.existingSecret`), `CLICKHOUSE_API_PASSWORD`, `CLICKHOUSE_APP_PASSWORD`, `CLICKHOUSE_BILLING_PASSWORD`, `CLICKHOUSE_DICT_READER_PASSWORD`, `CLICKHOUSE_SIGNALS_PASSWORD` | High-entropy random strings (32–48 alphanumeric chars) |
| `auth.existingSecret` | `ENCRYPTION_SALT_KEYS` | Exactly 32 UTF-8 bytes per comma-separated key (e.g. `openssl rand -hex 16`); Django system check `posthog.encryption.E001` rejects any other length at startup/migration |
| `auth.existingSecret` | `OIDC_RSA_PRIVATE_KEY` | PEM-encoded RSA private key |
| `auth.existingSecret` *(optional)* | `CDP_LIQUID_VALIDATE_JWT_SECRET`, `CDP_SEALED_STATE_KEYS`, `LIVESTREAM_AUTHORIZATION_SIGNING_KEYS`, `WORKFLOWS_CANCEL_JWT_SECRET`, `WORKFLOWS_RESCHEDULE_JWT_SECRET`, `WORKFLOWS_STEP_RESUME_JWT_SECRET`, `WORKFLOWS_TRANSACTIONAL_EMAIL_JWT_SECRET`, `WORKFLOW_ADD_TO_STATIC_COHORT_JWT_SECRET`, `WORKFLOW_MESSAGE_OPT_OUT_JWT_SECRET`, `WORKFLOW_CLASSIFY_JWT_SECRET`, `TASKS_CREATE_JWT_SECRET`, `WORKFLOW_SCOUT_RUN_JWT_SECRET`, `WORKFLOW_SLACK_DM_TEAM_MEMBER_JWT_SECRET`, `WORKFLOW_VISION_REQUEST_JWT_SECRET`, `CONVERSATIONS_TICKETS_JWT_SECRET`, `CUSTOMER_ANALYTICS_ACCOUNTS_JWT_SECRET` | High-entropy random strings (32–48 alphanumeric chars; `CDP_SEALED_STATE_KEYS` uses 32 UTF-8 bytes per comma-separated key); auto-generated in chart-managed Secret mode and mounted with `optional: true` in external-secret mode for backwards compatibility |
| `auth.existingSecret` | `DATABASE_URL`, `CYCLOTRON_NODE_DATABASE_URL` | `postgres://posthog:<url-encoded-POSTGRES_PASSWORD>@postgres-db:5432/posthog` and `.../cyclotron_node` |
| `clickhouse.existingStateSecret` | `interserver-password`, `management-password`, `cluster-secret` | High-entropy random strings (32 alphanumeric chars) |
| `clickhouse.existingStateSecret` | `keeper-identity` | `clickhouse:<password>` |
| `clickhouse.existingStateSecret` | `named-collections-key` | 32 lowercase hex characters (16-byte AES key) |

## Application Scaling, Feature Toggles & Observability

Each application under `modules/server/` scales independently via `workloads.<service>` (supporting `replicas` including `0` to pause, `autoscaling` HPA v2 with `targetCPUUtilizationPercentage`/`targetMemoryUtilizationPercentage`/`metrics`/`behavior` or `managedExternally: true` for KEDA, `podDisruptionBudget`, `resources` with partial merge onto global defaults — including K8s 1.32+ `claims`, `limits: {}` to clear inherited global limits, or `resources: {}` for BestEffort QoS, `serviceAccountName`, `nodeSelector`, `tolerations`, `affinity` — use `affinity: {}` to clear default podAntiAffinity, `topologySpreadConstraints` with auto-populated `labelSelector`, `priorityClassName`, `runtimeClassName`, `dnsPolicy`, `dnsConfig`, `deploymentAnnotations`, `revisionHistoryLimit`, `podAnnotations`, `podLabels`, `podSecurityContext`, `securityContext`, `command`, `args`, `lifecycle`, `shmSizeLimit`, `tmpSizeLimit`, `env`, `secretEnv`, `envFrom`, `extraInitContainers`, `extraContainers`, `extraVolumes`, `extraVolumeMounts`, `startupProbe`/`readinessProbe`/`livenessProbe`, `strategy` including `rollingUpdate`, `minReadySeconds`, `progressDeadlineSeconds`, and `terminationGracePeriodSeconds`):

```yaml
workloads:
  web:
    autoscaling:
      enabled: true
      minReplicas: 2
      maxReplicas: 8
      targetCPUUtilizationPercentage: 70
    podAnnotations:
      example.com/team: analytics
    env: { GRANIAN_WORKERS: '4' }
    secretEnv: { SENTRY_DSN: django-sentry-dsn }
  capture:
    replicas: 5
  celery-worker:
    replicas: 3
    terminationGracePeriodSeconds: 1800
```

- When `autoscaling.enabled: true`, the Deployment omits `spec.replicas` so Helm upgrades do not fight the `HorizontalPodAutoscaler` (`autoscaling/v2`, with optional custom `autoscaling.metrics`; `minReplicas` defaults to `workloads.<service>.replicas` when an `Object` or `External` metric is present and otherwise clamps to at least `1`, because `Resource`, `ContainerResource`, and `Pods` metrics cannot scale from zero). Mixed `Object`/`External` + `Resource` metrics allow `minReplicas: 0`. For KEDA or another external autoscaler, set `autoscaling.managedExternally: true` to omit `spec.replicas` without rendering a Helm-managed HPA.
- A `PodDisruptionBudget` (`maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow`) is created automatically whenever effective replicas or `minReplicas > 1`, and can be customized per workload via `workloads.<service>.podDisruptionBudget`.
- `env` sets literal values (supports `$(VAR)` topological ordering, or `null` to unset a chart/inherited default); `secretEnv` references keys from the runtime Secret (`auth.existingSecret` or `<release>-runtime`, or `null` to unset); `envFrom`, `extraVolumes`, and `extraVolumeMounts` inject external ConfigMaps/Secrets or custom CA bundles.
- **Workload Names (`workloads.<service>`):**
  - Core & edge: `caddy-proxy`, `web`, `celery-worker`, `celery-beat`, `temporal-django-worker`, `capture`, `cdp-hogflow-scheduler`, `cdp-hogflow-matcher`, `feature-flags`, `hypercache-server`, `ingestion-analytics-processor`, `ingestion-analytics-main`, `ingestion-analytics-historical`, `ingestion-analytics-overflow`, `ingestion-heatmaps-processor`, `ingestion-heatmaps-consumer`, `ingestion-warnings-processor`, `ingestion-warnings-consumer`, `plugins`, `property-defs-rs`
  - PersonHog: `personhog-changelog-relay`, `personhog-identity`, `personhog-leader`, `personhog-publisher`, `personhog-replica`, `personhog-router`, `personhog-router-leader`, `personhog-writer`
  - Feature-gated: `replay-capture` / `ingestion-sessionreplay` / `recording-api` / `recording-rasterizer` (opt-in, `replicas: 0` by default) (`sessionReplay`), `cymbal` / `cymbal-resolution` / `cymbal-notifications` / `ingestion-error-tracking` (`errorTracking`), `capture-logs` / `ingestion-logs` / `ingestion-metrics` / `ingestion-traces` (`logsMetricsTraces`), `capture-ai` / `ingestion-ai` / `property-defs-ai` / `temporal-worker-llma-evals` (`aiEvents`), `warehouse-load-worker` / `cdp-data-warehouse-events` (`dataWarehouse`), `livestream` (`livestream`), `browserless` (`browserless`)
  - Bundled data stores: `postgres-db` (`postgres`), `redis` (`redis`), `valkey` (`valkey`), `etcd` (`etcd`), `temporal` (`temporal`), `rustfs-storage` (`rustfs`)
- **Migration Job & Rollout Metadata:** `migration.{env,secretEnv,envFrom,extraVolumes,extraVolumeMounts}` reach every migration container (including bootstrap waiters/initializers for custom CA bundles), and `migration.{serviceAccountName,nodeSelector,tolerations,podAnnotations,podLabels,priorityClassName,runtimeClassName,dnsPolicy,dnsConfig,podSecurityContext,extraInitContainers,extraContainers,jobAnnotations}` control scheduling, runtime, and metadata (`extraInitContainers` run immediately after `wait-for-prior-migration` and before all bootstrap/migration steps — use `restartPolicy: Always` native sidecars there for DB/TLS proxies so the Job still terminates cleanly; custom `serviceAccountName` values on `migration` and `waitForBootstrap` workloads are automatically added to the chart's read-only `RoleBinding`s). Overlapping `helm upgrade` migration Jobs serialize automatically via `wait-for-prior-migration`.
- **Annotations & Secret Rotation:** Use `deploymentAnnotations` / `workloads.<svc>.deploymentAnnotations` for Deployment-level metadata (e.g. Stakater Reloader) without changing migration Job hashes, `revisionHistoryLimit` (default `3`) to bound ReplicaSet history, and `podAnnotations` (plus per-component `podAnnotations`) for Pod metadata such as mesh opt-outs. For targeted secret rotation, prefer per-workload annotations rather than global `podAnnotations` (which rolls ClickHouse, Keeper, Kafka, migration Jobs, and `Recreate` data stores together), and observe stateful prerequisites: run `ALTER USER` before rotating bundled `POSTGRES_PASSWORD`, append rather than replace `ENCRYPTION_SALT_KEYS`, and supply `RUSTFS_IAM_MASTER_KEY_OLD_KEYS` when rotating bundled RustFS root credentials on an existing PVC.
- **Singletons & Bundled Data Services:** `celery-beat` (RedBeat distributed lock) and `livestream` use `RollingUpdate` and scale freely (`livestream` uses Redis pub/sub and shared Redis stats when running against bundled Redis or unauthenticated `redis.enabled: false`; because upstream `livestream` does not support Redis AUTH/passwords, Redis pub/sub and shared stats are omitted when `redis.external.urlSecretKey` is set — keep `workloads.livestream.replicas: 1` or front an unauthenticated Redis proxy in that mode). `personhog-leader` defaults to `Recreate` (`replicas: 1`, so it stays offline for the full migration Job duration on upgrades that change the migration hash unless overridden) while allowing explicit `strategy` and `replicas` overrides (e.g. `strategy: {type: RollingUpdate}` when scaling `personhog_updates` partitions > 1). Bundled data services (`postgres-db`, `redis`, `valkey`, `etcd`, `temporal`, `rustfs-storage`) enforce `replicas <= 1` (`0` to pause) and `Recreate` (supporting `minReadySeconds`, `progressDeadlineSeconds`, and explicit opt-in `podDisruptionBudget`).
- **Modular Feature Toggles (`features.*`):** Disable optional product subsystems (`sessionReplay`, `errorTracking`, `logsMetricsTraces`, `aiEvents`, `dataWarehouse`, `livestream`, `browserless`) to omit their Deployments, Services, HPAs, PDBs, ServiceMonitors, and Caddy upstream routes (disabled Caddy routes return explicit `404` ahead of `@capture` and Django catch-all so disabled traffic never misroutes) without affecting database migrations:
  ```yaml
  features:
    sessionReplay: { enabled: false }
    errorTracking: { enabled: false }
    logsMetricsTraces: { enabled: false }
    aiEvents: { enabled: false }
    dataWarehouse: { enabled: false }
    livestream: { enabled: false }
    browserless: { enabled: false }
  ```
- **Prometheus Observability (`metrics.exporters` & `ServiceMonitor` / `PodMonitor`):** Set `metrics.exporters.enabled: true` to enable ClickHouse (`:9363/metrics`), ClickHouse Keeper (`:9363/metrics`), and Strimzi Kafka (`strimziMetricsReporter`, `:9404/metrics`) exporters independently of Prometheus Operator CRDs (for VictoriaMetrics, Grafana Alloy, Datadog, or vanilla Prometheus). Set `metrics.serviceMonitor.enabled: true` (with optional `interval`, `scrapeTimeout`, `labels`, `annotations`, `relabelings`, `metricRelabelings`) to also generate `monitoring.coreos.com/v1` `ServiceMonitor`/`PodMonitor` resources for `web` (`:8001/metrics`), `celery-worker` (`:8001/metrics`), `temporal-django-worker` (`:8001/metrics`), `temporal-worker-llma-evals` (`:8001/metrics`), all enabled Rust, Go, and Node services (including `recording-rasterizer` `:_metrics`, `capture-logs` `:8080/metrics`, `property-defs-rs`/`property-defs-ai` `:3001/metrics`, `feature-flags`/`hypercache-server` with `ENABLE_METRICS=true`), bundled `etcd` (`:2379/metrics`), bundled `temporal` (`:9090/metrics`), `ClickHouse`, `ClickHouse Keeper`, Kafka brokers/controllers, and `kafkaExporter` (when `kafka.exporter.enabled: true`).

## External / Managed Data Stores & Workload Identity (BYO)

Bundled PostgreSQL, Redis, Valkey, etcd, Temporal, and RustFS can each be disabled independently in favor of managed cloud services (e.g. RDS / Cloud SQL, ElastiCache / Memorystore, multi-node etcd, Temporal Cloud / external Temporal, AWS S3 / GCS). External `postgres`, `redis`, `valkey`, `temporal`, and `rustfs` credentials can live in `auth.existingSecret` or in their own per-store `*.external.existingSecret` (with optional `rustfs.external.accessKeySecretKey` and `warehouse.envFrom`, allowing mixed bundled + external stores without pre-provisioning the full runtime Secret):

```yaml
auth:
  existingSecret: posthog-runtime

features:
  dataWarehouse:
    enabled: false # Or keep enabled and supply the External S3 Data Warehouse settings below (USE_LOCAL_SETUP auto-defaults to 'false' when rustfs.enabled=false).

serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/posthog-app

postgres:
  enabled: false
  external:
    host: posthog-pg.example.rds.amazonaws.com
    port: 5432
    user: posthog

redis:
  enabled: false
  external:
    host: posthog-redis.example.cache.amazonaws.com
    port: 6379
    tls: false # Set true only after overriding images.{capture,feature-flags,hypercache-server} to upstream builds with a default rustls CryptoProvider.
    existingSecret: posthog-redis # Optional: defaults to auth.existingSecret
    urlSecretKey: REDIS_URL # Optional key for authenticated redis:// or rediss:// URL

valkey:
  enabled: false
  external:
    host: posthog-valkey.example.cache.amazonaws.com
    port: 6379
    tls: true
    existingSecret: posthog-valkey # Optional: defaults to auth.existingSecret
    passwordSecretKey: VALKEY_PASSWORD # Optional key (CDP_VALKEY_PASSWORD)

etcd:
  enabled: false
  external:
    endpoints:
      - http://etcd-0.etcd-headless.infra.svc.cluster.local:2379
      - http://etcd-1.etcd-headless.infra.svc.cluster.local:2379
      - http://etcd-2.etcd-headless.infra.svc.cluster.local:2379

temporal:
  enabled: false
  external:
    host: my-ns.tmprl.cloud
    port: 7233
    namespace: my-ns.acct
    tls: true
    existingSecret: posthog-temporal # Optional: defaults to auth.existingSecret
    clientRootCaSecretKey: TEMPORAL_CLIENT_ROOT_CA
    clientCertSecretKey: TEMPORAL_CLIENT_CERT
    clientKeySecretKey: TEMPORAL_CLIENT_KEY

rustfs:
  enabled: false
  external:
    endpoint: https://s3.ap-northeast-2.amazonaws.com
    region: ap-northeast-2
    forcePathStyle: false
    useWorkloadIdentity: true # Uses AWS SigV4 Workload Identity (EKS IRSA — upstream cymbal/cymbal-resolution require AWS_ROLE_ARN + AWS_WEB_IDENTITY_TOKEN_FILE and do not support EKS Pod Identity / EC2 IMDS; for GCS S3 XML API use static HMAC keys or an S3 proxy)
    buckets:
      general: my-posthog-objects
      aiBlobs: my-posthog-ai-blobs
      replay: my-posthog-replay

clickhouse:
  # Must reference a pre-created ServiceAccount in the release namespace.
  serviceAccountName: clickhouse-irsa
  settings:
    s3UseEnvironmentCredentials: true
    # Leave remoteUrlAllowHosts null (default) to auto-derive both path-style (^s3.<region>.amazonaws.com$ used by self-hosted Batch Export staging) and virtual-hosted bucket regexes; if specifying an explicit list, include '^s3\..+\.amazonaws\.com$' as well.
```

- When `postgres.enabled: false`, supply external `DATABASE_URL`, `CYCLOTRON_NODE_DATABASE_URL`, and `POSTGRES_PASSWORD` via `auth.existingSecret` or a dedicated `postgres.external.existingSecret` (with optional custom `databaseUrlSecretKey`, `cyclotronDatabaseUrlSecretKey`, and `passwordSecretKey`). Pre-create the `posthog` and `cyclotron_node` databases (plus `temporal` and `temporal_visibility` when `temporal.enabled: true`) in your managed PostgreSQL. Because the shared `DATABASE_URL` / `CYCLOTRON_NODE_DATABASE_URL` is read by Python (`psycopg`), `psql` (`postgres-patches`), Rust (`sqlx`), and Node.js (`pg@8.23.0`), TLS against AWS RDS, Cloud SQL, or private-CA PostgreSQL requires care: pinned `pg` treats `?sslmode=require`/`prefer`/`verify-ca` as `verify-full` against Mozilla CAs (failing on non-Mozilla CAs) and crashes on `?sslrootcert=system` (`ENOENT`), whereas `psycopg`/`psql` reject `?uselibpqcompat=true` and `?sslmode=no-verify`. For TLS-enforced external PostgreSQL, set `postgres.external.caBundleConfigMap` (or `caBundleSecret`, optional `caBundleKey`, default `ca.crt`) to mount the root CA bundle at `postgres.external.tlsCaFile` (default `/etc/posthog/postgres-ca/ca.crt`) across all PostgreSQL-connecting workloads, bundled Temporal, `migration`, and `temporal-schedules`, and append `?sslmode=verify-full&sslrootcert=/etc/posthog/postgres-ca/ca.crt` to both URLs. When using bundled Temporal with TLS, also set `postgres.external.tls: true` (and optional `tlsDisableHostVerification`, `tlsServerName`, `workloads.temporal.env.SKIP_DB_CREATE: 'true'` if databases are pre-created without `CREATEDB`), and use a DNS hostname for `postgres.external.host` rather than a raw IPv6 literal.
- When `redis.enabled: false` with `tls: true` and/or `urlSecretKey`, Django receives `?ssl_cert_reqs=<redis.external.sslCertReqs>` on chart-built `rediss://` URLs while non-Python Rust/Node services receive clean `rediss://` URLs (and conflicting Node `*_REDIS_PORT` env vars are stripped). When using a pre-built `urlSecretKey` with `tls: true`, keep `urlSecretKey` free of Python-only query parameters and optionally set `redis.external.pythonUrlSecretKey` to a `?ssl_cert_reqs=...` URL key for Django/Celery/migration workloads. Upstream Data Warehouse V3 pipeline locks (`sync_lock.py`) and resumable source checkpoints (`resumable.py`) do not fall back to `REDIS_URL` and require plaintext unauthenticated `DATA_WAREHOUSE_REDIS_HOST`/`PORT`; when `redis.enabled: false` with `tls: true`, `urlSecretKey`, or `pythonUrlSecretKey`, the chart automatically routes `DATA_WAREHOUSE_REDIS_HOST`/`PORT` to plaintext unauthenticated Valkey (bundled `valkey:6379` — non-persistent `allkeys-lru`, overridable via `warehouse.env.DATA_WAREHOUSE_REDIS_HOST`/`PORT` for durable locks/checkpoints — or plaintext unauthenticated `valkey.external`), or omits them and emits a `NOTES.txt` warning if no plaintext unauthenticated Valkey is available (set `warehouse.env`/`warehouse.secretEnv` `DATA_WAREHOUSE_REDIS_HOST`/`PORT`, or set `features.dataWarehouse.enabled: false`). Upstream Rust `feature-flags` cookieless hashing (`COOKIELESS_REDIS_HOST`/`PORT`) similarly does not support Redis AUTH or TLS, yet `feature-flags` still eagerly dials `COOKIELESS_REDIS_HOST:PORT` (`localhost:6379` if unset) at startup even when `COOKIELESS_DISABLED: 'true'` skips all cookieless commands; in TLS/AUTH external Redis mode, the chart sets `COOKIELESS_DISABLED: 'true'` and automatically routes `COOKIELESS_REDIS_HOST`/`PORT` to plaintext unauthenticated Valkey (bundled `valkey:6379` or plaintext unauthenticated `valkey.external`), or unsets `COOKIELESS_REDIS_HOST`/`PORT` and emits a `NOTES.txt` warning if no plaintext unauthenticated Valkey is available (set `workloads.feature-flags.{env,secretEnv}.COOKIELESS_REDIS_HOST` or add a `localhost:6379` sidecar). Upstream `livestream` lacks Redis AUTH/password support so `livestream.yaml` omits `redis` pub/sub when `redis.external.urlSecretKey` is set. Note: `NOTES.txt` warns when `redis.external.tls: true` is enabled because older upstream Rust builds (`capture`, `feature-flags`, `hypercache-server`) may lack a default `rustls` `CryptoProvider` on `rediss://`; verify image TLS support or terminate TLS externally (e.g. via `extraInitContainers` / sidecar).
- When `rustfs.enabled: false`, bundled RustFS, its PVC, the `rustfs-init` migration step, the standalone `rustfs-lifecycle` Job, and the Caddy `@rustfs-storage` proxy are omitted, and `warehouse.env.USE_LOCAL_SETUP` automatically defaults to `'false'` (supply external `warehouse` S3 settings below unless `features.dataWarehouse.enabled: false`). When `rustfs.external.useWorkloadIdentity: true`, note that upstream `cymbal` and `cymbal-resolution` require EKS IRSA (`AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`) and fall back to dev credentials on EKS Pod Identity or EC2 IMDS (use static keys, `features.errorTracking.enabled: false`, or EKS IRSA). Note that upstream `posthog-node` replay services (`ingestion-sessionreplay`, `recording-api`) require a non-empty `SESSION_RECORDING_V2_S3_ENDPOINT` and force path-style requests when it is set, so external endpoints used for replay must support path-style addressing (standard AWS regional `https://s3.<region>.amazonaws.com` endpoints work); `feature-flags`, `hypercache-server`, `plugins`, `recording-rasterizer`, and `ingestion-ai` AI blobs (`AI_BLOB_S3_ENDPOINT`) use `@S3_PATH_STYLE_ENDPOINT@`, which omits the endpoint only on standard public AWS S3 virtual-hosted endpoints (`s3[.<region>].amazonaws.com[.cn]`) when `rustfs.external.forcePathStyle: false` (and Django notebooks uses `@NOTEBOOKS_FRAME_STORE_S3_ENDPOINT@` under IRSA, omitting the endpoint only on `.amazonaws.com` while preserving `.amazonaws.com.cn` because upstream `frame_materialize.py` hardcodes `.amazonaws.com` when empty), preserving explicit endpoints for AWS PrivateLink (`*.vpce.amazonaws.com`), FIPS (`s3-fips.*`), Dualstack (`s3.dualstack.*`), non-AWS providers, or `forcePathStyle: true`. If using Dagster/DAGs with external S3, also provision a `posthog-dags` bucket (or override `DAGSTER_*` storage settings).
- When `etcd.enabled: false`, supply plaintext unauthenticated `http://` client URLs without userinfo/credentials in `etcd.external.endpoints` (upstream PersonHog `etcd-client` is built without TLS or auth support; terminate TLS via a local proxy/sidecar if needed).
- When `temporal.enabled: false` with `temporal.external.tls: true`, external mTLS requires a server certificate signed by a publicly trusted CA (e.g. Temporal Cloud), because upstream Django `sync_connect`/`async_connect`, `reconcile-schedules`, and `cymbal` do not consume custom `TEMPORAL_CLIENT_ROOT_CA` (`plugins` and `recording-rasterizer` require `TEMPORAL_CLIENT_ROOT_CA` and append it to system CAs). If `OperatorService.AddSearchAttributes` is restricted on Temporal Cloud or an external cluster, pre-register PostHog's 7 custom search attributes (`PostHogTeamId` Int; `PostHogOrgId`, `PostHogDagId`, `PostHogScheduleType`, `PostHogScheduleFingerprint`, `PostHogSessionRecordingId`, `PostHogScannerId` Keyword).
#### Bundled Data-Store Defaults

| Store | Operational Defaults & Notes |
|---|---|
| `postgres-db` | Production tuning (`checkpoint_completion_target=0.9`, `idle_in_transaction_session_timeout=60000`, `random_page_cost=1.1`, overridable via `postgres.config`); memory-scaled `shared_buffers`/`effective_cache_size`/`/dev/shm`. Single instance without PgBouncer — use external HA PostgreSQL for high-connection clusters. |
| `redis` | `--save ""` (AOF only), `--maxmemory-policy volatile-lru` (`redis.maxmemoryPolicy`), auto-capped `--maxmemory` at `60%` of `limits.memory`, `redis-cli -e ping` probes. |
| `valkey` | Strictly in-memory (`--save "" --appendonly no`), auto-capped `--maxmemory` at `75%` of `limits.memory` (`--maxmemory-policy allkeys-lru`), non-root (`999:1000`) with `readOnlyRootFilesystem: true`, `valkey-cli -e ping` probes, single-instance `Recreate`. |
| `etcd` | Non-root (`65534:65534`, `readOnlyRootFilesystem: true`, `fsGroup: 65534` `OnRootMismatch`), periodic `1h` auto-compaction, `1.5GiB` quota, native `/readyz` + `/livez` probes (surviving `NOSPACE`), optional weekly defrag CronJob (`etcd.defrag.enabled: true`). |
| `temporal` | Single-instance `Recreate`; `DEFAULT_NAMESPACE_RETENTION` (`temporal.defaultNamespaceRetention`, default `72h`, initial creation only). Default migration runs `DEPLOYMENT=hobby`, while `<release>-temporal-schedules-<hash8>` (`temporal.schedules.mode: self-hosted`) idempotently registers `POSTHOG_SEARCH_ATTRIBUTES` (strict on bundled Temporal; best-effort with warning on external Temporal), reconciles 26 self-hosted Temporal schedule registrations (core alerts, Alerts Platform, subscriptions, experiments timeseries, health checks, data quality cleanup/schedule reconciliation, insight query upgrades, and feature-gated workflows) gated by `features.*`, removes disabled-feature schedules on day-2 changes, and inherits `migration.{serviceAccountName,envFrom,extraInitContainers,extraVolumes,extraVolumeMounts}` unless overridden via `temporal.schedules.*` (set `all` for upstream `combined_registration()` if Billing is available, or `disabled`; prune superseded `<release>-temporal-schedules-<oldhash>` Jobs after upgrades stabilize). |
| `rustfs-storage` | Mounts secret dir without `subPath` (restart + `RUSTFS_IAM_MASTER_KEY_OLD_KEYS` on rotation), optional console toggle (`rustfs.console.enabled`), and standalone hashed lifecycle Job (`<release>-rustfs-lifecycle-<hash8>`, decoupled from DB migrations; defaults `dataWarehouseExtractExpirationDays: 8` to expire `data_pipelines_extract/` staging files on `data-warehouse`; bump `rustfs.lifecycle.retryNonce` if reverting under non-pruning GitOps). |

## External S3 for Data Warehouse

General objects (`posthog`), AI blobs (`ai-blobs`), and session replay (`posthog-replay`) share bundled RustFS. To store Data Warehouse imports and materialized queries in AWS S3:

```yaml
warehouse:
  existingSecret: posthog-warehouse
  env:
    USE_LOCAL_SETUP: 'false'
    DATAWAREHOUSE_BUCKET: example-posthog-warehouse
    DATAWAREHOUSE_BUCKET_DOMAIN: example-posthog-warehouse.s3.ap-northeast-2.amazonaws.com
    BUCKET_URL: s3://example-posthog-warehouse/dlt
    BUCKET_PATH: dlt
    AWS_REGION: ap-northeast-2
    WAREHOUSE_CLICKHOUSE_S3_ENDPOINT: https://example-posthog-warehouse.s3.ap-northeast-2.amazonaws.com/
  secretEnv:
    AWS_ACCESS_KEY_ID: AWS_ACCESS_KEY_ID
    AWS_SECRET_ACCESS_KEY: AWS_SECRET_ACCESS_KEY
```

ClickHouse receives only the S3 variables (`WAREHOUSE_CLICKHOUSE_S3_ENDPOINT`, optional `AWS_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional non-empty `AWS_SESSION_TOKEN`) plus any explicit `clickhouse.env` / `clickhouse.secretEnv` overrides (which take precedence over `warehouse.*` if you want separate read-only S3 credentials for ClickHouse alongside `warehouse.envFrom` on Django), bound in ClickHouse under dedicated `WAREHOUSE_CLICKHOUSE_S3_{ENDPOINT,REGION,ACCESS_KEY_ID,SECRET_ACCESS_KEY,SESSION_TOKEN}` container env vars so they never shadow ClickHouse's global `AWS_*` / IRSA credentials; Django-only warehouse variables are never exposed to ClickHouse. Configure an 8-day S3 lifecycle expiration rule on the `data_pipelines_extract/` prefix in your external Data Warehouse bucket so Data Warehouse V3 staging extracts do not accumulate indefinitely. Note: setting `clickhouse.settings.remoteUrlAllowHosts` **replaces** auto-derived defaults (include `^rustfs-storage$` and `^<siteUrl-host>$`, e.g. `^posthog\.example\.com$`, when retaining local RustFS) and is also required for user-linked S3/GCS/R2 Data Warehouse sources.

For external **path-style** S3-compatible stores without virtual-hosted wildcard bucket DNS (e.g. external MinIO, external RustFS, or Ceph RGW with `rustfs.enabled: false` and `rustfs.external.forcePathStyle: true`), `USE_LOCAL_SETUP: 'false'` cannot be used because upstream `delta-rs`/`s3_proxy.py` and PyArrow omit `OBJECT_STORAGE_ENDPOINT` and force virtual-hosted addressing. Instead, explicitly opt into `warehouse.env.USE_LOCAL_SETUP: 'true'` together with external `DATAWAREHOUSE_BUCKET`, `DATAWAREHOUSE_BUCKET_DOMAIN`, `BUCKET_URL`, and `BUCKET_PATH` (setting `BUCKET_PATH` equal to the bucket name in `BUCKET_URL`, and supplying explicit `DATAWAREHOUSE_LOCAL_ACCESS_KEY`/`DATAWAREHOUSE_LOCAL_ACCESS_SECRET` if `useWorkloadIdentity: true`). Note that upstream `USE_LOCAL_SETUP: 'true'` constructs `http://<DATAWAREHOUSE_BUCKET_DOMAIN>/...` URLs for ClickHouse queries (so ClickHouse must be able to reach the endpoint over HTTP or follow an HTTP->HTTPS `307` redirect).

## Updating PostHog Images & Private Registries

Edit image pins in [values.yaml](values.yaml) (clear `digest` when switching `tag`), then sync `Chart.yaml` metadata:

```sh
ruby scripts/update-posthog-images.rb
```

For private registries or air-gapped clusters, configure cluster-level pull-through mirrors (e.g. containerd `hosts.toml`) rather than overriding all 30 `image`/`images.*` entries — this preserves every digest pin automatically and prevents new chart images from leaking to public registries on upgrades. Also mirror Operator-managed images (`STRIMZI_DEFAULT_*_IMAGE` for Topic Operator / Cruise Control / Kafka Exporter in [values-strimzi.yaml](values-strimzi.yaml), and ClickHouse Operator in [values-operator.yaml](values-operator.yaml)) and set `imagePullSecrets` if authentication is required. See [UPSTREAM.md](UPSTREAM.md) for upstream comparison references and verification checks.

## Security & Operations

### Credentials & RBAC
- Application Pods receive no Kubernetes API token; only `wait-for-migration` mounts a projected read-only token scoped to `batch/jobs` in the release namespace.
- Cloud Workload Identity annotations (`serviceAccount.annotations`) attach only to S3-accessing workloads (`<release>-app-storage`, including `plugins`, `recording-rasterizer`, `ingestion-ai`, and `temporal-worker-llma-evals`, while excluding `celery-beat`, `cdp-hogflow-scheduler`, `cdp-hogflow-matcher`, `cdp-data-warehouse-events`, `cymbal-notifications`, `ingestion-analytics-processor`, `ingestion-heatmaps-processor`, `ingestion-warnings-processor`, and `ingestion-*-consumer`) and `<release>-migration`. For EKS IRSA on `web` (whose `./bin/docker-server` drops to `65534:65534` via `setpriv --clear-groups`), keep `fsGroup` unset on `web`, set `fsGroup: 65534`, or use EKS Pod Identity.
- `OIDC_RSA_PRIVATE_KEY` is injected only on `web` and the migration Job (`migrate-*`), `warehouse-load-worker` uses the narrower `common` Django profile, and `posthog-node` clears `*_REDIS_HOST` under external TLS/auth Redis to avoid plaintext password logs.
- ClickHouse `default` is local-only (`management-password`), all ClickHouse passwords set `hide_in_preprocessed="true"`, `billing`/`signals` (`readonly=2`) revoke sensitive `system.*` tables, `dict_reader` (`readonly=2`, `SELECT`-only on `default.*`, `posthog.*`, and `posthog_test.*`) serves `celery-beat`, and `clickhouse.settings.remoteUrlAllowHosts` auto-derives safe egress allowlists by default.

### Container Hardening
- Helm-managed Pods/Jobs/CronJobs, ClickHouse `copy-posthog-assets`, and Strimzi Kafka pods inherit `seccompProfile.type: RuntimeDefault` (persistent Strimzi `KafkaNodePool` pods preserve Strimzi's `fsGroup: 0` unless `security.omitFixedUidGid: true` or `podSecurityContext.fsGroup: null`; ClickHouse/Keeper `podTemplate.securityContext` stays unset to preserve Operator 0.0.7 defaults).
- Application containers and initContainers enforce `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]` (`web` adds `SETUID`/`SETGID` for `setpriv`; bundled `postgres-db`/`redis` keep `[CHOWN, DAC_OVERRIDE, FOWNER, SETUID, SETGID]`; `caddy-proxy` runs non-root UID `1000` on `:8080`, `admin off`, serving `/_caddy/health` (`200`) on both `:8080` and `:8081` for ALB/GKE health checks while blocking `/livestream/{metrics,served,stats/debug}`).
- **Pod Security Admission:** Compliant with Kubernetes PSS `baseline` out of the box. Under PSS `restricted`, only `web` (`SETUID`/`SETGID`), bundled `postgres-db`/`redis` (`gosu`/`su-exec` caps, eliminated in BYO mode), ClickHouse Operator's default pod spec, and Strimzi (enable `STRIMZI_POD_SECURITY_PROVIDER_CLASS: restricted` in [values-strimzi.yaml](values-strimzi.yaml)) require exceptions or operator configuration.
- Non-root workloads and verified initContainers set explicit numeric UID/GID (`security.omitFixedUidGid: true` omits fixed IDs on clusters with UID mutators such as OpenShift `restricted-v2`; dropping `SETUID`/`SETGID` on `web` also requires overriding `workloads.web.args` or granting `web` a dedicated SCC — see [values.yaml](values.yaml) for OpenShift SCC notes). Projected `runtime-secrets` use `0440` with `fsGroup` (or `0444` when `fsGroup` is unset).
- **Session Replay rasterizer (`recording-rasterizer`, opt-in `replicas: 0` by default):** Upstream `posthog-recording-rasterizer` is `linux/amd64`-only and runs Chromium with its native user-namespace sandbox (blocked under `Baseline` `RuntimeDefault` seccomp and Ubuntu 24.04 AppArmor). To keep the chart PSS `Baseline`-compliant and architecture-portable, `workloads.recording-rasterizer.replicas` defaults to `0`. To enable video export on `amd64` clusters: set `workloads.recording-rasterizer.replicas: 1` and configure either a node-level `Localhost` seccomp profile permitting user namespaces or container-scoped `workloads.recording-rasterizer.securityContext.seccompProfile.type: Unconfined` (keeps `wait-for-migration` under Pod-level `RuntimeDefault`). Because upstream refuses production startup without either `HTTPS_PROXY`/`HTTP_PROXY` or `RASTERIZER_USE_PROXY: 'false'`, the chart sets `RASTERIZER_USE_PROXY: 'false'` and `TMPDIR: /tmp` by default; multi-tenant or internet-exposed deployments rasterizing untrusted DOM content should either add an egress proxy sidecar (such as `smokescreen` via `workloads.recording-rasterizer.extraContainers` with `RASTERIZER_USE_PROXY: 'true'` and `HTTPS_PROXY`) or enforce cluster-level egress/IMDS blocking (`169.254.169.254` and non-required private CIDRs).

### Health Probes, gRPC & Day-2 Operations
- Workloads use native `httpGet`/`grpc`/`tcpSocket`/`exec` startup, readiness, and liveness probes with `timeoutSeconds < periodSeconds`, and traffic-serving Deployments use `lifecycle.preStop.sleep` (`5s`) before `SIGTERM`.
- `cymbal-resolution` exposes `cymbal-resolution-headless` for multi-replica gRPC discovery; gRPC Service ports declare `appProtocol: kubernetes.io/h2c` and HTTP/metrics ports declare `appProtocol: http`. PersonHog services use `ClusterIP` gRPC (`h2c`): when scaling `personhog-*` beyond 1 replica, prefer an L7 service mesh (e.g. Linkerd or Istio) for per-RPC load balancing across persistent HTTP/2 connections.
- On multi-node ClickHouse, replica `0-0-0` exclusively runs Kafka engine ingestion (`message_queue_disable_insertion=0`).
- All `posthog-node` workloads auto-derive `NODE_OPTIONS: --max-old-space-size=<MB>` at `60%` of `resources.limits.memory` (overridable via `workloads.<name>.env.NODE_OPTIONS`).
- **NetworkPolicy:** Intentionally omitted (and disabled in `values-strimzi.yaml` / `values-operator.yaml`); manage network isolation externally at the cluster/namespace level if required.
- **Backups & Major DB Upgrades:** PVCs, `KafkaTopic` CRs (`keepTopics: true`), completed migration Jobs, and generated Secrets carry `helm.sh/resource-policy: keep`. Back up PVCs together with `<release>-runtime` and `<release>-clickhouse-state` (Operator PVCs embed `<release>` in their names, so restore under the same release name). For ClickHouse + Keeper, prefer logical backups (`BACKUP DATABASE` / `clickhouse-backup`) or quiesced coordinated snapshots over uncoordinated live CSI PVC snapshots to avoid Keeper metadata divergence. Bundled `postgres-db` inherits the official image's versioned `PGDATA` (`/var/lib/postgresql/19/docker`) on `/var/lib/postgresql`, so upgrading `images.postgres` to a future major version (20+) fails closed until you migrate all bundled databases (`posthog`, `cyclotron_node`, `temporal`, `temporal_visibility`) via `pg_upgrade` or `pg_dumpall`/restore. Helm rollback cannot reverse database schema migrations.

## License

MIT License — see [LICENSE](LICENSE) and [UPSTREAM-LICENSE](UPSTREAM-LICENSE).
