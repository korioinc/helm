"""Prepare ClickHouse infrastructure only. PostHog owns its tables and history."""

import json
import os
import sys
import time
from http.client import HTTPException
from urllib.error import HTTPError, URLError
from urllib.request import ProxyHandler, Request, build_opener


def prepare(topology):
    opener = build_opener(ProxyHandler({}))
    deadline = time.monotonic() + topology['timeout_seconds']
    table_counts = {}
    for ordinal, host in enumerate(topology['hosts']):
        def query(sql):
            remaining = max(1.0, deadline - time.monotonic())
            req = Request(host, data=sql.encode(), headers={
                'X-ClickHouse-User': 'app', 'X-ClickHouse-Key': os.environ['CLICKHOUSE_APP_PASSWORD'],
            })
            with opener.open(req, timeout=min(30.0, remaining)) as response:
                return response.read().decode().strip()

        last_log = float('-inf')
        prepared = False
        while time.monotonic() < deadline:
            try:
                if not prepared:
                    if query("SELECT value FROM system.server_settings WHERE name = 'message_queue_disable_insertion'") != str(int(ordinal != 0)):
                        raise RuntimeError(f'{host}: queue ingestion must be enabled only on shard 0, replica 0')
                    query('CREATE DATABASE IF NOT EXISTS posthog ENGINE = Atomic')
                    if query("SELECT engine FROM system.databases WHERE name = 'posthog'") != 'Atomic':
                        raise RuntimeError(f'{host}: refusing to migrate a non-Atomic posthog database')
                    # Upstream migrations reference lazy system log tables, including crash_log.
                    query('SYSTEM FLUSH LOGS')
                    prepared = True
                # Count reachable nodes, not application tables or migration records.
                count = int(query("SELECT count() FROM clusterAllReplicas('posthog', system.clusters) WHERE cluster = 'posthog' AND is_local"))
                if count == len(topology['hosts']):
                    pending = int(query(
                        "SELECT count() FROM system.asynchronous_loader "
                        "WHERE status = 'PENDING' OR is_executing = 1 SETTINGS log_queries = 0"
                    ))
                    if pending > 0:
                        if time.monotonic() - last_log >= 30:
                            print(
                                f'{host}: waiting for ClickHouse async database loading ({pending} pending)',
                                file=sys.stderr,
                                flush=True,
                            )
                            last_log = time.monotonic()
                        time.sleep(min(2, max(0, deadline - time.monotonic())))
                        continue
                    if len(topology['hosts']) > 1:
                        table_counts[host] = int(query("SELECT count() FROM system.tables WHERE database = 'posthog'"))
                    break
                if time.monotonic() - last_log >= 30:
                    print(
                        f'{host}: waiting for ClickHouse cluster visibility ({count}/{len(topology["hosts"])} local replicas visible)',
                        file=sys.stderr,
                        flush=True,
                    )
                    last_log = time.monotonic()
            except HTTPError as exc:
                body = ''
                try:
                    if exc.fp is not None:
                        body = exc.read(1024).decode('utf-8', 'replace').strip()[:300]
                except (OSError, HTTPException):
                    pass
                finally:
                    exc.close()
                detail = f' ({body})' if body else ''
                if exc.code < 500 and exc.code not in (408, 429):
                    raise RuntimeError(f'{host}: ClickHouse infrastructure request failed: HTTP {exc.code}{detail}') from None
                if time.monotonic() - last_log >= 30:
                    print(f'{host}: waiting for ClickHouse readiness (HTTP {exc.code}{detail})', file=sys.stderr, flush=True)
                    last_log = time.monotonic()
            except (URLError, TimeoutError, OSError, HTTPException, ValueError) as exc:
                if time.monotonic() - last_log >= 30:
                    print(f'{host}: waiting for ClickHouse readiness ({type(exc).__name__}: {exc})', file=sys.stderr, flush=True)
                    last_log = time.monotonic()
            time.sleep(min(2, max(0, deadline - time.monotonic())))
        else:
            raise TimeoutError(f'{host}: ClickHouse infrastructure not ready before the initialization deadline')

    if len(topology['hosts']) > 1:
        counts = [table_counts.get(h, 0) for h in topology['hosts']]
        empty_members = [h for h in topology['hosts'] if table_counts.get(h, 0) == 0]
        if max(counts) >= 5 and empty_members:
            raise RuntimeError(
                f'ClickHouse live scale-out or PVC loss detected uninitialized empty member(s) {empty_members} '
                f'(0 tables in database posthog while initialized peers have up to {max(counts)}); '
                'initialize replicated table DDL on empty members before serving queries'
            )


if __name__ == '__main__':
    with open(sys.argv[1]) as stream:
        prepare(json.load(stream))
