"""Behavioral unit tests for PostHog chart bootstrap, readiness-wait, and migration Python scripts.

Invoked by tests/posthog/migrations.rb with a JSON fixture on stdin containing the rendered
ConfigMap scripts, ClickHouse topology/CR, and KafkaTopic names.
"""
import base64 as _b64
import http.client
import io
import json
import sys
import tempfile
import time
import types
import urllib.error
from pathlib import Path
from unittest.mock import patch
from urllib.parse import urlparse


def step_mono(step=12.0):
    t = [0.0]

    def _next():
        t[0] += step
        return t[0]

    return _next


def test_clickhouse_operator_waiter(data, topo):
    # 1) ClickHouse operator waiter (happy path, stale image wait, SpecValid surfacing, missing generation, and scale-out DDL hint)
    ch_ns = {'__name__': 'test_ch'}
    exec(compile(data['wait_ch'], '<wait-for-operator>', 'exec'), ch_ns)
    cluster = data['cluster']
    cluster['metadata']['generation'] = 3
    cluster['status'] = {
        'observedGeneration': 3,
        'readyReplicas': 4,
        'conditions': [{'type': t, 'status': 'True', 'observedGeneration': 3}
                       for t in ('Healthy', 'ConfigurationInSync', 'VersionInSync', 'ClusterSizeAligned')]
    }
    ch_ns['resource_snapshots'] = lambda *args: iter([cluster])
    ch_ns['wait_for_operator'](topo)

    # PostHog image.tag upgrade race: wait_for_operator must NOT exit early when ClickHouseCluster still carries a stale copy-posthog-assets image.
    stale_img_cluster = json.loads(json.dumps(cluster))
    for ic in stale_img_cluster['spec']['podTemplate']['initContainers']:
        if ic['name'] == 'copy-posthog-assets':
            ic['image'] = 'posthog/posthog:stale-v1'
    stale_err = io.StringIO()
    ch_ns['resource_snapshots'] = lambda *args: iter([stale_img_cluster])
    with patch('sys.stderr', stale_err):
        try:
            ch_ns['wait_for_operator'](topo)
        except TimeoutError:
            assert 'copy-posthog-assets=posthog/posthog:stale-v1' in stale_err.getvalue()
        else:
            raise AssertionError('wait_for_operator must keep waiting while copy-posthog-assets image is stale')
    ch_ns['resource_snapshots'] = lambda *args: iter([stale_img_cluster, cluster])
    ch_ns['wait_for_operator'](topo)

    invalid_cluster = json.loads(json.dumps(cluster))
    invalid_cluster['status']['conditions'].append({'type': 'SpecValid', 'status': 'False', 'observedGeneration': 3, 'reason': 'BadConfig', 'message': 'invalid shard'})
    ch_ns['resource_snapshots'] = lambda *args: iter([invalid_cluster])
    try:
        ch_ns['wait_for_operator'](topo)
    except RuntimeError as exc:
        assert 'BadConfig: invalid shard' in str(exc)
    else:
        raise AssertionError('wait_for_operator must surface SpecValid reason/message')

    # Partial readiness after observedGeneration aligns logs an actionable scale-out DDL reminder.
    scaleout_cluster = json.loads(json.dumps(cluster))
    scaleout_cluster['status']['readyReplicas'] = 2
    scaleout_cluster['status']['conditions'] = [
        {'type': 'ClusterSizeAligned', 'status': 'True', 'observedGeneration': 3},
        {'type': 'Healthy', 'status': 'False', 'observedGeneration': 3},
        {'type': 'ConfigurationInSync', 'status': 'False', 'observedGeneration': 3},
        {'type': 'VersionInSync', 'status': 'False', 'observedGeneration': 3},
    ]
    scale_err = io.StringIO()
    ch_ns['resource_snapshots'] = lambda *args: iter([scaleout_cluster])
    with patch('sys.stderr', scale_err):
        try:
            ch_ns['wait_for_operator'](topo)
        except TimeoutError:
            assert 'initialize replicated table DDL' in scale_err.getvalue()
        else:
            raise AssertionError('wait_for_operator must not succeed when readyReplicas < expected')

    # Missing metadata.generation with empty status must NOT match None == None.
    no_gen_cluster = {'metadata': {}, 'spec': {'shards': 2, 'replicas': 2}, 'status': {}}
    ch_ns['resource_snapshots'] = lambda *args: iter([no_gen_cluster])
    try:
        ch_ns['wait_for_operator'](topo)
    except TimeoutError:
        pass
    else:
        raise AssertionError('wait_for_operator must not succeed when metadata.generation is None')


def test_kafka_waiter(data):
    # 2) Kafka + KafkaTopic waiter MUST NOT succeed on partial topic list and must surface Strimzi UTO Ready=False reasons
    kf_ns = {'__name__': 'test_kafka'}
    exec(compile(data['wait_kafka'], '<wait-for-kafka>', 'exec'), kf_ns)
    uto_fail = {'status': {'conditions': [{'type': 'Ready', 'status': 'False', 'reason': 'PartitionDecreaseException', 'message': 'cannot shrink partitions'}]}}
    assert 'PartitionDecreaseException' in kf_ns['not_ready_reason'](uto_fail) and 'cannot shrink partitions' in kf_ns['not_ready_reason'](uto_fail)
    assert kf_ns['not_ready_reason']({'status': {'conditions': None}}) == 'reconciling'
    expected_topics = [
        line.strip() for line in data['topics_txt'].splitlines()
        if line.strip() and not line.strip().startswith('#')
    ]
    assert len(expected_topics) > 1
    with tempfile.TemporaryDirectory() as tmp:
        topics_path = Path(tmp) / 'topics.txt'
        topics_path.write_text(data['topics_txt'], encoding='utf-8')
        assert len(kf_ns['load_expected_topics'](str(topics_path))) == len(expected_topics)
        kf_kwargs = {
            'api_url': 'https://api.test',
            'namespace': 'tools-posthog',
            'cluster_name': 'test',
            'timeout_seconds': 300,
            'topics_file': str(topics_path),
        }
        kf_ns['resource_snapshots'] = lambda *args, **kw: iter([{'metadata': {'generation': 2}, 'status': {'observedGeneration': 2, 'conditions': [{'type': 'Ready', 'status': 'True'}]}}])
        kf_ns['list_snapshots'] = lambda *args, **kw: iter([{'items': [
            {'metadata': {'name': 'clickhouse-events-json', 'generation': 1}, 'status': {'observedGeneration': 1, 'conditions': [{'type': 'Ready', 'status': 'True'}]}},
        ]}])
        try:
            kf_ns['wait_for_kafka'](**kf_kwargs)
        except TimeoutError:
            pass
        else:
            raise AssertionError(f'wait_for_kafka succeeded with only 1 of {len(expected_topics)} topics present')

        kf_ns['list_snapshots'] = lambda *args, **kw: iter([{'items': [
            {'metadata': {'name': name, 'generation': 1}, 'status': {'observedGeneration': 1, 'conditions': [{'type': 'Ready', 'status': 'True'}]}}
            for name in data['topic_names']
        ]}])
        kf_ns['wait_for_kafka'](**kf_kwargs)



def test_clickhouse_bootstrap(data, topo):
    # 3) ClickHouse bootstrap script across 2x2 (transient ValueError retry + empty-replica scale-out detection)
    single_topo = dict(topo, shards=1, replicas=1, hosts=[topo['hosts'][0]])
    bs_ns = {'__name__': 'test_bs'}
    exec(compile(data['ch_bootstrap'], '<bootstrap>', 'exec'), bs_ns)
    seen = []
    bad_count_once = [True]

    def respond(req, timeout):
        host = urlparse(req.full_url).hostname
        sql = req.data.decode()
        ordinal = 0 if '-0-0-0.' in host else 1
        answers = {
            "SELECT value FROM system.server_settings WHERE name = 'message_queue_disable_insertion'": str(ordinal),
            'CREATE DATABASE IF NOT EXISTS posthog ENGINE = Atomic': '',
            "SELECT engine FROM system.databases WHERE name = 'posthog'": 'Atomic',
            'SYSTEM FLUSH LOGS': '',
            "SELECT count() FROM clusterAllReplicas('posthog', system.clusters) WHERE cluster = 'posthog' AND is_local": '4',
            "SELECT count() FROM system.tables WHERE database = 'posthog'": '0',
            "SELECT count() FROM system.asynchronous_loader WHERE status = 'PENDING' OR is_executing = 1 SETTINGS log_queries = 0": '0',
        }
        seen.append(host)
        if sql.startswith("SELECT count() FROM clusterAllReplicas") and bad_count_once[0]:
            bad_count_once[0] = False
            return io.BytesIO(b'not-an-int')
        return io.BytesIO(answers[sql].encode())

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond), patch('time.sleep'):
        bs_ns['prepare'](topo)
    assert len(set(seen)) == 4 and not bad_count_once[0]

    # bootstrap.py: one-time per-host prep (no repeated SYSTEM FLUSH LOGS on count mismatch), visibility logging, HTTP 408 retry, and HTTP 500 body surfacing.
    two_host_topo = dict(topo, hosts=topo['hosts'][:2], timeout_seconds=5000)
    t_val = [100.0]

    def fake_mono():
        t_val[0] += 35.0
        return t_val[0]

    flush_calls = [0]
    step = [0]
    err_buf = io.StringIO()

    def respond_r9_two(req, timeout):
        host = urlparse(req.full_url).hostname
        ordinal = 0 if '-0-0-0.' in host else 1
        sql = req.data.decode()
        if sql == 'SYSTEM FLUSH LOGS':
            flush_calls[0] += 1
            return io.BytesIO(b'')
        if sql == 'CREATE DATABASE IF NOT EXISTS posthog ENGINE = Atomic':
            return io.BytesIO(b'')
        if sql == "SELECT engine FROM system.databases WHERE name = 'posthog'":
            return io.BytesIO(b'Atomic')
        if sql == "SELECT value FROM system.server_settings WHERE name = 'message_queue_disable_insertion'":
            return io.BytesIO(str(ordinal).encode())
        if sql.startswith("SELECT count() FROM clusterAllReplicas"):
            if ordinal == 0:
                step[0] += 1
                if step[0] == 1:
                    raise urllib.error.HTTPError(req.full_url, 500, 'Internal Server Error', {}, io.BytesIO(b'Code: 210. NetException'))
                if step[0] == 2:
                    raise urllib.error.HTTPError(req.full_url, 408, 'Request Timeout', {}, io.BytesIO(b'timeout'))
                if step[0] == 3:
                    class TruncatedBody:
                        def read(self, n=-1):
                            raise http.client.IncompleteRead(b'part')

                        def close(self):
                            pass

                    raise urllib.error.HTTPError(req.full_url, 502, 'Bad Gateway', {}, TruncatedBody())
                if step[0] == 4:
                    return io.BytesIO(b'1')
            return io.BytesIO(b'2')
        return io.BytesIO(b'0')

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_r9_two), patch('time.sleep'), patch.object(bs_ns['time'], 'monotonic', side_effect=fake_mono), patch('sys.stderr', err_buf):
        bs_ns['prepare'](two_host_topo)
    stderr_text = err_buf.getvalue()
    assert flush_calls[0] == 2, f'expected exactly 1 SYSTEM FLUSH LOGS per host (2 total), got {flush_calls[0]}'
    assert 'Code: 210. NetException' in stderr_text, f'HTTP 500 body must be logged: {stderr_text}'
    assert '1/2 local replicas visible' in stderr_text, f'count mismatch must be logged: {stderr_text}'

    # Live scale-out with initialized primary (>=5 tables) and empty new replica (0 tables) must fail loudly.
    def respond_partial(req, timeout):
        host = urlparse(req.full_url).hostname
        sql = req.data.decode()
        ordinal = 0 if '-0-0-0.' in host else 1
        if sql == "SELECT count() FROM system.tables WHERE database = 'posthog'":
            return io.BytesIO(b'42' if ordinal == 0 else b'0')
        return respond(req, timeout)

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_partial), patch('time.sleep'):
        try:
            bs_ns['prepare'](topo)
        except RuntimeError as exc:
            assert 'empty member' in str(exc)
        else:
            raise AssertionError('bootstrap.py must reject uninitialized empty replica during live scale-out')

    # Asymmetric primary PVC loss (primary 0 tables, peers >=5 tables) must ALSO fail loudly.
    def respond_primary_empty(req, timeout):
        host = urlparse(req.full_url).hostname
        sql = req.data.decode()
        ordinal = 0 if '-0-0-0.' in host else 1
        if sql == "SELECT count() FROM system.tables WHERE database = 'posthog'":
            return io.BytesIO(b'0' if ordinal == 0 else b'42')
        return respond(req, timeout)

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_primary_empty), patch('time.sleep'):
        try:
            bs_ns['prepare'](topo)
        except RuntimeError as exc:
            assert '-0-0-0.' in str(exc)
        else:
            raise AssertionError('bootstrap.py must reject empty primary when peers have tables')

    # Interrupted fresh install (<5 tables created on primary, 0 on peers) must NOT deadlock retries.
    def respond_early_retry(req, timeout):
        host = urlparse(req.full_url).hostname
        sql = req.data.decode()
        ordinal = 0 if '-0-0-0.' in host else 1
        if sql == "SELECT count() FROM system.tables WHERE database = 'posthog'":
            return io.BytesIO(b'2' if ordinal == 0 else b'0')
        return respond(req, timeout)

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_early_retry), patch('time.sleep'):
        bs_ns['prepare'](topo)

    # ClickHouse 26.9 async_load_databases race in bootstrap.py: wait for asynchronous_loader unconditionally on both multi-node and single-node clusters before proceeding or reading table counts.
    async_pending = [2]

    def respond_async_load(req, timeout):
        host = urlparse(req.full_url).hostname
        sql = req.data.decode()
        ordinal = 0 if '-0-0-0.' in host else 1
        if 'system.asynchronous_loader' in sql:
            if ordinal == 0:
                return io.BytesIO(b'0')
            val = async_pending[0]
            async_pending[0] = max(0, async_pending[0] - 1)
            return io.BytesIO(str(val).encode())
        if sql == "SELECT count() FROM system.tables WHERE database = 'posthog'":
            return io.BytesIO(b'42')
        return respond(req, timeout)

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_async_load), patch('time.sleep'):
        bs_ns['prepare'](topo)
    assert async_pending[0] == 0, 'bootstrap.py must poll asynchronous_loader until async DB loading finishes on multi-node'

    single_async = [2]

    def respond_single_async(req, timeout):
        sql = req.data.decode()
        if 'system.asynchronous_loader' in sql:
            val = single_async[0]
            single_async[0] = max(0, single_async[0] - 1)
            return io.BytesIO(str(val).encode())
        if sql.startswith("SELECT count() FROM clusterAllReplicas"):
            return io.BytesIO(b'1')
        return respond(req, timeout)

    with patch.dict(bs_ns['os'].environ, {'CLICKHOUSE_APP_PASSWORD': 'pw'}), patch('urllib.request.OpenerDirector.open', side_effect=respond_single_async), patch('time.sleep'):
        bs_ns['prepare'](single_topo)
    assert single_async[0] == 0, 'bootstrap.py must also wait for asynchronous_loader on 1x1 single-node clusters'



def test_resource_snapshots(data):
    # 4) resource_snapshots retries transient stream/socket/HTTP 401(rotation)/408/truncated-JSON errors but fails fast on HTTP 403
    rs_ns = {'__name__': 'test_rs'}
    exec(compile(data['resource_status'], '<resource_status>', 'exec'), rs_ns)
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, 'ca.crt').write_text('')
        Path(tmp, 'token').write_text('tok')
        events = [
            http.client.IncompleteRead(b''),
            http.client.RemoteDisconnected('peer closed'),
            ConnectionResetError('reset'),
            urllib.error.HTTPError('https://api.test/x', 401, 'Unauthorized', {}, None),
            urllib.error.HTTPError('https://api.test/x', 408, 'Request Timeout', {}, None),
            io.BytesIO(b'{truncated'),
            io.BytesIO(b'{"ok": true}'),
        ]

        class FakeOpener:
            def open(self, req, timeout=None):
                ev = events.pop(0)
                if isinstance(ev, Exception):
                    raise ev
                return ev

        rs_err = io.StringIO()
        with patch('ssl.create_default_context'), patch('urllib.request.build_opener', return_value=FakeOpener()), patch('time.sleep'), patch('sys.stderr', rs_err):
            snap = next(rs_ns['resource_snapshots']('https://api.test/x', tmp, 30, 'test'))
            assert snap == {'ok': True} and not events
            assert 'IncompleteRead: IncompleteRead(0 bytes read)' in rs_err.getvalue(), f'expected error detail in resource_snapshots log: {rs_err.getvalue()}'
        # Transient OSError while reading projected token during rotation must retry rather than crash.
        token_reads = [OSError('rotating'), 'tok']
        orig_read_text = Path.read_text

        def flaky_read_text(self, *a, **kw):
            if self.name == 'token' and token_reads:
                v = token_reads.pop(0)
                if isinstance(v, Exception):
                    raise v
                return v
            return orig_read_text(self, *a, **kw)

        class OkOpener:
            def open(self, req, timeout=None):
                return io.BytesIO(b'{"rotated": true}')

        with patch.object(Path, 'read_text', flaky_read_text), patch('ssl.create_default_context'), patch('urllib.request.build_opener', return_value=OkOpener()), patch('time.sleep'):
            snap2 = next(rs_ns['resource_snapshots']('https://api.test/x', tmp, 30, 'test'))
            assert snap2 == {'rotated': True} and not token_reads
        closed_403 = [False]

        class TrackedBody(io.BytesIO):
            def close(self):
                closed_403[0] = True
                super().close()

        class ForbiddenOpener:
            def open(self, req, timeout=None):
                raise urllib.error.HTTPError(req.full_url, 403, 'Forbidden', {}, TrackedBody(b'{"message":"rbac denied"}'))

        with patch('ssl.create_default_context'), patch('urllib.request.build_opener', return_value=ForbiddenOpener()), patch('time.sleep'):
            try:
                next(rs_ns['resource_snapshots']('https://api.test/x', tmp, 30, 'test'))
            except RuntimeError as exc:
                assert 'HTTP 403' in str(exc) and 'rbac denied' in str(exc) and closed_403[0], f'expected body + close on HTTP 403, got {exc} closed={closed_403[0]}'
            else:
                raise AssertionError('resource_snapshots must fail fast on HTTP 403')

        # list_snapshots paginates metadata.continue, restarts immediately on first HTTP 410, backs off on repeated 410s, and projects items per page.
        seen_urls = []
        sleep_calls = []
        page_events = [
            io.BytesIO(json.dumps({'metadata': {'continue': 'tok1'}, 'items': [{'id': 1}, {'id': 2}]}).encode()),
            urllib.error.HTTPError('https://api.test/list?limit=2&continue=tok1', 410, 'Gone', {}, None),
            io.BytesIO(json.dumps({'metadata': {'continue': 'tok2'}, 'items': [{'id': 1}, {'id': 2}]}).encode()),
            urllib.error.HTTPError('https://api.test/list?limit=2&continue=tok2', 410, 'Gone', {}, None),
            io.BytesIO(json.dumps({'metadata': {'continue': 'tok3'}, 'items': [{'id': 1}, {'id': 2}]}).encode()),
            io.BytesIO(json.dumps({'metadata': {}, 'items': [{'id': 3}]}).encode()),
        ]

        class PagedOpener:
            def open(self, req, timeout=None):
                seen_urls.append(req.full_url)
                ev = page_events.pop(0)
                if isinstance(ev, Exception):
                    raise ev
                return ev

        with patch('ssl.create_default_context'), patch('urllib.request.build_opener', return_value=PagedOpener()), patch('time.sleep', side_effect=lambda s: sleep_calls.append(s)):
            listing = next(rs_ns['list_snapshots']('https://api.test/list?labelSelector=a%3Db', tmp, 30, 'paged', limit=2, project=lambda x: x['id'] if x['id'] != 2 else None))
            assert listing == {'items': [1, 3]} and not page_events
            assert any('continue=tok3' in u for u in seen_urls) and 'limit=2' in seen_urls[0]
            assert len(sleep_calls) == 1, f'expected 1 backoff sleep on second consecutive 410, got {sleep_calls}'




    # resource_status.py list_snapshots handles null items/metadata without crashing.
    with tempfile.TemporaryDirectory() as cred_dir:
        with open(f'{cred_dir}/ca.crt', 'w') as f:
            f.write('')
        with open(f'{cred_dir}/token', 'w') as f:
            f.write('tok')
        with patch('ssl.create_default_context'), patch('urllib.request.OpenerDirector.open', return_value=io.BytesIO(b'{"items": null, "metadata": null}')):
            snap = next(rs_ns['list_snapshots']('https://api.test/jobs', cred_dir, 30, 'null-items'))
            assert snap == {'items': []}


    # resource_snapshots and list_snapshots retry non-object JSON responses cleanly instead of raising AttributeError.
    with tempfile.TemporaryDirectory() as r15_cred:
        Path(r15_cred, 'ca.crt').write_text('')
        Path(r15_cred, 'token').write_text('tok')
        rs_non_dict = [io.BytesIO(b'[]'), io.BytesIO(b'{"ok": 1}')]
        with patch('ssl.create_default_context'), patch('urllib.request.OpenerDirector.open', side_effect=lambda *a, **kw: rs_non_dict.pop(0)), patch('time.sleep'):
            assert next(rs_ns['resource_snapshots']('https://api.test/x', r15_cred, 30, 'non-dict')) == {'ok': 1}
        ls_non_dict = [io.BytesIO(b'"bad"'), io.BytesIO(b'{"items": [{"id": 7}]}')]
        with patch('ssl.create_default_context'), patch('urllib.request.OpenerDirector.open', side_effect=lambda *a, **kw: ls_non_dict.pop(0)), patch('time.sleep'):
            assert next(rs_ns['list_snapshots']('https://api.test/list', r15_cred, 30, 'non-dict-list')) == {'items': [{'id': 7}]}


def test_clickhouse_migrate(data):
    # 5) clickhouse--migrate.py serializes map_hosts_by_roles (positional, keyword, keyword-only),
    #    is idempotent across repeated calls, memoizes get_migrations_cluster, sets alter_sync=2,
    #    retries transient ClickHouse codes {159, 341, 517, 999}, validates CLI args, and fails fast on missing upstream hooks.
    calls = []
    captured = {'get_cluster_calls': 0}

    class FakeServerException(Exception):
        def __init__(self, code):
            self.code = code

    class FakeCluster:
        def map_hosts_by_roles(self, fn, node_roles, concurrency=None, *args, **kwargs):
            captured['concurrency'] = concurrency
            return 'ok'

    class FakeRetryPolicy:
        def __init__(self, max_attempts, delay, exceptions):
            self.max_attempts = max_attempts
            self.delay = delay
            self.exceptions = exceptions

    def fake_get_cluster(**kwargs):
        captured['get_cluster_calls'] += 1
        captured['get_cluster_kwargs'] = kwargs
        return FakeCluster()

    def build_fake_modules(cluster_cls, satellites):
        mods = {}
        for mod_name in (
            'django', 'django.core', 'django.core.management',
            'clickhouse_driver', 'clickhouse_driver.errors',
            'posthog', 'posthog.clickhouse', 'posthog.clickhouse.client',
            'posthog.clickhouse.client.migration_tools', 'posthog.clickhouse.client.connection',
            'posthog.clickhouse.cluster', 'posthog.settings', 'posthog.settings.data_stores',
        ):
            mods[mod_name] = types.ModuleType(mod_name)
        mods['django'].setup = lambda: None
        mods['django.core.management'].call_command = lambda cmd: calls.append(cmd)
        mods['clickhouse_driver.errors'].ServerException = FakeServerException
        mods['posthog.clickhouse.client'].migration_tools = mods['posthog.clickhouse.client.migration_tools']
        mods['posthog.clickhouse.client.migration_tools'].get_migrations_cluster = lambda: None
        mods['posthog.clickhouse.client.connection'].ClickHouseUser = types.SimpleNamespace(MIGRATIONS='migrations')
        mods['posthog.clickhouse.cluster'].ClickhouseCluster = cluster_cls
        mods['posthog.clickhouse.cluster'].RetryPolicy = FakeRetryPolicy
        mods['posthog.clickhouse.cluster'].get_cluster = fake_get_cluster
        mods['posthog.settings.data_stores'].CLICKHOUSE_CLUSTER = 'posthog'
        mods['posthog.settings.data_stores'].CLICKHOUSE_MIGRATIONS_CLUSTER = 'posthog_migrations'
        mods['posthog.settings.data_stores'].CLICKHOUSE_MIGRATIONS_HOST = 'ch-0'
        mods['posthog.settings.data_stores'].CLICKHOUSE_SATELLITE_CLUSTERS = satellites
        return mods

    fake_modules = build_fake_modules(FakeCluster, [])
    with patch.dict(sys.modules, fake_modules):
        mig_ns = {'__name__': 'test_ch_migrate'}
        exec(compile(data['ch_migrate'], '<migrate-clickhouse>', 'exec'), mig_ns)
        mig_ns['main'](['--sync-replicated-schema'])
        assert calls == ['migrate_clickhouse', 'sync_replicated_schema']
        wrapped_map = FakeCluster.map_hosts_by_roles
        wrapped_get = fake_modules['posthog.clickhouse.client.migration_tools'].get_migrations_cluster
        cl1 = wrapped_get()
        # Second main() call must be idempotent (no double-wrapping, cache preserved)
        calls.clear()
        mig_ns['main']([])
        assert calls == ['migrate_clickhouse']
        assert FakeCluster.map_hosts_by_roles is wrapped_map
        assert fake_modules['posthog.clickhouse.client.migration_tools'].get_migrations_cluster is wrapped_get
        cl2 = fake_modules['posthog.clickhouse.client.migration_tools'].get_migrations_cluster()
        assert cl1 is cl2 and captured['get_cluster_calls'] == 1
        assert captured['get_cluster_kwargs']['client_settings'] == {'alter_sync': '2'}
        assert captured['get_cluster_kwargs']['satellite_clusters'] is None
        rp = captured['get_cluster_kwargs']['retry_policy']
        assert rp.max_attempts == 10 and rp.delay(0) == 0.5 and rp.delay(1) == 0.5 and rp.delay(20) == 5.0
        for retryable_code in (159, 341, 517, 999):
            assert rp.exceptions(FakeServerException(retryable_code)) is True
        assert rp.exceptions(FakeServerException(60)) is False
        assert rp.exceptions(RuntimeError('other')) is False
        cl1.map_hosts_by_roles('fn', ['data'])
        assert captured['concurrency'] == 1
        cl1.map_hosts_by_roles('fn', ['data'], 4)
        assert captured['concurrency'] == 4
        cl1.map_hosts_by_roles('fn', ['data'], concurrency=None)
        assert captured['concurrency'] == 1
        cl1.map_hosts_by_roles('fn', ['data'], concurrency=3)
        assert captured['concurrency'] == 3
        try:
            mig_ns['main'](['--bogus-flag'])
        except ValueError:
            pass
        else:
            raise AssertionError('migrate.py must reject unknown CLI flags')

    # Keyword-only concurrency signature must work cleanly
    class KwOnlyCluster:
        def map_hosts_by_roles(self, fn, node_roles, *, concurrency=None):
            captured['concurrency'] = concurrency
            return 'kw-ok'

    kw_mods = build_fake_modules(KwOnlyCluster, ['aux'])
    with patch.dict(sys.modules, kw_mods):
        kw_ns = {'__name__': 'test_kw_migrate'}
        exec(compile(data['ch_migrate'], '<migrate-clickhouse-kw>', 'exec'), kw_ns)
        kw_ns['install_replica_safe_migration_hooks']()
        KwOnlyCluster().map_hosts_by_roles('fn', ['data'])
        assert captured['concurrency'] == 1
        KwOnlyCluster().map_hosts_by_roles('fn', ['data'], concurrency=2)
        assert captured['concurrency'] == 2

    # Missing concurrency parameter must fail fast with RuntimeError
    class BrokenCluster:
        def map_hosts_by_roles(self, fn, node_roles):
            return 'broken'

    broken_mods = build_fake_modules(BrokenCluster, [])
    with patch.dict(sys.modules, broken_mods):
        br_ns = {'__name__': 'test_broken_migrate'}
        exec(compile(data['ch_migrate'], '<migrate-clickhouse-broken>', 'exec'), br_ns)
        try:
            br_ns['install_replica_safe_migration_hooks']()
        except RuntimeError as exc:
            assert 'concurrency' in str(exc)
        else:
            raise AssertionError('migrate.py must fail fast if concurrency parameter disappears')



def test_rustfs_init_buckets(data):
    # 6) rustfs--init-buckets.py lifecycle rule builder, create on 404, idempotent put/delete, and 4xx fail-fast
    class FakeClientError(Exception):
        def __init__(self, status, code):
            self.response = {'ResponseMetadata': {'HTTPStatusCode': status}, 'Error': {'Code': code}}

    fake_boto = {
        'boto3': types.ModuleType('boto3'),
        'botocore': types.ModuleType('botocore'),
        'botocore.config': types.ModuleType('botocore.config'),
        'botocore.exceptions': types.ModuleType('botocore.exceptions'),
        'botocore.parsers': types.ModuleType('botocore.parsers'),
    }
    fake_boto['botocore.config'].Config = lambda **kw: kw
    fake_boto['botocore.exceptions'].ClientError = FakeClientError
    fake_boto['botocore.exceptions'].ConnectionError = RuntimeError
    fake_boto['botocore.exceptions'].HTTPClientError = RuntimeError
    fake_boto['botocore.exceptions'].IncompleteReadError = RuntimeError

    class FakeStreamingError(Exception):
        pass

    class FakeParserError(Exception):
        pass

    fake_boto['botocore.exceptions'].ResponseStreamingError = FakeStreamingError
    fake_boto['botocore.parsers'].ResponseParserError = FakeParserError
    with patch.dict(sys.modules, fake_boto):
        rf_ns = {'__name__': 'test_rustfs'}
        exec(compile(data['rustfs_init'], '<init-buckets>', 'exec'), rf_ns)
        applied, created, deleted = {}, set(), set()
        existing = {'ai-blobs', 'posthog-replay', 'data-warehouse', 'posthog-dags'}

        class FakeS3:
            def head_bucket(self, Bucket):
                if Bucket not in existing:
                    raise FakeClientError(404, 'NoSuchBucket')

            def create_bucket(self, Bucket):
                created.add(Bucket)
                existing.add(Bucket)

            def put_bucket_lifecycle_configuration(self, Bucket, LifecycleConfiguration):
                applied[Bucket] = LifecycleConfiguration['Rules']

            def delete_bucket_lifecycle(self, Bucket):
                deleted.add(Bucket)
                if Bucket == 'posthog':
                    raise FakeClientError(404, 'NoSuchLifecycleConfiguration')

        s3 = FakeS3()
        cfg = {'abortIncompleteMultipartUploadDays': 7, 'dataWarehouseExtractExpirationDays': 8, 'expirationDays': {'replay': 30, 'general': None}}
        for k, b in rf_ns['BUCKETS']:
            rf_ns['ensure_bucket'](s3, b, rf_ns['lifecycle_rules'](cfg, k), rf_ns['time'].monotonic() + 30)
        assert created == {'posthog'}
        assert set(applied.keys()) == {'posthog', 'ai-blobs', 'posthog-replay', 'data-warehouse', 'posthog-dags'}
        assert applied['posthog-replay'][0]['AbortIncompleteMultipartUpload'] == {'DaysAfterInitiation': 7}
        assert applied['posthog-replay'][1]['Expiration'] == {'Days': 30}
        assert len(applied['posthog']) == 1 and applied['posthog'][0]['ID'] == 'abort-incomplete-multipart-uploads'
        assert applied['data-warehouse'] == [
            {'ID': 'abort-incomplete-multipart-uploads', 'Status': 'Enabled', 'Filter': {'Prefix': ''}, 'AbortIncompleteMultipartUpload': {'DaysAfterInitiation': 7}},
            {'ID': 'expire-data-pipelines-extract', 'Status': 'Enabled', 'Filter': {'Prefix': 'data_pipelines_extract/'}, 'Expiration': {'Days': 8}},
        ]
        # Combining dataWarehouseExtractExpirationDays and whole-bucket expirationDays.dataWarehouse emits both rules on data-warehouse only.
        combined_cfg = {'abortIncompleteMultipartUploadDays': 7, 'dataWarehouseExtractExpirationDays': 8, 'expirationDays': {'dataWarehouse': 30}}
        dw_combined = rf_ns['lifecycle_rules'](combined_cfg, 'dataWarehouse')
        assert [r['ID'] for r in dw_combined] == ['abort-incomplete-multipart-uploads', 'expire-data-pipelines-extract', 'expire-objects']
        assert dw_combined[1]['Filter'] == {'Prefix': 'data_pipelines_extract/'} and dw_combined[1]['Expiration'] == {'Days': 8}
        assert dw_combined[2]['Filter'] == {'Prefix': ''} and dw_combined[2]['Expiration'] == {'Days': 30}
        assert len(rf_ns['lifecycle_rules'](combined_cfg, 'general')) == 1
        applied.clear()
        empty_cfg = {'abortIncompleteMultipartUploadDays': None, 'dataWarehouseExtractExpirationDays': None, 'expirationDays': {}}
        for k, b in rf_ns['BUCKETS']:
            rf_ns['ensure_bucket'](s3, b, rf_ns['lifecycle_rules'](empty_cfg, k), rf_ns['time'].monotonic() + 30)
        assert applied == {} and deleted == {'posthog', 'ai-blobs', 'posthog-replay', 'data-warehouse', 'posthog-dags'}
        # Numeric strings (--set-string / quoted YAML) parse to positive ints; invalid non-null types fail loudly instead of wiping lifecycle policies.
        str_cfg = {'abortIncompleteMultipartUploadDays': ' 7 ', 'dataWarehouseExtractExpirationDays': ' 8 ', 'expirationDays': {'replay': '30', 'general': '   '}}
        str_replay_rules = rf_ns['lifecycle_rules'](str_cfg, 'replay')
        assert str_replay_rules[0]['AbortIncompleteMultipartUpload'] == {'DaysAfterInitiation': 7}
        assert str_replay_rules[1]['Expiration'] == {'Days': 30}
        assert len(rf_ns['lifecycle_rules'](str_cfg, 'general')) == 1
        str_dw_rules = rf_ns['lifecycle_rules'](str_cfg, 'dataWarehouse')
        assert str_dw_rules[1]['ID'] == 'expire-data-pipelines-extract' and str_dw_rules[1]['Expiration'] == {'Days': 8}
        blank_dw_rules = rf_ns['lifecycle_rules']({'dataWarehouseExtractExpirationDays': '   '}, 'dataWarehouse')
        assert blank_dw_rules == []
        for bad_cfg in (
            {'abortIncompleteMultipartUploadDays': 'thirty'},
            {'abortIncompleteMultipartUploadDays': '٣'},
            {'abortIncompleteMultipartUploadDays': 0},
            {'abortIncompleteMultipartUploadDays': True},
            {'dataWarehouseExtractExpirationDays': 0},
            {'dataWarehouseExtractExpirationDays': -3},
            {'dataWarehouseExtractExpirationDays': True},
            {'dataWarehouseExtractExpirationDays': 'eight'},
            {'expirationDays': {'replay': -5}},
            {'expirationDays': 'not-a-dict'},
        ):
            try:
                rf_ns['lifecycle_rules'](bad_cfg, 'replay')
            except ValueError:
                pass
            else:
                raise AssertionError(f'lifecycle_rules must reject invalid config {bad_cfg!r}')
        # skip_lifecycle=True creates buckets without mutating lifecycle policies.
        applied.clear()
        deleted.clear()
        created.clear()
        existing.discard('posthog')
        for k, b in rf_ns['BUCKETS']:
            rf_ns['ensure_bucket'](s3, b, rf_ns['lifecycle_rules'](cfg, k), rf_ns['time'].monotonic() + 30, skip_lifecycle=True)
        assert created == {'posthog'} and applied == {} and deleted == set()

        class ForbiddenS3:
            def head_bucket(self, Bucket):
                raise FakeClientError(403, 'AccessDenied')

        try:
            rf_ns['ensure_bucket'](ForbiddenS3(), 'posthog', [], rf_ns['time'].monotonic() + 30)
        except RuntimeError as exc:
            assert 'AccessDenied' in str(exc)
        else:
            raise AssertionError('init-buckets.py must fail fast on 403 AccessDenied')

        # Retry on HTTP 408, ResponseStreamingError, ResponseParserError, and malformed ClientError missing keys (no KeyError).
        class FlakyS3:
            def __init__(self):
                self.calls = 0

            def head_bucket(self, Bucket):
                self.calls += 1
                if self.calls == 1:
                    raise FakeClientError(408, 'RequestTimeout')
                if self.calls == 2:
                    raise FakeStreamingError('stream interrupted')
                if self.calls == 3:
                    raise FakeParserError('Unable to parse response')
                if self.calls == 4:
                    err = FakeClientError(500, 'InternalError')
                    err.response = {'ResponseMetadata': None, 'Error': None}
                    raise err

        rf_err = io.StringIO()
        rf_clock = [0.0]

        def rf_mono():
            rf_clock[0] += 35.0
            return rf_clock[0]

        with patch('time.sleep'), patch('sys.stderr', rf_err), patch.object(rf_ns['time'], 'monotonic', side_effect=rf_mono):
            flaky = FlakyS3()
            rf_ns['ensure_bucket'](flaky, 'posthog', [], 10000.0, skip_lifecycle=True)
            assert flaky.calls == 5
            assert 'FakeStreamingError: stream interrupted' in rf_err.getvalue(), f'expected error detail in init-buckets log: {rf_err.getvalue()}'

        # main() strips ambient AWS profile/config/endpoint env vars before constructing the boto3 S3 client.
        seen_aws_env = {}

        def fake_boto_client(*args, **kwargs):
            for k in (
                'AWS_PROFILE', 'AWS_DEFAULT_PROFILE', 'AWS_CONFIG_FILE',
                'AWS_SHARED_CREDENTIALS_FILE', 'AWS_USE_FIPS_ENDPOINT', 'AWS_USE_DUALSTACK_ENDPOINT',
            ):
                seen_aws_env[k] = rf_ns['os'].environ.get(k)
            return s3

        fake_boto['boto3'].client = fake_boto_client
        with patch.dict(rf_ns['os'].environ, {
            'OBJECT_STORAGE_ENDPOINT': 'http://rustfs:9000',
            'OBJECT_STORAGE_ACCESS_KEY_ID': 'ak',
            'OBJECT_STORAGE_SECRET_ACCESS_KEY': 'sk',
            'RUSTFS_SKIP_LIFECYCLE': 'true',
            'AWS_PROFILE': 'irsa-prod',
            'AWS_DEFAULT_PROFILE': 'irsa-default',
            'AWS_CONFIG_FILE': '/tmp/aws-config',
            'AWS_SHARED_CREDENTIALS_FILE': '/tmp/aws-creds',
            'AWS_USE_FIPS_ENDPOINT': 'true',
            'AWS_USE_DUALSTACK_ENDPOINT': 'true',
        }):
            rf_ns['main']()
        assert all(v is None for v in seen_aws_env.values()), f'init-buckets main() leaked AWS env vars: {seen_aws_env}'

        # main() must validate ALL buckets' lifecycle configs before mutating/deleting any earlier bucket's lifecycle policy.
        applied.clear()
        deleted.clear()
        with patch.dict(rf_ns['os'].environ, {
            'OBJECT_STORAGE_ENDPOINT': 'http://rustfs:9000',
            'OBJECT_STORAGE_ACCESS_KEY_ID': 'ak',
            'OBJECT_STORAGE_SECRET_ACCESS_KEY': 'sk',
            'RUSTFS_SKIP_LIFECYCLE': 'false',
            'RUSTFS_LIFECYCLE_JSON': json.dumps({'abortIncompleteMultipartUploadDays': None, 'expirationDays': {'replay': 'thirty'}}),
        }):
            try:
                rf_ns['main']()
            except ValueError:
                pass
            else:
                raise AssertionError('main() must fail on invalid later-bucket lifecycle config')
        assert applied == {} and deleted == set(), f'main() mutated earlier buckets before failing: applied={applied} deleted={deleted}'

    # 6b) personhog-etcd-init handles empty responses[], camelCase responseRange, non-object JSON retry, and HTTPError with fp=None.
    ph_empty = json.dumps({'succeeded': False, 'responses': []}).encode()
    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'http://etcd:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', return_value=io.BytesIO(ph_empty)):
        try:
            exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
        except SystemExit as exc:
            assert 'empty or malformed' in str(exc)
        else:
            raise AssertionError('personhog-etcd-init must raise SystemExit on empty responses[]')
    ph_flaky_seq = [
        io.BytesIO(b'[]'),
        urllib.error.HTTPError('http://etcd:2379/v3/kv/txn', 503, 'Service Unavailable', {}, None),
        io.BytesIO(json.dumps({'succeeded': True}).encode()),
    ]

    def ph_flaky_open(req, timeout=None):
        ev = ph_flaky_seq.pop(0)
        if isinstance(ev, Exception):
            raise ev
        return ev

    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'http://etcd:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', side_effect=ph_flaky_open), patch('time.sleep'):
        exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
    assert not ph_flaky_seq, 'personhog-etcd-init must retry non-object JSON and HTTPError(fp=None)'

    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'etcd-0.internal:2379', 'PERSONHOG_PARTITIONS': '1'}):
        try:
            exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
        except SystemExit as exc:
            assert 'must be http(s):// URLs' in str(exc)
        else:
            raise AssertionError('personhog-etcd-init must fail fast on schemeless ETCD_ENDPOINTS')
    ph_camel_val = _b64.b64encode(json.dumps({
        'topic': 'personhog_updates', 'partitions': 1, 'epoch': 2,
        'writer_group': 'personhog-writer', 'retire_groups': ['personhog-changelog-relay'], 'draining': []
    }).encode()).decode()
    ph_camel = json.dumps({'succeeded': False, 'responses': [{'responseRange': {'kvs': [{'value': ph_camel_val}]}}]}).encode()
    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'http://etcd:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', return_value=io.BytesIO(ph_camel)):
        exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
    ph_non_obj = json.dumps({'succeeded': False, 'responses': [{'response_range': {'kvs': [{'value': _b64.b64encode(b'[]').decode()}]}}]}).encode()
    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'http://etcd:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', return_value=io.BytesIO(ph_non_obj)):
        try:
            exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
        except SystemExit as exc:
            assert 'must be a JSON object' in str(exc)
        else:
            raise AssertionError('personhog-etcd-init must raise SystemExit on non-object JSON')
    # Partial 401/403 across multi-endpoint etcd logs fatal errors to stderr instead of swallowing silently.
    ph_partial_err = io.StringIO()
    ph_partial_calls = [0]

    def ph_partial_open(req, timeout=None):
        ph_partial_calls[0] += 1
        if ph_partial_calls[0] == 1:
            raise urllib.error.HTTPError(req.full_url, 401, 'Unauthorized', {}, io.BytesIO(b'etcd auth required'))
        if ph_partial_calls[0] == 2:
            raise urllib.error.URLError('connection refused')
        return io.BytesIO(json.dumps({'succeeded': True}).encode())

    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'http://etcd-0:2379,http://etcd-1:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', side_effect=ph_partial_open), patch('time.sleep'), patch('sys.stderr', ph_partial_err):
        exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
    assert 'partial fatal errors' in ph_partial_err.getvalue() and 'HTTP 401' in ph_partial_err.getvalue() and 'etcd auth required' in ph_partial_err.getvalue(), f'missing partial fatal stderr log: {ph_partial_err.getvalue()}'
    # Userinfo in ETCD_ENDPOINTS is stripped from request URL, exchanges credentials via /v3/auth/authenticate token, supports IPv6, and never leaks in error logs.
    ph_auth_reqs = []

    def ph_auth_open(req, timeout=None):
        ph_auth_reqs.append((req.full_url, req.get_header('Authorization'), req.data.decode('utf-8')))
        if req.full_url.endswith('/v3/auth/authenticate'):
            return io.BytesIO(json.dumps({'token': 'tok-xyz'}).encode())
        return io.BytesIO(json.dumps({'succeeded': True}).encode())

    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'https://alice:p%40ss@[2001:db8::1]:2379/', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', side_effect=ph_auth_open):
        exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
    assert len(ph_auth_reqs) == 2, f'expected auth + txn requests, got {ph_auth_reqs}'
    assert ph_auth_reqs[0][0] == 'https://[2001:db8::1]:2379/v3/auth/authenticate' and ph_auth_reqs[0][1] is None and json.loads(ph_auth_reqs[0][2]) == {'name': 'alice', 'password': 'p@ss'}, f'unexpected etcd auth request: {ph_auth_reqs[0]}'
    assert ph_auth_reqs[1][0] == 'https://[2001:db8::1]:2379/v3/kv/txn' and ph_auth_reqs[1][1] == 'tok-xyz', f'unexpected etcd txn request: {ph_auth_reqs[1]}'

    # Empty or non-string token on /v3/auth/authenticate must fail loudly without issuing Basic auth.
    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'https://alice:p%40ss@etcd.internal:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', return_value=io.BytesIO(json.dumps({}).encode())), patch('time.monotonic', side_effect=step_mono(200.0)):
        try:
            exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
        except TimeoutError as exc:
            assert 'Timed out' in str(exc) or 'did not complete' in str(exc)
        else:
            raise AssertionError('personhog-etcd-init must reject missing token from /v3/auth/authenticate')

    ph_secret_err = io.StringIO()

    def ph_secret_401(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, 401, 'Unauthorized', {}, io.BytesIO(b'bad auth'))

    with patch.dict('os.environ', {'ETCD_ENDPOINTS': 'https://admin:supersecret@etcd.internal:2379', 'PERSONHOG_PARTITIONS': '1'}), patch('urllib.request.OpenerDirector.open', side_effect=ph_secret_401), patch('sys.stderr', ph_secret_err):
        try:
            exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
        except SystemExit as exc:
            err_msg = str(exc) + ph_secret_err.getvalue()
            assert 'supersecret' not in err_msg and 'admin:' not in err_msg and 'https://etcd.internal:2379' in err_msg, f'etcd-init leaked credentials: {err_msg}'
        else:
            raise AssertionError('personhog-etcd-init must fail fast on 401')
    for bad_cred_url in (
        'user:supersecret@etcd.internal:2379',
        'https://user:sec/ret@etcd.internal:2379',
        'https://user:supersecret@[2001:db8::1:2379',
    ):
        with patch.dict('os.environ', {'ETCD_ENDPOINTS': bad_cred_url, 'PERSONHOG_PARTITIONS': '1'}):
            try:
                exec(compile(data['personhog_etcd_init'], '<personhog-etcd-init>', 'exec'), {'__name__': '__main__'})
            except SystemExit as exc:
                msg = str(exc)
                assert 'supersecret' not in msg and 'sec/ret' not in msg and 'user:' not in msg, f'etcd-init leaked credentials for {bad_cred_url!r}: {msg}'
            else:
                raise AssertionError(f'personhog-etcd-init must fail with SystemExit on {bad_cred_url!r}')



def test_wait_for_prior_migration(data):
    # 7) server--wait-for-prior-migration.py deadlock-free serialization (older active, mid-backoff, and suspended-but-terminating block; empty CURRENT_JOB_NAME fails fast; projection drops completed peers)
    pm_ns = {'__name__': 'test_prior_mig'}
    exec(compile(data['wait_prior'], '<wait-for-prior-migration>', 'exec'), pm_ns)
    # Empty CURRENT_JOB_NAME must fail fast rather than self-deadlocking.
    with patch.dict(pm_ns['os'].environ, {'CURRENT_JOB_NAME': ''}):
        try:
            pm_ns['wait_for_prior_migrations']('https://api.test', 'tools-posthog', 'test', '60')
        except RuntimeError as exc:
            assert 'CURRENT_JOB_NAME' in str(exc)
        else:
            raise AssertionError('wait_for_prior_migrations must fail fast when CURRENT_JOB_NAME is empty')

    # _project_job discards completed non-self Jobs for O(1) memory across hundreds of kept Jobs.
    assert pm_ns['_project_job']({'metadata': {'name': 'old-done'}, 'status': {'conditions': [{'type': 'Complete', 'status': 'True'}]}}, 'me') is None
    assert pm_ns['_project_job']({'metadata': {'name': 'me', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'active': 1}}, 'me') is not None

    snapshots = [
        # Snapshot 1: strictly older running Job blocks current Job; newer peer must NOT block.
        {'items': [
            {'metadata': {'name': 'test-migrate-11111111', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'active': 1}},
            {'metadata': {'name': 'test-migrate-22222222', 'creationTimestamp': '2026-11-23T09:01:00Z'}, 'status': {'active': 1}},
            {'metadata': {'name': 'test-migrate-33333333', 'creationTimestamp': '2026-11-23T09:02:00Z'}, 'status': {'active': 1}},
        ]},
        # Snapshot 2: older Job is mid-backoff (active=0, failed=1, not finished, not suspended) -> must STILL block.
        {'items': [
            {'metadata': {'name': 'test-migrate-11111111', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'active': 0, 'failed': 1}},
            {'metadata': {'name': 'test-migrate-22222222', 'creationTimestamp': '2026-11-23T09:01:00Z'}, 'status': {'active': 1}},
        ]},
        # Snapshot 3: older Job was just suspended (spec.suspend=True) but still has a terminating Pod -> must STILL block!
        {'items': [
            {'metadata': {'name': 'test-migrate-11111111', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'spec': {'suspend': True}, 'status': {'active': 0, 'terminating': 1}},
            {'metadata': {'name': 'test-migrate-22222222', 'creationTimestamp': '2026-11-23T09:01:00Z'}, 'status': {'active': 1}},
        ]},
        # Snapshot 4: older Job finished Complete=True, suspended older Job has 0 active/terminating, newer Job still active -> must proceed!
        {'items': [
            {'metadata': {'name': 'test-migrate-00000000', 'creationTimestamp': '2026-11-23T08:55:00Z'}, 'spec': {'suspend': True}, 'status': {'active': 0, 'terminating': 0}},
            {'metadata': {'name': 'test-migrate-11111111', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'conditions': [{'type': 'Complete', 'status': 'True'}]}},
            {'metadata': {'name': 'test-migrate-22222222', 'creationTimestamp': '2026-11-23T09:01:00Z'}, 'status': {'active': 1}},
            {'metadata': {'name': 'test-migrate-33333333', 'creationTimestamp': '2026-11-23T09:02:00Z'}, 'status': {'active': 1}},
        ]},
    ]
    consumed = []

    def prior_snaps(*args, **kw):
        for snap in snapshots:
            consumed.append(snap)
            yield snap

    pm_ns['list_snapshots'] = prior_snaps
    pm_err = io.StringIO()
    pm_clock = [100.0]

    def pm_mono():
        pm_clock[0] += 35.0
        return pm_clock[0]

    with patch.dict(pm_ns['os'].environ, {'CURRENT_JOB_NAME': 'test-migrate-22222222'}), patch.object(pm_ns['time'], 'monotonic', side_effect=pm_mono), patch('sys.stderr', pm_err):
        pm_ns['wait_for_prior_migrations']('https://api.test', 'tools-posthog', 'test', '60')
    assert len(consumed) == 4
    assert 'suspend or delete superseded Job(s) to unblock' in pm_err.getvalue(), f'missing recovery hint in wait-for-prior-migration log: {pm_err.getvalue()}'

    # Same creationTimestamp tie-breaker: lexicographically smaller name goes first (no deadlock).
    tie_snap = {'items': [
        {'metadata': {'name': 'test-migrate-aaaa1111', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'active': 1}},
        {'metadata': {'name': 'test-migrate-bbbb2222', 'creationTimestamp': '2026-11-23T09:00:00Z'}, 'status': {'active': 1}},
    ]}
    pm_ns['list_snapshots'] = lambda *args, **kw: iter([tie_snap])
    with patch.dict(pm_ns['os'].environ, {'CURRENT_JOB_NAME': 'test-migrate-aaaa1111'}):
        pm_ns['wait_for_prior_migrations']('https://api.test', 'tools-posthog', 'test', '60')
    pm_ns['list_snapshots'] = lambda *args, **kw: iter([tie_snap])
    with patch.dict(pm_ns['os'].environ, {'CURRENT_JOB_NAME': 'test-migrate-bbbb2222'}):
        try:
            pm_ns['wait_for_prior_migrations']('https://api.test', 'tools-posthog', 'test', '60')
        except TimeoutError:
            pass
        else:
            raise AssertionError('tie-breaker must block lexicographically later migration Job')


def test_wait_for_migration(data):
    # 8) server--wait-for-migration.py waits for Complete=True, fails fast on Failed=True, URL-encodes path segments, and times out cleanly.
    wm_ns = {'__name__': 'test_wait_mig'}
    exec(compile(data['wait_mig'], '<wait-for-migration>', 'exec'), wm_ns)

    seen = []

    def fake_snaps(url, cred_dir, timeout, label):
        seen.append((url, cred_dir, timeout, label))
        yield {'status': {'active': 1, 'failed': 0, 'conditions': []}}
        yield {'status': {'active': 0, 'failed': 0, 'conditions': [{'type': 'Complete', 'status': 'True'}]}}

    wm_ns['resource_snapshots'] = fake_snaps
    wm_err, wm_out = io.StringIO(), io.StringIO()
    with patch.object(wm_ns['time'], 'monotonic', side_effect=step_mono(35.0)), patch('sys.stderr', wm_err), patch('sys.stdout', wm_out):
        wm_ns['wait_for_migration']('https://api.test', 'ns/a', 'job/1', 120)
    assert seen == [('https://api.test/apis/batch/v1/namespaces/ns%2Fa/jobs/job%2F1', '/var/run/posthog-migration', 120, 'migration Job')]
    assert 'Waiting for migration Job job/1: active=1, failed=0' in wm_err.getvalue()
    assert 'Migration Job job/1 completed' in wm_out.getvalue()

    # Failed=True condition must fail fast rather than waiting for timeout or starting app against failed migration.
    wm_ns['resource_snapshots'] = lambda *args: iter([
        {'status': {'failed': 1, 'conditions': [{'type': 'Failed', 'status': 'True'}]}}
    ])
    try:
        wm_ns['wait_for_migration']('https://api.test', 'posthog', 'posthog-migrate-deadbeef', 60)
    except RuntimeError as exc:
        assert 'posthog-migrate-deadbeef failed' in str(exc)
    else:
        raise AssertionError('wait_for_migration must fail fast when migration Job Failed=True')

    # Exhausting resource_snapshots without Complete=True raises TimeoutError.
    wm_ns['resource_snapshots'] = lambda *args: iter([{'status': None}])
    with patch('sys.stderr', io.StringIO()):
        try:
            wm_ns['wait_for_migration']('https://api.test', 'posthog', 'posthog-migrate-1234', 45)
        except TimeoutError as exc:
            assert '45s' in str(exc)
        else:
            raise AssertionError('wait_for_migration must raise TimeoutError when snapshots exhaust')


def test_temporal_reconcile_schedules(data):
    # 9) temporal--reconcile-schedules.py registers POSTHOG_SEARCH_ATTRIBUTES before schedules, selects feature-gated self-hosted schedules, cleans up disabled-feature schedules, passes client TLS without replacing system root CAs, and handles RPC errors.
    import types as _types

    ts_ns = {'__name__': 'test_reconcile_schedules'}
    exec(compile(data['reconcile_schedules'], '<reconcile-schedules>', 'exec'), ts_ns)

    events = []
    registered = []

    def make_fn(name):
        async def _fn(client):
            events.append(('schedule', name))
            registered.append((name, client))
        _fn.__name__ = name
        return _fn

    fake_modules = {}
    for mod_name, func_name in ts_ns['CORE_SCHEDULES']:
        fake_modules.setdefault(mod_name, _types.SimpleNamespace())
        setattr(fake_modules[mod_name], func_name, make_fn(func_name))
    for _env_key, group in ts_ns['FEATURE_SCHEDULES']:
        for mod_name, func_name, _schedule_id in group:
            fake_modules.setdefault(mod_name, _types.SimpleNamespace())
            setattr(fake_modules[mod_name], func_name, make_fn(func_name))

    with patch.dict('os.environ', {'FEATURE_DATA_WAREHOUSE': 'false', 'FEATURE_LOGS_METRICS_TRACES': 'false', 'FEATURE_SESSION_REPLAY': 'false', 'FEATURE_ERROR_TRACKING': 'false'}), patch.object(ts_ns['importlib'], 'import_module', side_effect=lambda m: fake_modules[m]):
        core_only = ts_ns['_select_schedules']('self-hosted')
        disabled_all = ts_ns['_select_disabled_schedule_ids']('self-hosted')
    assert 'products.session_replay.backend.temporal.schedules' in fake_modules
    assert len(core_only) == 15 and {
        'create_alerts_platform_registrar_schedule',
        'create_alerts_platform_tick_schedule',
        'create_experiment_regular_metrics_schedules',
        'create_health_check_schedules',
        'create_cleanup_data_quality_check_runs_schedule',
        'create_reconcile_metric_schedules_schedule',
        'create_upgrade_queries_schedule',
        'cleanup_retired_logs_alert_check_schedule',
        'cleanup_purge_deleted_recording_metadata_schedule',
    }.issubset({fn.__name__ for fn in core_only}), f'expected 15 core schedule registrations when optional features disabled, got {len(core_only)}'
    assert len(disabled_all) == 11 and {
        'metrics-recording-rules-schedule',
        'warehouse-sources-queue-partition-management-schedule',
        'error-tracking-auto-resolve-schedule',
        'error-tracking-built-in-filters-refresh-schedule',
        'error-tracking-tag-rule-sweep-schedule',
    }.issubset(set(disabled_all))

    with patch.dict('os.environ', {'FEATURE_DATA_WAREHOUSE': 'true', 'FEATURE_LOGS_METRICS_TRACES': 'true', 'FEATURE_SESSION_REPLAY': 'true', 'FEATURE_ERROR_TRACKING': 'true'}), patch.object(ts_ns['importlib'], 'import_module', side_effect=lambda m: fake_modules[m]):
        all_sh = ts_ns['_select_schedules']('self-hosted')
        disabled_none = ts_ns['_select_disabled_schedule_ids']('self-hosted')
    assert len(all_sh) == 26, f'expected 26 self-hosted schedule registrations when all features enabled, got {len(all_sh)}'
    assert disabled_none == []
    assert ts_ns['_select_disabled_schedule_ids']('all') == []

    try:
        ts_ns['_select_schedules']('bogus')
    except ValueError as exc:
        assert 'TEMPORAL_SCHEDULES_MODE' in str(exc)
    else:
        raise AssertionError('_select_schedules must reject unsupported modes')

    # Mock full main() run with Django + temporalio modules and verify search attribute registration order, strictness, cleanup, system root CA preservation, and ScheduleAlreadyRunningError handling.
    connect_calls = []
    describe_calls = []
    deleted_ids = []

    class FakeAlreadyRunning(Exception):
        pass

    class FakeRPCStatusCode:
        NOT_FOUND = _types.SimpleNamespace(name='NOT_FOUND')
        ALREADY_EXISTS = _types.SimpleNamespace(name='ALREADY_EXISTS')
        PERMISSION_DENIED = _types.SimpleNamespace(name='PERMISSION_DENIED')
        UNIMPLEMENTED = _types.SimpleNamespace(name='UNIMPLEMENTED')
        INTERNAL = _types.SimpleNamespace(name='INTERNAL')

    class FakeRPCError(Exception):
        def __init__(self, msg, status):
            super().__init__(msg)
            self.status = status

    class FakeDescribeReq:
        def __init__(self, namespace):
            self.namespace = namespace

    class FakeListSAReq:
        def __init__(self, namespace):
            self.namespace = namespace

    class FakeAddSAReq:
        def __init__(self, namespace, search_attributes):
            self.namespace = namespace
            self.search_attributes = search_attributes

    class FakeWorkflowService:
        async def describe_namespace(self, req):
            describe_calls.append(req.namespace)
            if len(describe_calls) == 1:
                raise RuntimeError('namespace default not found')
            return _types.SimpleNamespace()

    op_state = {'existing': {'PostHogTeamId'}, 'list_calls': [], 'add_calls': [], 'list_exc': None, 'add_exc': None}
    del_state = {'exc_by_id': {}}

    class FakeOperatorService:
        async def list_search_attributes(self, req):
            op_state['list_calls'].append(req.namespace)
            if op_state['list_exc'] is not None:
                raise op_state['list_exc']
            return _types.SimpleNamespace(custom_attributes={k: 1 for k in op_state['existing']})

        async def add_search_attributes(self, req):
            events.append(('add_sa', dict(req.search_attributes)))
            op_state['add_calls'].append((req.namespace, dict(req.search_attributes)))
            if op_state['add_exc'] is not None:
                raise op_state['add_exc']
            op_state['existing'].update(req.search_attributes.keys())
            return _types.SimpleNamespace()

    class FakeScheduleHandle:
        def __init__(self, schedule_id):
            self.schedule_id = schedule_id

        async def delete(self):
            events.append(('delete', self.schedule_id))
            deleted_ids.append(self.schedule_id)
            exc = del_state['exc_by_id'].get(self.schedule_id)
            if exc is not None:
                raise exc

    fake_client = _types.SimpleNamespace(
        workflow_service=FakeWorkflowService(),
        operator_service=FakeOperatorService(),
        get_schedule_handle=lambda sid: FakeScheduleHandle(sid),
    )

    async def fake_connect(host, port, ns, cert=None, key=None, server_root_ca_cert=None):
        connect_calls.append((host, port, ns, cert, key, server_root_ca_cert))
        if len(connect_calls) == 1:
            raise ConnectionError('temporal starting')
        return fake_client

    async def already_running_fn(client):
        events.append(('schedule', 'already_running'))
        registered.append(('already_running', client))
        raise FakeAlreadyRunning('exists')

    setattr(fake_modules[ts_ns['CORE_SCHEDULES'][0][0]], ts_ns['CORE_SCHEDULES'][0][1], already_running_fn)

    fake_django = _types.ModuleType('django')
    fake_django.setup = lambda: None
    fake_settings = _types.SimpleNamespace(
        TEMPORAL_HOST='temporal.ext',
        TEMPORAL_PORT='7233',
        TEMPORAL_NAMESPACE='prod.ns',
        TEMPORAL_CLIENT_CERT='CERT_PEM',
        TEMPORAL_CLIENT_KEY='KEY_PEM',
        TEMPORAL_CLIENT_ROOT_CA='CA_PEM',
    )
    fake_django_conf = _types.ModuleType('django.conf')
    fake_django_conf.settings = fake_settings
    fake_tc_mod = _types.ModuleType('posthog.temporal.common.client')
    fake_tc_mod.connect = fake_connect
    fake_sa_mod = _types.ModuleType('posthog.temporal.common.search_attributes')
    fake_sa_mod.POSTHOG_SEARCH_ATTRIBUTES = [
        _types.SimpleNamespace(name='PostHogTeamId', indexed_value_type=3),
        _types.SimpleNamespace(name='PostHogSessionRecordingId', indexed_value_type=2),
    ]
    fake_enums_v1 = _types.ModuleType('temporalio.api.enums.v1')
    fake_enums_v1.IndexedValueType = _types.SimpleNamespace(
        Name=lambda val: {2: 'INDEXED_VALUE_TYPE_KEYWORD', 3: 'INDEXED_VALUE_TYPE_INT'}[val]
    )
    fake_ops_v1 = _types.ModuleType('temporalio.api.operatorservice.v1')
    fake_ops_v1.ListSearchAttributesRequest = FakeListSAReq
    fake_ops_v1.AddSearchAttributesRequest = FakeAddSAReq
    fake_temporalio_svc = _types.ModuleType('temporalio.service')
    fake_temporalio_svc.RPCError = FakeRPCError
    fake_temporalio_svc.RPCStatusCode = FakeRPCStatusCode
    fake_temporalio_client = _types.ModuleType('temporalio.client')
    fake_temporalio_client.ScheduleAlreadyRunningError = FakeAlreadyRunning
    fake_wf_v1 = _types.ModuleType('temporalio.api.workflowservice.v1')
    fake_wf_v1.DescribeNamespaceRequest = FakeDescribeReq
    fake_sys_mods = {
        'django': fake_django,
        'django.conf': fake_django_conf,
        'posthog': _types.ModuleType('posthog'),
        'posthog.temporal': _types.ModuleType('posthog.temporal'),
        'posthog.temporal.common': _types.ModuleType('posthog.temporal.common'),
        'posthog.temporal.common.client': fake_tc_mod,
        'posthog.temporal.common.search_attributes': fake_sa_mod,
        'temporalio': _types.ModuleType('temporalio'),
        'temporalio.api': _types.ModuleType('temporalio.api'),
        'temporalio.api.enums': _types.ModuleType('temporalio.api.enums'),
        'temporalio.api.enums.v1': fake_enums_v1,
        'temporalio.api.operatorservice': _types.ModuleType('temporalio.api.operatorservice'),
        'temporalio.api.operatorservice.v1': fake_ops_v1,
        'temporalio.api.workflowservice': _types.ModuleType('temporalio.api.workflowservice'),
        'temporalio.api.workflowservice.v1': fake_wf_v1,
        'temporalio.client': fake_temporalio_client,
        'temporalio.service': fake_temporalio_svc,
    }
    orig_import = ts_ns['importlib'].import_module
    fake_import = lambda m: fake_modules[m] if m in fake_modules else orig_import(m)
    out_buf = io.StringIO()
    with patch.object(sys, 'stdout', out_buf), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
        'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
        'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
        'FEATURE_DATA_WAREHOUSE': 'true',
        'FEATURE_LOGS_METRICS_TRACES': 'true',
        'FEATURE_SESSION_REPLAY': 'true',
        'FEATURE_ERROR_TRACKING': 'true',
    }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
        ts_ns['main']()
    assert len(connect_calls) == 3, f'expected 3 connect attempts (conn error + namespace retry + ok), got {len(connect_calls)}'
    assert describe_calls == ['prod.ns', 'prod.ns'], f'expected namespace readiness check on prod.ns, got {describe_calls}'
    assert connect_calls[-1] == ('temporal.ext', '7233', 'prod.ns', 'CERT_PEM', 'KEY_PEM', None)
    assert op_state['add_calls'] == [('prod.ns', {'PostHogSessionRecordingId': 2})], f'unexpected add_search_attributes calls: {op_state["add_calls"]}'
    assert events[0] == ('add_sa', {'PostHogSessionRecordingId': 2}), f'search attributes must register before schedules: {events[:3]}'
    assert len(registered) == 26 and 'Registered 1 PostHog Temporal search attribute(s): PostHogSessionRecordingId' in out_buf.getvalue()
    assert 'Reconciled 26 Temporal schedule registration(s)' in out_buf.getvalue()
    assert deleted_ids == []

    # Second run when all search attributes already exist skips add_search_attributes and cleans up disabled-feature schedules cleanly.
    op_state['add_calls'].clear()
    registered.clear()
    events.clear()
    del_state['exc_by_id'] = {'metrics-recording-rules-schedule': FakeRPCError('not found', FakeRPCStatusCode.NOT_FOUND)}
    cleanup_out = io.StringIO()
    with patch.object(sys, 'stdout', cleanup_out), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
        'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
        'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
        'FEATURE_DATA_WAREHOUSE': 'false',
        'FEATURE_LOGS_METRICS_TRACES': 'false',
        'FEATURE_SESSION_REPLAY': 'true',
        'FEATURE_ERROR_TRACKING': 'true',
    }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
        ts_ns['main']()
    assert op_state['add_calls'] == [] and 'All PostHog Temporal search attributes already registered' in cleanup_out.getvalue()
    assert set(deleted_ids) == {
        'warehouse-sources-queue-partition-management-schedule',
        'metrics-recording-rules-schedule',
    }
    assert 'Removed 1 stale disabled-feature Temporal schedule(s)' in cleanup_out.getvalue()
    assert len(registered) == 24 and 'Reconciled 24 Temporal schedule registration(s)' in cleanup_out.getvalue()

    # Non-NOT_FOUND deletion RPC errors must raise rather than being swallowed.
    deleted_ids.clear()
    del_state['exc_by_id'] = {'metrics-recording-rules-schedule': FakeRPCError('boom', FakeRPCStatusCode.INTERNAL)}
    try:
        with patch.object(sys, 'stdout', io.StringIO()), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'false',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
    except BaseException as exc:
        assert 'boom' in str(exc) or isinstance(exc, ExceptionGroup)
    else:
        raise AssertionError('unexpected delete RPCError must propagate')
    del_state['exc_by_id'] = {}

    # ALREADY_EXISTS on add_search_attributes re-lists and retries any still-missing keys; PERMISSION_DENIED/UNIMPLEMENTED warns when strict=false and fails when strict=true.
    op_state['existing'] = set()
    op_state['add_calls'].clear()
    op_state['list_calls'].clear()

    async def full_race_add(self, req):
        events.append(('add_sa', dict(req.search_attributes)))
        op_state['add_calls'].append((req.namespace, dict(req.search_attributes)))
        op_state['existing'].update(req.search_attributes.keys())
        raise FakeRPCError('already exists', FakeRPCStatusCode.ALREADY_EXISTS)

    orig_add_sa = FakeOperatorService.add_search_attributes
    FakeOperatorService.add_search_attributes = full_race_add
    try:
        already_out = io.StringIO()
        with patch.object(sys, 'stdout', already_out), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'true',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
        assert 'All PostHog Temporal search attributes already registered' in already_out.getvalue()
        assert len(op_state['list_calls']) == 2, f'expected re-list after ALREADY_EXISTS race, got {op_state["list_calls"]}'

        # Partial ALREADY_EXISTS race: A exists; adding {B, C} races with concurrent creator of B -> re-list + retry adds C cleanly.
        three_attrs = [
            _types.SimpleNamespace(name='AttrA', indexed_value_type=3),
            _types.SimpleNamespace(name='AttrB', indexed_value_type=2),
            _types.SimpleNamespace(name='AttrC', indexed_value_type=2),
        ]
        orig_attrs = fake_sa_mod.POSTHOG_SEARCH_ATTRIBUTES
        fake_sa_mod.POSTHOG_SEARCH_ATTRIBUTES = three_attrs
        op_state['existing'] = {'AttrA'}
        op_state['add_calls'].clear()
        op_state['list_calls'].clear()

        async def partial_race_add(self, req):
            events.append(('add_sa', dict(req.search_attributes)))
            op_state['add_calls'].append((req.namespace, dict(req.search_attributes)))
            if len(op_state['add_calls']) == 1:
                op_state['existing'].add('AttrB')
                raise FakeRPCError('AttrB already exists', FakeRPCStatusCode.ALREADY_EXISTS)
            op_state['existing'].update(req.search_attributes.keys())
            return _types.SimpleNamespace()

        FakeOperatorService.add_search_attributes = partial_race_add
        try:
            partial_out = io.StringIO()
            with patch.object(sys, 'stdout', partial_out), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
                'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
                'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
                'FEATURE_DATA_WAREHOUSE': 'true',
                'FEATURE_LOGS_METRICS_TRACES': 'true',
                'FEATURE_SESSION_REPLAY': 'true',
                'FEATURE_ERROR_TRACKING': 'true',
            }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
                ts_ns['main']()
            assert op_state['existing'] == {'AttrA', 'AttrB', 'AttrC'}, f'missing remaining attributes after partial race: {op_state["existing"]}'
            assert op_state['add_calls'] == [('prod.ns', {'AttrB': 2, 'AttrC': 2}), ('prod.ns', {'AttrC': 2})]
            assert 'Registered 1 PostHog Temporal search attribute(s): AttrC' in partial_out.getvalue()
        finally:
            fake_sa_mod.POSTHOG_SEARCH_ATTRIBUTES = orig_attrs

        # Persistent ALREADY_EXISTS while keys remain missing must raise after retries (even when strict=false) instead of exiting 0 silently.
        FakeOperatorService.add_search_attributes = orig_add_sa
        op_state['existing'] = set()
        op_state['add_exc'] = FakeRPCError('already exists forever', FakeRPCStatusCode.ALREADY_EXISTS)
        for strict_val in ('true', 'false'):
            try:
                with patch.object(sys, 'stdout', io.StringIO()), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
                    'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
                    'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': strict_val,
                    'FEATURE_DATA_WAREHOUSE': 'true',
                    'FEATURE_LOGS_METRICS_TRACES': 'true',
                    'FEATURE_SESSION_REPLAY': 'true',
                    'FEATURE_ERROR_TRACKING': 'true',
                }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep') as sleep_mock:
                    ts_ns['main']()
            except FakeRPCError as exc:
                assert exc.status == FakeRPCStatusCode.ALREADY_EXISTS
                assert sleep_mock.call_count >= len(fake_sa_mod.POSTHOG_SEARCH_ATTRIBUTES)
            else:
                raise AssertionError(f'exhausted ALREADY_EXISTS retries with missing attributes must fail (strict={strict_val})')
        op_state['add_exc'] = None
    finally:
        FakeOperatorService.add_search_attributes = orig_add_sa
        op_state['add_exc'] = None

    for code in (FakeRPCStatusCode.PERMISSION_DENIED, FakeRPCStatusCode.UNIMPLEMENTED):
        op_state['add_exc'] = FakeRPCError('denied', code)
        warn_out = io.StringIO()
        with patch.object(sys, 'stdout', warn_out), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'false',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'true',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
        assert 'WARNING: External Temporal rejected OperatorService.AddSearchAttributes' in warn_out.getvalue()
        assert 'PostHogTeamId (INDEXED_VALUE_TYPE_INT)' in warn_out.getvalue()
        assert 'PostHogSessionRecordingId (INDEXED_VALUE_TYPE_KEYWORD)' in warn_out.getvalue()

        op_state['add_exc'] = None
        op_state['list_exc'] = FakeRPCError('list denied', code)
        list_warn_out = io.StringIO()
        with patch.object(sys, 'stdout', list_warn_out), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'false',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'true',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
        assert 'WARNING: External Temporal does not permit OperatorService.ListSearchAttributes' in list_warn_out.getvalue()
        assert 'PostHogTeamId (INDEXED_VALUE_TYPE_INT)' in list_warn_out.getvalue()
        op_state['list_exc'] = None

    op_state['add_exc'] = FakeRPCError('denied strict', FakeRPCStatusCode.PERMISSION_DENIED)
    try:
        with patch.object(sys, 'stdout', io.StringIO()), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'true',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
    except FakeRPCError:
        pass
    else:
        raise AssertionError('strict search attribute registration must fail on PERMISSION_DENIED')
    op_state['add_exc'] = None

    op_state['list_exc'] = FakeRPCError('list denied strict', FakeRPCStatusCode.PERMISSION_DENIED)
    try:
        with patch.object(sys, 'stdout', io.StringIO()), patch.dict('sys.modules', fake_sys_mods), patch.dict('os.environ', {
            'TEMPORAL_SCHEDULES_MODE': 'self-hosted',
            'TEMPORAL_SEARCH_ATTRIBUTES_STRICT': 'true',
            'FEATURE_DATA_WAREHOUSE': 'true',
            'FEATURE_LOGS_METRICS_TRACES': 'true',
            'FEATURE_SESSION_REPLAY': 'true',
            'FEATURE_ERROR_TRACKING': 'true',
        }), patch.object(ts_ns['importlib'], 'import_module', side_effect=fake_import), patch.object(ts_ns['asyncio'], 'sleep'):
            ts_ns['main']()
    except FakeRPCError:
        pass
    else:
        raise AssertionError('strict search attribute list must fail on PERMISSION_DENIED')
    op_state['list_exc'] = None
    op_state['existing'] = {'PostHogTeamId', 'PostHogSessionRecordingId'}

    disabled_out = io.StringIO()
    with patch.dict('os.environ', {'TEMPORAL_SCHEDULES_MODE': 'disabled'}), patch('sys.stdout', disabled_out):
        ts_ns['main']()
    assert 'disabled' in disabled_out.getvalue()

    # 'all' mode combines posthog.temporal.schedule.schedules and combined_registration().schedules and does not delete self-hosted feature schedules.
    all_calls = []
    deleted_ids.clear()

    async def all_s1(client):
        all_calls.append(('s1', client))

    async def all_s2(client):
        all_calls.append(('s2', client))

    fake_sched_mod = _types.ModuleType('posthog.temporal.schedule')
    fake_sched_mod.schedules = [all_s1]
    fake_sched_mod.combined_registration = lambda: _types.SimpleNamespace(schedules=[all_s2])
    fake_all_mods = {**fake_sys_mods, 'posthog.temporal.schedule': fake_sched_mod}
    all_out = io.StringIO()
    with patch.object(sys, 'stdout', all_out), patch.dict('sys.modules', fake_all_mods), patch.dict('os.environ', {
        'TEMPORAL_SCHEDULES_MODE': 'all',
        'FEATURE_DATA_WAREHOUSE': 'false',
        'FEATURE_LOGS_METRICS_TRACES': 'false',
    }), patch.object(ts_ns['asyncio'], 'sleep'):
        ts_ns['main']()
    assert len(all_calls) == 2 and 'Reconciled 2 Temporal schedule registration(s) (mode=all)' in all_out.getvalue(), f'unexpected all-mode run: {all_calls} {all_out.getvalue()}'
    assert deleted_ids == []


def main():
    data = json.load(sys.stdin)
    rs_mod = types.ModuleType('resource_status')
    exec(compile(data['resource_status'], '<resource_status>', 'exec'), rs_mod.__dict__)
    sys.modules['resource_status'] = rs_mod
    topo = data['topology']
    assert topo['shards'] == 2 and topo['replicas'] == 2 and len(topo['hosts']) == 4 and topo.get('posthog_image')
    test_clickhouse_operator_waiter(data, topo)
    test_kafka_waiter(data)
    test_clickhouse_bootstrap(data, topo)
    test_resource_snapshots(data)
    test_clickhouse_migrate(data)
    test_rustfs_init_buckets(data)
    test_wait_for_prior_migration(data)
    test_wait_for_migration(data)
    test_temporal_reconcile_schedules(data)


if __name__ == '__main__':
    main()
