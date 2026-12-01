"""Wait for Strimzi Kafka and all expected KafkaTopic CRs to be Ready before migrations."""

import os
import time
from urllib.parse import quote

from resource_status import list_snapshots, resource_snapshots

DEFAULT_TOPICS_FILE = "/opt/posthog/topics.txt"


def load_expected_topics(path=DEFAULT_TOPICS_FILE):
    topics = set()
    with open(path, encoding="utf-8") as stream:
        for raw in stream:
            topic = raw.strip()
            if topic and not topic.startswith("#"):
                topics.add(topic.lower().replace("_", "-"))
    if not topics:
        raise RuntimeError(f"No expected Kafka topics found in {path}")
    return topics


def is_ready(resource):
    generation = (resource.get("metadata") or {}).get("generation")
    status = resource.get("status") or {}
    if generation is not None and status.get("observedGeneration") != generation:
        return False
    return any(
        c.get("type") == "Ready" and c.get("status") == "True"
        for c in (status.get("conditions") or [])
    )


def not_ready_reason(resource):
    conds = (resource.get("status") or {}).get("conditions") or []
    for c in conds:
        if (c.get("type") == "NotReady" and c.get("status") == "True") or (
            c.get("type") == "Ready" and c.get("status") == "False"
        ):
            reason = c.get("reason") or ""
            message = c.get("message") or ""
            if reason and message and reason not in message:
                return f"{reason}: {message}"
            return message or reason or c.get("type") or "NotReady"
    return "reconciling"


def wait_for_kafka(*, api_url=None, namespace=None, cluster_name=None, timeout_seconds=None, topics_file=None):
    api = api_url or os.environ["KUBE_API_URL"]
    raw_namespace = namespace or os.environ["RELEASE_NAMESPACE"]
    raw_cluster = cluster_name or os.environ["RELEASE_NAME"]
    timeout = int(timeout_seconds if timeout_seconds is not None else os.environ.get("INIT_TIMEOUT_SECONDS", "4800"))
    expected_topics = load_expected_topics(topics_file or os.environ.get("TOPICS_FILE", DEFAULT_TOPICS_FILE))

    ns = quote(raw_namespace, safe="")
    cluster = quote(raw_cluster, safe="")
    deadline = time.monotonic() + timeout

    kafka_url = f"{api}/apis/kafka.strimzi.io/v1/namespaces/{ns}/kafkas/{cluster}"
    last_kafka_state = None
    remaining = max(1, int(deadline - time.monotonic()))
    for kafka in resource_snapshots(kafka_url, "/var/run/posthog-operator", remaining, "Kafka cluster"):
        if is_ready(kafka):
            print(f"Kafka cluster {raw_cluster} is Ready", flush=True)
            break
        reason = not_ready_reason(kafka)
        if reason != last_kafka_state:
            print(f"Waiting for Kafka cluster {raw_cluster}: {reason}", flush=True)
            last_kafka_state = reason
    else:
        raise TimeoutError("Kafka cluster did not become Ready before the migration deadline")

    remaining = max(1, int(deadline - time.monotonic()))
    selector = quote(f"strimzi.io/cluster={raw_cluster},app.kubernetes.io/instance={raw_cluster}", safe="")
    topics_url = f"{api}/apis/kafka.strimzi.io/v1/namespaces/{ns}/kafkatopics?labelSelector={selector}"
    last_pending = None
    for topic_list in list_snapshots(topics_url, "/var/run/posthog-operator", remaining, "KafkaTopic list", limit=100):
        by_name = {
            (item.get("metadata") or {}).get("name"): item
            for item in (topic_list.get("items") or [])
            if (item.get("metadata") or {}).get("name")
        }
        missing = sorted(expected_topics - by_name.keys())
        pending = []
        for name in sorted(expected_topics & by_name.keys()):
            if not is_ready(by_name[name]):
                pending.append(f"{name} ({not_ready_reason(by_name[name])})")
        if not missing and not pending:
            print(f"All {len(expected_topics)} expected KafkaTopic CRs are Ready", flush=True)
            return
        parts = []
        if missing:
            parts.append(f"{len(missing)} missing: {', '.join(missing[:5])}")
        if pending:
            parts.append(f"{len(pending)} not ready: {', '.join(pending[:5])}")
        summary = f"Waiting on KafkaTopic CRs ({'; '.join(parts)})"
        if summary != last_pending:
            print(summary, flush=True)
            last_pending = summary
    raise TimeoutError("KafkaTopic CRs did not become Ready before the migration deadline")


if __name__ == "__main__":
    wait_for_kafka()
