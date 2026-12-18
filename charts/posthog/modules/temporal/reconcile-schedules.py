"""Idempotently reconcile PostHog Temporal schedules for self-hosted deployments."""
import asyncio
import importlib
import os
import sys
import time

CORE_SCHEDULES = (
    ("posthog.temporal.alerts.schedule", "create_schedule_due_alert_checks_schedule"),
    ("posthog.temporal.alerts.schedule", "create_cleanup_alert_checks_schedule"),
    ("products.alerts_platform.backend.temporal.schedule", "create_alerts_platform_tick_schedule"),
    ("products.alerts_platform.backend.temporal.schedule", "create_alerts_platform_expired_holds_schedule"),
    ("products.alerts_platform.backend.temporal.schedule", "create_alerts_platform_inventory_schedule"),
    ("products.alerts_platform.backend.temporal.schedule", "create_alerts_platform_registrar_schedule"),
    ("products.experiments.backend.temporal.timeseries.schedule", "create_experiment_regular_metrics_schedules"),
    ("products.experiments.backend.temporal.timeseries.schedule", "create_experiment_saved_metrics_schedules"),
    ("posthog.temporal.health_checks.schedule", "create_health_check_schedules"),
    ("products.subscriptions.backend.temporal.schedule", "create_schedule_all_subscriptions_schedule"),
    ("products.data_quality.backend.temporal.schedule", "create_cleanup_data_quality_check_runs_schedule"),
    ("products.data_quality.backend.temporal.schedule", "create_reconcile_metric_schedules_schedule"),
    ("products.product_analytics.backend.temporal.schedule", "create_upgrade_queries_schedule"),
    ("posthog.temporal.schedule", "cleanup_retired_logs_alert_check_schedule"),
    ("posthog.temporal.schedule", "cleanup_purge_deleted_recording_metadata_schedule"),
)

FEATURE_SCHEDULES = (
    (
        "FEATURE_DATA_WAREHOUSE",
        (
            (
                "posthog.temporal.warehouse_sources_queue_partition_management.schedule",
                "create_warehouse_sources_queue_partition_management_schedule",
                "warehouse-sources-queue-partition-management-schedule",
            ),
        ),
    ),
    (
        "FEATURE_LOGS_METRICS_TRACES",
        (
            (
                "products.metrics.backend.temporal.recording_rules",
                "create_metrics_recording_rules_schedule",
                "metrics-recording-rules-schedule",
            ),
        ),
    ),
    (
        "FEATURE_SESSION_REPLAY",
        (
            (
                "products.session_replay.backend.temporal.schedules",
                "create_count_all_playlists_schedule",
                "count-all-playlists-schedule",
            ),
            (
                "products.session_replay.backend.temporal.schedules",
                "create_enforce_max_replay_retention_schedule",
                "enforce-max-replay-retention-schedule",
            ),
        ),
    ),
    (
        "FEATURE_ERROR_TRACKING",
        (
            (
                "posthog.temporal.schedule",
                "create_error_tracking_recommendations_refresh_schedule",
                "error-tracking-recommendations-refresh-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.auto_resolve.schedule",
                "create_error_tracking_auto_resolve_schedules",
                "error-tracking-auto-resolve-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.built_in_filters_refresh.schedule",
                "create_error_tracking_built_in_filters_refresh_schedule",
                "error-tracking-built-in-filters-refresh-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.tag_rule_sweep.schedule",
                "create_error_tracking_tag_rule_sweep_schedule",
                "error-tracking-tag-rule-sweep-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.symbol_set_cleanup.schedule",
                "create_error_tracking_symbol_set_cleanup_schedule",
                "error-tracking-symbol-set-cleanup-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.spike_event_cleanup.schedule",
                "create_error_tracking_spike_event_cleanup_schedule",
                "error-tracking-spike-event-cleanup-schedule",
            ),
            (
                "products.error_tracking.backend.temporal.issue_change_cleanup.schedule",
                "create_error_tracking_issue_change_cleanup_schedule",
                "error-tracking-issue-change-cleanup-schedule",
            ),
        ),
    ),
)


def _is_truthy(raw):
    return (raw or "").strip().lower() in ("1", "true", "yes", "on")


def _select_schedules(mode):
    if mode == "all":
        from posthog.temporal.schedule import combined_registration, schedules

        return [*schedules, *combined_registration().schedules]
    if mode != "self-hosted":
        raise ValueError(f"Unsupported TEMPORAL_SCHEDULES_MODE={mode!r}")

    specs = list(CORE_SCHEDULES)
    for env_key, group_specs in FEATURE_SCHEDULES:
        if _is_truthy(os.environ.get(env_key)):
            specs.extend((mod_name, func_name) for mod_name, func_name, _schedule_id in group_specs)

    return [getattr(importlib.import_module(mod_name), func_name) for mod_name, func_name in specs]


def _select_disabled_schedule_ids(mode):
    if mode != "self-hosted":
        return []

    disabled = []
    for env_key, group_specs in FEATURE_SCHEDULES:
        if not _is_truthy(os.environ.get(env_key)):
            disabled.extend(schedule_id for _mod_name, _func_name, schedule_id in group_specs)
    return disabled


def _format_search_attribute_specs(attributes):
    import temporalio.api.enums.v1 as enums

    return ", ".join(
        f"{key.name} ({enums.IndexedValueType.Name(int(key.indexed_value_type))})" for key in attributes
    )


async def _reconcile_search_attributes(client, namespace, strict):
    import temporalio.api.operatorservice.v1 as ops
    from posthog.temporal.common.search_attributes import POSTHOG_SEARCH_ATTRIBUTES
    from temporalio.service import RPCError, RPCStatusCode

    # AddSearchAttributes rejects the whole batch atomically if any key already exists,
    # so re-list and retry remaining keys when concurrent initialization triggers ALREADY_EXISTS.
    max_attempts = len(POSTHOG_SEARCH_ATTRIBUTES) + 1
    for attempt in range(max_attempts):
        try:
            resp = await client.operator_service.list_search_attributes(
                ops.ListSearchAttributesRequest(namespace=namespace)
            )
        except RPCError as exc:
            if not strict and exc.status in (RPCStatusCode.PERMISSION_DENIED, RPCStatusCode.UNIMPLEMENTED):
                print(
                    "WARNING: External Temporal does not permit OperatorService.ListSearchAttributes "
                    f"({exc.status.name}); ensure PostHog custom search attributes are pre-registered: "
                    f"{_format_search_attribute_specs(POSTHOG_SEARCH_ATTRIBUTES)}",
                    flush=True,
                )
                return
            raise

        existing = set(resp.custom_attributes.keys())
        missing = [key for key in POSTHOG_SEARCH_ATTRIBUTES if key.name not in existing]
        if not missing:
            print("All PostHog Temporal search attributes already registered", flush=True)
            return

        to_register = {key.name: int(key.indexed_value_type) for key in missing}
        try:
            await client.operator_service.add_search_attributes(
                ops.AddSearchAttributesRequest(namespace=namespace, search_attributes=to_register)
            )
        except RPCError as exc:
            if exc.status == RPCStatusCode.ALREADY_EXISTS:
                if attempt + 1 < max_attempts:
                    await asyncio.sleep(min(0.5 * (attempt + 1), 2.0))
                    continue
                raise
            if not strict and exc.status in (RPCStatusCode.PERMISSION_DENIED, RPCStatusCode.UNIMPLEMENTED):
                print(
                    "WARNING: External Temporal rejected OperatorService.AddSearchAttributes "
                    f"({exc.status.name}); pre-register missing custom search attribute(s) via Temporal UI/CLI: "
                    f"{_format_search_attribute_specs(missing)}",
                    flush=True,
                )
                return
            raise

        print(
            f"Registered {len(to_register)} PostHog Temporal search attribute(s): {', '.join(sorted(to_register))}",
            flush=True,
        )
        return


async def _connect_with_retry(timeout_seconds):
    from django.conf import settings as django_settings
    from posthog.temporal.common.client import connect
    from temporalio.api.workflowservice.v1 import DescribeNamespaceRequest

    deadline = time.monotonic() + timeout_seconds
    last_log = float("-inf")
    while True:
        try:
            client = await connect(
                django_settings.TEMPORAL_HOST,
                django_settings.TEMPORAL_PORT,
                django_settings.TEMPORAL_NAMESPACE,
                django_settings.TEMPORAL_CLIENT_CERT,
                django_settings.TEMPORAL_CLIENT_KEY,
            )
            await client.workflow_service.describe_namespace(
                DescribeNamespaceRequest(namespace=django_settings.TEMPORAL_NAMESPACE)
            )
            return client
        except Exception as exc:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"Timed out waiting for Temporal after {timeout_seconds}s: {exc}") from exc
            if time.monotonic() - last_log >= 30:
                print(
                    f"Waiting for Temporal {django_settings.TEMPORAL_HOST}:{django_settings.TEMPORAL_PORT}: "
                    f"{type(exc).__name__}: {exc}",
                    flush=True,
                )
                last_log = time.monotonic()
            await asyncio.sleep(min(2.0, max(0.1, remaining)))


async def _reconcile_one(fn, client):
    from temporalio.client import ScheduleAlreadyRunningError

    try:
        await fn(client)
    except ScheduleAlreadyRunningError:
        pass


async def _delete_one(schedule_id, client):
    from temporalio.service import RPCError, RPCStatusCode

    try:
        await client.get_schedule_handle(schedule_id).delete()
        return True
    except RPCError as exc:
        if exc.status == RPCStatusCode.NOT_FOUND:
            return False
        raise


async def _run():
    mode = os.environ.get("TEMPORAL_SCHEDULES_MODE", "self-hosted").strip()
    if mode == "disabled":
        print("Temporal schedule reconciliation disabled", flush=True)
        return

    for path in (os.getcwd(), "/code"):
        if path and os.path.isdir(path) and path not in sys.path:
            sys.path.insert(0, path)

    import django

    os.environ.setdefault("DJANGO_SETTINGS_MODULE", "posthog.settings")
    django.setup()

    from django.conf import settings as django_settings

    timeout_seconds = int(os.environ.get("INIT_TIMEOUT_SECONDS", "300"))
    strict_sa = _is_truthy(os.environ.get("TEMPORAL_SEARCH_ATTRIBUTES_STRICT", "true"))
    schedule_fns = _select_schedules(mode)
    disabled_ids = _select_disabled_schedule_ids(mode)
    client = await _connect_with_retry(timeout_seconds)
    await _reconcile_search_attributes(client, django_settings.TEMPORAL_NAMESPACE, strict_sa)
    async with asyncio.TaskGroup() as tg:
        for fn in schedule_fns:
            tg.create_task(_reconcile_one(fn, client))
    if disabled_ids:
        async with asyncio.TaskGroup() as tg:
            delete_tasks = [tg.create_task(_delete_one(sid, client)) for sid in disabled_ids]
        removed = sum(1 for task in delete_tasks if task.result())
        if removed > 0:
            print(f"Removed {removed} stale disabled-feature Temporal schedule(s)", flush=True)
    print(f"Reconciled {len(schedule_fns)} Temporal schedule registration(s) (mode={mode})", flush=True)


def main():
    asyncio.run(_run())


if __name__ == "__main__":
    main()
