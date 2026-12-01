"""Run ClickHouse migrations with replica-safe DDL serialization and Code 517 retry.

Mounted only into the migrate-clickhouse initContainer on multi-node ClickHouse
topologies (shards * replicas > 1). Upstream PostHog migrations that omit
is_alter_on_replicated_table=True fan out ALTER TABLE concurrently across all
replicas of a shard via ThreadPoolExecutor, hitting ClickHouse CANNOT_ASSIGN_ALTER
(Code: 517) deterministically on fresh multi-replica installs.
"""

import functools
import inspect
import os
import sys

_cwd = os.getcwd()
if not sys.path or sys.path[0] != _cwd:
    sys.path.insert(0, _cwd)

import django
from django.core.management import call_command

os.environ.setdefault("DJANGO_SETTINGS_MODULE", "posthog.settings")
django.setup()

from clickhouse_driver.errors import ServerException
from posthog.clickhouse.client import migration_tools
from posthog.clickhouse.client.connection import ClickHouseUser
from posthog.clickhouse.cluster import ClickhouseCluster, RetryPolicy, get_cluster
from posthog.settings.data_stores import (
    CLICKHOUSE_CLUSTER,
    CLICKHOUSE_MIGRATIONS_CLUSTER,
    CLICKHOUSE_MIGRATIONS_HOST,
    CLICKHOUSE_SATELLITE_CLUSTERS,
)


_RETRYABLE_CODES = frozenset({159, 341, 517, 999})


def _is_retryable_server_error(exc: Exception) -> bool:
    return isinstance(exc, ServerException) and exc.code in _RETRYABLE_CODES


def install_replica_safe_migration_hooks() -> None:
    orig_map_hosts = getattr(ClickhouseCluster, "map_hosts_by_roles", None)
    orig_get_cluster = getattr(migration_tools, "get_migrations_cluster", None)
    if orig_map_hosts is None or orig_get_cluster is None:
        raise RuntimeError(
            "Upstream PostHog ClickHouse migration internals changed; "
            "update modules/clickhouse/migrate.py for this image tag"
        )
    if getattr(orig_map_hosts, "_replica_safe", False) and getattr(
        orig_get_cluster, "_replica_safe", False
    ):
        return

    sig = inspect.signature(orig_map_hosts)
    if "concurrency" not in sig.parameters:
        raise RuntimeError(
            "ClickhouseCluster.map_hosts_by_roles no longer accepts 'concurrency'; "
            "update modules/clickhouse/migrate.py for this image tag"
        )

    retry_policy = RetryPolicy(
        max_attempts=10,
        delay=lambda attempt: min(5.0, 0.5 * max(1, attempt)),
        exceptions=_is_retryable_server_error,
    )

    @functools.wraps(orig_map_hosts)
    def serialized_map_hosts(*args, **kwargs):
        bound = sig.bind(*args, **kwargs)
        if bound.arguments.get("concurrency") is None:
            bound.arguments["concurrency"] = 1
        return orig_map_hosts(*bound.args, **bound.kwargs)

    @functools.cache
    def get_migrations_cluster():
        return get_cluster(
            host=CLICKHOUSE_MIGRATIONS_HOST,
            cluster=CLICKHOUSE_MIGRATIONS_CLUSTER,
            data_cluster=CLICKHOUSE_CLUSTER,
            satellite_clusters=CLICKHOUSE_SATELLITE_CLUSTERS or None,
            ch_user=ClickHouseUser.MIGRATIONS,
            client_settings={"alter_sync": "2"},
            retry_policy=retry_policy,
        )

    serialized_map_hosts._replica_safe = True
    get_migrations_cluster._replica_safe = True
    ClickhouseCluster.map_hosts_by_roles = serialized_map_hosts
    migration_tools.get_migrations_cluster = get_migrations_cluster


def main(argv: list[str]) -> None:
    allowed = {"--sync-replicated-schema"}
    unknown = [arg for arg in argv if arg not in allowed]
    if unknown:
        raise ValueError(f"Unsupported arguments for migrate-clickhouse.py: {', '.join(unknown)}")
    install_replica_safe_migration_hooks()
    call_command("migrate_clickhouse")
    if "--sync-replicated-schema" in argv:
        call_command("sync_replicated_schema")


if __name__ == "__main__":
    main(sys.argv[1:])
