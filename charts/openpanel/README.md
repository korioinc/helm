# OpenPanel Helm Chart

Self-hosted [OpenPanel](https://github.com/Openpanel-dev/openpanel) v3 Helm chart for Kubernetes with **ClickHouse Operator `0.0.9`** and **Strimzi Kafka Operator `1.4.0`**.

A single dual-port `caddy-proxy` separates public SDK/API ingestion (`:80 -> :8080`, explicit allowlist, default-deny `404`) from the self-contained admin Dashboard (`:81 -> :8081`, UI + `/api/*`), so public API traffic never reaches `/metrics`, `/trpc`, or `/api/auth` regardless of Ingress controller.

## Architecture

```mermaid
flowchart TB
    SDK["SDK / Public Clients"] --> ApiIng["API Ingress (public)"]
    Admin["Admin Browser"] --> DashIng["Dashboard Ingress (internal)"]
    ApiIng --> C80["caddy-proxy :80 -> :8080<br/>allowlist (/track, /event, ...); others 404"]
    DashIng --> C81["caddy-proxy :81 -> :8081<br/>/api/* -> api, /* -> dashboard, /api/metrics -> 404"]
    C80 --> API["api (ROLE=api, :3000)"]
    C81 -->|"/api/* (strip /api)"| API
    C81 -->|"/*"| Dashboard["dashboard (Nitro SSR, :3000)"]
    Dashboard -->|"API_URL_SSR (http://api:3000)"| API

    API -->|"produce"| Kafka["Strimzi Kafka 4.4.0 (:9092)<br/>Kafka + KafkaNodePool + KafkaTopic"]
    Kafka -->|"consume"| Worker["worker (ROLE=worker, :3000)<br/>(+ optional event-worker)"]

    API --> PG["postgres-db (PostgreSQL 19.0)<br/>or external PG"]
    Worker --> PG
    API --> Redis["redis (noeviction)<br/>or external Redis"]
    Worker --> Redis
    API --> CH["ClickHouseCluster + KeeperCluster<br/>(ClickHouse 26.12.10.4)"]
    Worker --> CH

    Migrate["Migration Job (<release>-migrate-<hash8>)"] -->|"kafka -> ch -> pg -> prisma -> migrate-code"| CH
```

## Prerequisites

- Kubernetes 1.32+.
- **cert-manager**, **ClickHouse Operator `0.0.9`** ([values-operator.yaml](values-operator.yaml)), and **Strimzi `1.4.0`** ([values-strimzi.yaml](values-strimzi.yaml)) installed beforehand and watching the release namespace.
- OpenPanel v3 images (`3.40.5`): either build `apps/api/Dockerfile` & `apps/start/Dockerfile` from `Openpanel-dev/openpanel` into your registry, or provide `imagePullSecrets` for `docker.openpanel.dev`.

## Quick Install

```yaml
dashboardUrl: https://openpanel-admin.example.com

images:
  api: {repository: harbor.example.com/openpanel-api, tag: 3.40.5}
  dashboard: {repository: harbor.example.com/openpanel-dashboard, tag: 3.40.5}
imagePullSecrets:
  - name: registry-cred

ingress:
  api:
    enabled: true
    className: traefik
    host: openpanel.example.com
    tlsSecretName: example-tls
    annotations:
      traefik.ingress.kubernetes.io/router.entrypoints: websecure
      traefik.ingress.kubernetes.io/router.tls: "true"
  dashboard:
    enabled: true
    className: traefik
    host: openpanel-admin.example.com
    tlsSecretName: example-tls
    annotations:
      traefik.ingress.kubernetes.io/router.entrypoints: websecure
      traefik.ingress.kubernetes.io/router.middlewares: internal@file
      traefik.ingress.kubernetes.io/router.tls: "true"

caddy-proxy:
  trustedProxyCIDRs: ["10.42.0.0/21"]
```

```sh
helm repo add korioinc https://korioinc.github.io/helm
helm repo update
helm install openpanel korioinc/openpanel \
  --namespace tools-openpanel --create-namespace \
  -f values.yaml -f charts/openpanel/examples/values.small.yaml \
  --wait --timeout 60m
```

## Scaling & External Stores

- **ClickHouse (`0.0.9`):** `clickhouse.clustered: true` creates `Replicated*MergeTree` + `Distributed` tables even at `1x1` with `{installation}` macro. Memory limits auto-scale `max_memory_usage`, `mark_cache_size`, and external spill thresholds. `server.xml` enforces `background_pool_size * background_merges_mutations_concurrency_ratio >= 20` for ClickHouse 26.12 projection migrations. The migration job automatically reattaches any ClickHouse `MaterializedView` orphaned by `RENAME TABLE` migrations (such as `8-order-keys.ts`) before `api`/`worker` start.
- **Kafka (`Strimzi 1.4.0`):** Defaults to Kafka `4.4.0` (`4.4-IV2`), `compression.type: gzip` (validated against `gzip`/`producer`/`uncompressed` because OpenPanel's `kafkajs` client rejects `lz4`/`snappy`/`zstd`), `events` (`24` partitions, install-time fixed) and `events-dlq` (`1` partition). Set `kafka.controllers.replicas` (`1` or `3`) before first install; scale brokers with `kafka.brokers.replicas` + `kafka.cruiseControl.{enabled,autoRebalance}: true`.
- **Split Event Workers:** Set `features.splitEventWorker.enabled: true` to run a dedicated `event-worker` Deployment (`ENABLED_QUEUES=events`).
- **External PostgreSQL / Redis / Secrets:** Disable bundled stores via `postgres.enabled: false` / `redis.enabled: false`, or supply pre-created Secrets via `auth.existingSecret` and `clickhouse.existingStateSecret`.
- **Metrics:** Set `metrics.exporters.enabled: true` for ClickHouse/Keeper (`:9363`) and Kafka (`:9404`) endpoints, and `metrics.serviceMonitor.enabled: true` for Prometheus Operator CRs.
