#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

K8S_SCHEMA_SHA="0c4dd99d9873f7b4c2da24c008476f5841adbe2d"
K8S_SCHEMA_LOC="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/${K8S_SCHEMA_SHA}/{{ .NormalizedKubernetesVersion }}-standalone{{ .StrictSuffix }}/{{ .ResourceKind }}{{ .KindSuffix }}.json"

# Offline linting cannot discover the cluster's Kubernetes API endpoints.
# The documentation-only TEST-NET address is a disposable rendering input.
helm lint charts/multica-runtime-controller --strict \
  --set networkPolicy.blockKubernetesAPI=false \
  --set controller.storage.size=4Gi \
  --set controller.storage.maxBytes=1073741824 \
  --set 'nfs.trustedNodeCIDRs[0]=192.0.2.10/32'
helm lint charts/bark --strict
helm lint charts/bark --strict --set ingress.enabled=true --set ingress.host=bark.example.test
helm lint charts/magpie --strict
helm lint charts/posthog --strict --set siteUrl=https://posthog.example.test
for overlay in small medium large; do
  helm lint charts/posthog --strict \
    -f "charts/posthog/examples/values.${overlay}.yaml" \
    --set siteUrl=https://posthog.example.test
done
helm lint charts/openpanel --strict --set dashboardUrl=https://openpanel-admin.example.test
for overlay in small medium large; do
  helm lint charts/openpanel --strict \
    -f "charts/openpanel/examples/values.${overlay}.yaml" \
    --set dashboardUrl=https://openpanel-admin.example.test
done

# Validate rendered Kubernetes 1.32 core manifests strictly with kubeconform across all repo charts.
KUBECONFIG=/dev/null helm template bk charts/bark \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -summary
KUBECONFIG=/dev/null helm template bk charts/bark \
  --set ingress.enabled=true \
  --set ingress.className=nginx \
  --set ingress.host=bark.example.test \
  --set ingress.tlsSecretName=bark-tls \
  --set 'ingress.annotations.example\.test/key=value' \
  --set env.TZ=UTC \
  --set env.BARK_SERVER_URL_PREFIX=/bark \
  --set 'envFrom[0].secretRef.name=bark-auth' \
  --set 'imagePullSecrets[0].name=regcred' \
  --set persistence.enabled=false \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -summary
KUBECONFIG=/dev/null helm template mg charts/magpie \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -summary
KUBECONFIG=/dev/null helm template mr charts/multica-runtime-controller \
  --set networkPolicy.blockKubernetesAPI=false \
  --set controller.storage.size=4Gi \
  --set controller.storage.maxBytes=1073741824 \
  --set 'nfs.trustedNodeCIDRs[0]=192.0.2.10/32' \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -summary

# Validate rendered PostHog Kubernetes 1.32 core manifests (CRDs validated in tests/posthog/crds.rb).
CRD_SKIP="ClickHouseCluster,KeeperCluster,Kafka,KafkaNodePool,KafkaTopic,KafkaRebalance,ServiceMonitor,PodMonitor,HTTPRoute"
KUBECONFIG=/dev/null helm template ph charts/posthog --set siteUrl=https://posthog.example.test \
  --set etcd.defrag.enabled=true \
  --set metrics.exporters.enabled=true \
  --set ingress.enabled=true \
  --set ingress.host=posthog.example.test \
  --set ingress.tlsSecretName=posthog-tls \
  --set ingress.warehouseHttp.enabled=true \
  --set 'caddy-proxy.trustedProxyCIDRs[0]=10.0.0.0/8' \
  --set workloads.web.autoscaling.enabled=true \
  --set workloads.web.autoscaling.maxReplicas=4 \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -skip "$CRD_SKIP" -summary
for overlay in small medium large; do
  KUBECONFIG=/dev/null helm template ph charts/posthog \
    -f "charts/posthog/examples/values.${overlay}.yaml" \
    --set siteUrl=https://posthog.example.test \
    | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -skip "$CRD_SKIP" -summary
done

# Validate rendered OpenPanel Kubernetes 1.32 core manifests.
KUBECONFIG=/dev/null helm template op charts/openpanel \
  --set dashboardUrl=https://openpanel-admin.example.test \
  --set ingress.api.enabled=true \
  --set ingress.api.host=openpanel.example.test \
  --set ingress.dashboard.enabled=true \
  --set ingress.dashboard.host=openpanel-admin.example.test \
  --set metrics.exporters.enabled=true \
  --set metrics.serviceMonitor.enabled=true \
  --set features.splitEventWorker.enabled=true \
  --set 'caddy-proxy.trustedProxyCIDRs[0]=10.0.0.0/8' \
  | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -skip "$CRD_SKIP" -summary
for overlay in small medium large; do
  KUBECONFIG=/dev/null helm template op charts/openpanel \
    -f "charts/openpanel/examples/values.${overlay}.yaml" \
    --set dashboardUrl=https://openpanel-admin.example.test \
    | kubeconform -strict -kubernetes-version 1.32.0 -schema-location "$K8S_SCHEMA_LOC" -skip "$CRD_SKIP" -summary
done

ruby scripts/update-posthog-images.rb --check
ruby tests/posthog/credentials.rb
ruby tests/posthog/migrations.rb
ruby tests/posthog/scaling.rb
ruby tests/posthog/architecture.rb
ruby tests/posthog/crds.rb
