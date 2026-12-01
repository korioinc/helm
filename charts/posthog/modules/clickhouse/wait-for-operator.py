"""Wait until the operator has finished the planned rollout before migrations."""

import json
import sys
import time

from resource_status import resource_snapshots


def wait_for_operator(topology):
    url = (
        f"{topology['api_url']}/apis/clickhouse.com/v1alpha1/namespaces/"
        f"{topology['namespace']}/clickhouseclusters/{topology['cluster_name']}"
    )
    shards, replicas = topology["shards"], topology["replicas"]
    expected = shards * replicas
    expected_posthog_image = topology.get("posthog_image")
    required = ("Healthy", "ConfigurationInSync", "VersionInSync", "ClusterSizeAligned")
    last_log = float("-inf")
    for cluster in resource_snapshots(
        url, "/var/run/posthog-operator", topology["timeout_seconds"], "ClickHouse operator status"
    ):
        generation = (cluster.get("metadata") or {}).get("generation")
        has_gen = generation is not None
        status = cluster.get("status") or {}
        conditions = {c["type"]: c for c in (status.get("conditions") or []) if "type" in c}
        invalid = conditions.get("SpecValid", {})
        if has_gen and invalid.get("observedGeneration") == generation and invalid.get("status") == "False":
            reason = invalid.get("reason") or ""
            message = invalid.get("message") or ""
            detail = ": ".join(part for part in (reason, message) if part)
            suffix = f" ({detail})" if detail else ""
            raise RuntimeError(f"ClickHouse operator rejected the cluster configuration{suffix}")
        settled = has_gen and all(
            conditions.get(name, {}).get("status") == "True"
            and conditions[name].get("observedGeneration") == generation
            for name in required
        )
        ready = status.get("readyReplicas") or 0
        spec = cluster.get("spec") or {}
        init_containers = (spec.get("podTemplate") or {}).get("initContainers") or []
        asset_image = next(
            (c.get("image") for c in init_containers if isinstance(c, dict) and c.get("name") == "copy-posthog-assets"),
            None,
        )
        image_aligned = (not expected_posthog_image) or (asset_image == expected_posthog_image)
        if (
            settled
            and status.get("observedGeneration") == generation
            and ready == expected
            and spec.get("replicas") == replicas
            and spec.get("shards") == shards
            and image_aligned
        ):
            print(f"ClickHouse operator rollout completed: {shards} shard(s), {replicas} replica(s) per shard", flush=True)
            return
        if time.monotonic() - last_log >= 30:
            summary = ", ".join(
                f"{name}={conditions.get(name, {}).get('status', 'Unknown')}"
                for name in required
            )
            image_note = (
                f", copy-posthog-assets={asset_image or 'missing'} (want {expected_posthog_image})"
                if not image_aligned
                else ""
            )
            scale_note = (
                " (if scaling out or replacing a PVC, initialize replicated table DDL on empty members)"
                if has_gen and status.get("observedGeneration") == generation and image_aligned and 0 < ready < expected
                else ""
            )
            print(
                f"Waiting for ClickHouseCluster {topology['cluster_name']}: "
                f"readyReplicas={ready}/{expected}, {summary}{image_note}{scale_note}",
                file=sys.stderr,
                flush=True,
            )
            last_log = time.monotonic()
    raise TimeoutError("ClickHouse operator did not finish its rollout before the initialization deadline")


if __name__ == "__main__":
    with open(sys.argv[1]) as stream:
        wait_for_operator(json.load(stream))
