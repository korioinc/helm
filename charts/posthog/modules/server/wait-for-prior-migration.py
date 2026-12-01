"""Serialize overlapping helm upgrade migration Jobs using deterministic creation-order tie-breaking."""

import os
import sys
import time
import urllib.parse

from resource_status import list_snapshots


def _is_finished(job):
    for cond in ((job.get("status") or {}).get("conditions") or []):
        if cond.get("type") in ("Complete", "Failed") and cond.get("status") == "True":
            return True
    return False


def _project_job(job, current_name):
    meta = job.get("metadata") or {}
    name = meta.get("name", "")
    if not name:
        return None
    if name != current_name and _is_finished(job):
        return None
    status = job.get("status") or {}
    return {
        "metadata": {"name": name, "creationTimestamp": meta.get("creationTimestamp") or ""},
        "spec": {"suspend": bool((job.get("spec") or {}).get("suspend"))},
        "status": {
            "active": status.get("active") or 0,
            "terminating": status.get("terminating") or 0,
            "conditions": status.get("conditions") or [],
        },
    }


def wait_for_prior_migrations(api_url, namespace, release, timeout_seconds):
    current_name = os.environ.get("CURRENT_JOB_NAME", "").strip()
    if not current_name:
        raise RuntimeError("CURRENT_JOB_NAME environment variable is required to serialize migration Jobs")
    ns = urllib.parse.quote(namespace, safe="")
    selector = urllib.parse.quote(
        f"app.kubernetes.io/instance={release},app.kubernetes.io/component=migration",
        safe="",
    )
    url = f"{api_url}/apis/batch/v1/namespaces/{ns}/jobs?labelSelector={selector}"
    last_log = float("-inf")
    for listing in list_snapshots(
        url,
        "/var/run/posthog-operator",
        int(timeout_seconds),
        "prior migration Jobs",
        limit=50,
        project=lambda j: _project_job(j, current_name),
    ):
        items = listing.get("items") or []
        me = next((j for j in items if (j.get("metadata") or {}).get("name") == current_name), None)
        my_key = (
            ((me.get("metadata") or {}).get("creationTimestamp") or "") if me else "",
            current_name,
        )
        blocking = []
        for job in items:
            meta = job.get("metadata") or {}
            name = meta.get("name", "")
            if not name or name == current_name:
                continue
            if _is_finished(job):
                continue
            status = job.get("status") or {}
            if (job.get("spec") or {}).get("suspend") and (status.get("active") or 0) <= 0 and (status.get("terminating") or 0) <= 0:
                continue
            other_key = (meta.get("creationTimestamp") or "", name)
            # Only wait for strictly older Jobs (or any active peer if own metadata is not yet visible).
            if not my_key[0] or other_key < my_key:
                blocking.append(name)
        if not blocking:
            print(f"No prior active migration Jobs for release {release}", flush=True)
            return
        if time.monotonic() - last_log >= 30:
            print(
                f"Waiting for prior active migration Job(s) to finish: {', '.join(sorted(blocking))} "
                "(suspend or delete superseded Job(s) to unblock)",
                file=sys.stderr,
                flush=True,
            )
            last_log = time.monotonic()
    raise TimeoutError(f"Prior migration Jobs for release {release} did not finish within {timeout_seconds} seconds")


if __name__ == "__main__":
    wait_for_prior_migrations(*sys.argv[1:5])
