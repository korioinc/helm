# Korio Helm Charts

Helm charts maintained by Korio for running services on Kubernetes.

## Install

Add the repository:

```sh
helm repo add korioinc https://korioinc.github.io/helm
helm repo update
```

| Chart | Description |
| --- | --- |
| [bark](https://github.com/korioinc/helm/tree/main/charts/bark) | Simple self-hosted Bark push notification server (`Finb/bark-server`) with persistent Bbolt storage and optional Ingress. |
| [magpie](https://github.com/korioinc/helm/tree/main/charts/magpie) | Magpie model gateway with a local management UI and persistent credentials. Defaults to `latest`; set `image.tag` in `values.yaml` (e.g. `"0.1.1275"`) to pin the application version. |
| [posthog](https://github.com/korioinc/helm/tree/main/charts/posthog) | Self-hosted PostHog with pinned official images, Strimzi-managed Kafka, and Operator-managed ClickHouse and Keeper. Configure images, storage, and ingress through values. |
| [openpanel](https://github.com/korioinc/helm/tree/main/charts/openpanel) | Self-hosted OpenPanel v3 with Strimzi-managed Apache Kafka, Operator-managed ClickHouse and Keeper, bundled PostgreSQL and Redis (or external BYO), and dual-port Caddy proxy for isolated public API and admin Dashboard Ingresses. |
| [multica-runtime-controller](https://github.com/korioinc/helm/tree/main/charts/multica-runtime-controller) | Run Multica agent tasks in dedicated Kubernetes Pods with shared workspace storage. |

Follow the chart's README for prerequisites, installation, provider configuration, and operations. Each chart includes its defaults in `values.yaml` and validation rules in `values.schema.json`.

## Publishing

Chart source lives in `main`. Increase the chart's `version` in `Chart.yaml` when publishing a change, then push to `main`. The release workflow lints the chart, publishes its package to GitHub Releases, updates `index.yaml` and site metadata on `gh-pages`, and builds GitHub Pages.

The workflow manages release tags, package URLs, and the repository index automatically.
