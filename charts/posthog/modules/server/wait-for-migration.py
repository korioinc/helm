"""Wait for the migration Job; never start against a failed migration."""

import sys
import time
from urllib.parse import quote

from resource_status import resource_snapshots


def wait_for_migration(api_url: str, namespace: str, job_name: str, timeout: int) -> None:
    url = f"{api_url}/apis/batch/v1/namespaces/{quote(namespace, safe='')}/jobs/{quote(job_name, safe='')}"
    last_log = float("-inf")
    for job in resource_snapshots(url, "/var/run/posthog-migration", timeout, "migration Job"):
        status = job.get("status") or {}
        conditions = status.get("conditions") or []
        if any(c.get("type") == "Failed" and c.get("status") == "True" for c in conditions):
            raise RuntimeError(f"Migration Job {job_name} failed; inspect its Pod logs before retrying")
        if any(c.get("type") == "Complete" and c.get("status") == "True" for c in conditions):
            print(f"Migration Job {job_name} completed", flush=True)
            return
        if time.monotonic() - last_log >= 30:
            print(
                f"Waiting for migration Job {job_name}: active={status.get('active', 0)}, failed={status.get('failed', 0)}",
                file=sys.stderr,
                flush=True,
            )
            last_log = time.monotonic()
    raise TimeoutError(f"Migration Job {job_name} did not complete within {timeout}s")


if __name__ == "__main__":
    wait_for_migration(sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]))
