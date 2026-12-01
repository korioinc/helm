# Bark Helm chart

A minimal Helm chart for running a self-hosted [Bark](https://github.com/Finb/Bark) push notification server ([`Finb/bark-server`](https://github.com/Finb/bark-server)) on Kubernetes.

It uses the official multi-architecture `ghcr.io/finb/bark-server` image (`linux/amd64`, `linux/arm64`, `linux/arm`) and defaults to the version pinned in `Chart.yaml` (`appVersion`).

## Install

Install from the repository root:

```sh
helm upgrade --install bark ./charts/bark --namespace bark --create-namespace --wait
```

Or with an Ingress:

```sh
helm upgrade --install bark ./charts/bark \
  --namespace bark --create-namespace --wait \
  --set ingress.enabled=true \
  --set ingress.host=bark.example.com \
  --set ingress.tlsSecretName=bark-tls
```

Once published to the Helm repository, replace `./charts/bark` with `korioinc/bark`.

## Configuration

| Value | Default | Purpose |
| --- | --- | --- |
| `image.repository` | `ghcr.io/finb/bark-server` | Container image repository |
| `image.tag` | `""` | Image tag override; defaults to `Chart.yaml` `appVersion` |
| `image.digest` | `""` | Optional `sha256:...` digest (overrides `image.tag`) |
| `image.pullPolicy` | `IfNotPresent` | Image pull policy |
| `service.type` | `ClusterIP` | Kubernetes Service type (`ClusterIP`, `NodePort`, `LoadBalancer`) |
| `service.port` | `8080` | Service port forwarding to container port `8080` |
| `persistence.enabled` | `true` | Persist `/data` (Bbolt `bark.db`) on a PVC; `false` uses `emptyDir` |
| `persistence.existingClaim` | `""` | Reuse an existing PVC instead of creating one |
| `persistence.storageClass` | `""` | Storage class (`""` = cluster default, `"-"` = disable dynamic provisioning) |
| `persistence.size` | `1Gi` | Requested PVC size |
| `persistence.annotations` | `helm.sh/resource-policy: keep` | Annotations applied to the created PVC |
| `ingress.enabled` | `false` | Create an Ingress for the Bark server |
| `ingress.className` | `""` | Ingress class name |
| `ingress.host` | `""` | Hostname (required when `ingress.enabled: true`) |
| `ingress.annotations` | `{}` | Ingress annotations |
| `ingress.tlsSecretName` | `""` | Optional existing TLS Secret in the release namespace |
| `env` | `{}` | Extra environment variables (for example `TZ`, `BARK_SERVER_URL_PREFIX`, `BARK_SERVER_PROXY_HEADER`) |
| `envFrom` | `[]` | `envFrom` sources such as external Secrets for `BARK_SERVER_BASIC_AUTH_*` or `BARK_SERVER_DSN` |
| `resources` | `20m`/`32Mi` req, `200m`/`128Mi` lim | Container resource requests and limits |

## Runtime notes

- **Storage and updates**: Bark uses embedded Bbolt (`/data/bark.db`), which holds an exclusive file lock. The Deployment stays at `1` replica with `Recreate` updates, and created PVCs keep `helm.sh/resource-policy: keep` by default so registered device keys survive `helm uninstall`.
- **Security context**: The Pod runs as UID/GID `65532` (`fsGroup: 65532`) with a read-only root filesystem, `allowPrivilegeEscalation: false`, and all Linux capabilities dropped. The container executes `/usr/local/bin/bark-server` directly instead of upstream `/entrypoint.sh` (which writes `/etc/localtime` and `/etc/timezone` as root); Go reads `TZ` natively from the bundled `tzdata`.
- **Health checks**: Liveness and readiness probes call `GET /healthz` (or `<BARK_SERVER_URL_PREFIX>/healthz`), which bypasses `bark-server` Basic Auth.

## Verification

```sh
helm lint ./charts/bark --strict
helm template bark ./charts/bark --namespace bark
```

## Upstream evidence

Checked against [`Finb/bark-server` `v2.4.0`](https://github.com/Finb/bark-server/releases/tag/v2.4.0):

- [Dockerfile](https://github.com/Finb/bark-server/blob/v2.4.0/deploy/Dockerfile) and [entrypoint.sh](https://github.com/Finb/bark-server/blob/v2.4.0/deploy/entrypoint.sh)
- [CLI flags and environment variables (`main.go`)](https://github.com/Finb/bark-server/blob/v2.4.0/main.go)
- [Health check routes (`route_misc.go`)](https://github.com/Finb/bark-server/blob/v2.4.0/route_misc.go) and [Basic Auth bypass (`route_auth.go`)](https://github.com/Finb/bark-server/blob/v2.4.0/route_auth.go)
- [Bbolt storage (`database/bbolt.go`)](https://github.com/Finb/bark-server/blob/v2.4.0/database/bbolt.go)
