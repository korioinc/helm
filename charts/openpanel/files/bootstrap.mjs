import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import https from 'node:https';

const SA_DIR = '/var/run/secrets/kubernetes.io/serviceaccount';
const DB_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;

const sleep = (ms) => new Promise((r) => setTimeout(r, Math.max(0, ms)));

function kubeConfig() {
  const host = process.env.KUBERNETES_SERVICE_HOST;
  const port = process.env.KUBERNETES_SERVICE_PORT || '443';
  const base = host.includes(':') && !host.startsWith('[') ? `https://[${host}]:${port}` : `https://${host}:${port}`;
  return {
    base,
    ns: readFileSync(`${SA_DIR}/namespace`, 'utf8').trim(),
    token: readFileSync(`${SA_DIR}/token`, 'utf8').trim(),
    ca: readFileSync(`${SA_DIR}/ca.crt`),
  };
}

function request(urlStr, opts = {}, body = null) {
  return new Promise((resolve, reject) => {
    const parsed = new URL(urlStr);
    const transport = parsed.protocol === 'https:' ? https : http;
    const req = transport.request(parsed, { timeout: 15000, ...opts }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, text: Buffer.concat(chunks).toString('utf8') }));
    });
    req.on('timeout', () => req.destroy(new Error(`Timeout: ${urlStr}`)));
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

async function k8sGet(cfg, path) {
  const res = await request(`${cfg.base}${path}`, {
    method: 'GET',
    ca: cfg.ca,
    headers: { Authorization: `Bearer ${cfg.token}`, Accept: 'application/json' },
  });
  if (res.status === 404) return null;
  if (res.status < 200 || res.status >= 300) throw new Error(`K8s HTTP ${res.status}: ${res.text.slice(0, 200)}`);
  return JSON.parse(res.text);
}

const cond = (obj, type) => (obj?.status?.conditions || []).find((c) => c.type === type);
const isReady = (obj) => cond(obj, 'Ready')?.status === 'True';

function chReady(obj, expectedReplicas) {
  if (!obj) return false;
  const gen = Number(obj.metadata?.generation || 0);
  const obs = Number(obj.status?.observedGeneration || 0);
  const ready = Number(obj.status?.readyReplicas ?? obj.status?.currentReplicas ?? 0);
  return obs >= gen && isReady(obj) && ready >= expectedReplicas;
}

async function pollUntil(timeoutSec, label, checkFn) {
  const deadline = Date.now() + timeoutSec * 1000;
  let lastLog = 0;
  while (Date.now() < deadline) {
    try {
      const msg = await checkFn();
      if (msg === true) return;
      if (Date.now() - lastLog >= 20000) {
        console.error(`[${label}] waiting: ${msg}`);
        lastLog = Date.now();
      }
    } catch (err) {
      if (err.fatal) throw err;
      if (Date.now() - lastLog >= 20000) {
        console.error(`[${label}] retrying: ${err.message}`);
        lastLog = Date.now();
      }
    }
    await sleep(3000);
  }
  throw new Error(`[${label}] timed out after ${timeoutSec}s`);
}

function fatal(message) {
  const err = new Error(message);
  err.fatal = true;
  return err;
}

async function waitPrior() {
  const cfg = kubeConfig();
  const rel = process.env.OPENPANEL_RELEASE;
  const selfJob = process.env.OPENPANEL_JOB;
  const timeout = Number(process.env.OPENPANEL_TIMEOUT || 3600);
  const sel = encodeURIComponent(`app.kubernetes.io/instance=${rel},app.kubernetes.io/component=migration`);
  await pollUntil(timeout, 'wait-prior', async () => {
    const list = await k8sGet(cfg, `/apis/batch/v1/namespaces/${cfg.ns}/jobs?labelSelector=${sel}`);
    const active = (list?.items || []).filter(
      (j) => j.metadata?.name !== selfJob && cond(j, 'Complete')?.status !== 'True' && cond(j, 'Failed')?.status !== 'True'
    );
    return active.length === 0 ? true : `active prior job(s): ${active.map((j) => j.metadata?.name).join(', ')}`;
  });
  console.log('No prior migration jobs active');
}

async function waitMigration() {
  const cfg = kubeConfig();
  const job = process.env.OPENPANEL_JOB;
  const timeout = Number(process.env.OPENPANEL_TIMEOUT || 3600);
  await pollUntil(timeout, 'wait-migration', async () => {
    const obj = await k8sGet(cfg, `/apis/batch/v1/namespaces/${cfg.ns}/jobs/${encodeURIComponent(job)}`);
    if (!obj) return `job ${job} not found yet`;
    if (cond(obj, 'Complete')?.status === 'True') return true;
    if (cond(obj, 'Failed')?.status === 'True') throw fatal(`migration job ${job} failed: ${cond(obj, 'Failed')?.message || 'Failed'}`);
    return `job ${job} in progress`;
  });
  console.log(`Migration job ${job} completed`);
}

async function waitKafka() {
  const cfg = kubeConfig();
  const cluster = process.env.OPENPANEL_CLUSTER;
  const topics = (process.env.OPENPANEL_TOPICS || '').split(',').map((s) => s.trim()).filter(Boolean);
  const timeout = Number(process.env.OPENPANEL_TIMEOUT || 1800);
  await pollUntil(timeout, 'wait-kafka', async () => {
    const k = await k8sGet(cfg, `/apis/kafka.strimzi.io/v1/namespaces/${cfg.ns}/kafkas/${encodeURIComponent(cluster)}`);
    if (!isReady(k)) return `Kafka/${cluster} not Ready`;
    const sel = encodeURIComponent(`strimzi.io/cluster=${cluster}`);
    const list = await k8sGet(cfg, `/apis/kafka.strimzi.io/v1/namespaces/${cfg.ns}/kafkatopics?labelSelector=${sel}`);
    const byName = new Map((list?.items || []).map((t) => [t.metadata?.name, t]));
    const pending = topics.filter((name) => !isReady(byName.get(name)));
    return pending.length === 0 ? true : `KafkaTopics not Ready: ${pending.join(', ')}`;
  });
  console.log(`Kafka/${cluster} and topics [${topics.join(', ')}] Ready`);
}

async function waitClickHouse() {
  const cfg = kubeConfig();
  const cluster = process.env.OPENPANEL_CLUSTER;
  const keeper = process.env.OPENPANEL_KEEPER;
  const expectedCh = Number(process.env.OPENPANEL_SHARDS || 1) * Number(process.env.OPENPANEL_REPLICAS || 1);
  const expectedKp = Number(process.env.OPENPANEL_KEEPER_REPLICAS || 1);
  const timeout = Number(process.env.OPENPANEL_TIMEOUT || 1800);
  await pollUntil(timeout, 'wait-ch', async () => {
    const kp = await k8sGet(cfg, `/apis/clickhouse.com/v1alpha1/namespaces/${cfg.ns}/keeperclusters/${encodeURIComponent(keeper)}`);
    if (!chReady(kp, expectedKp)) return `KeeperCluster/${keeper} not Ready`;
    const ch = await k8sGet(cfg, `/apis/clickhouse.com/v1alpha1/namespaces/${cfg.ns}/clickhouseclusters/${encodeURIComponent(cluster)}`);
    if (!chReady(ch, expectedCh)) return `ClickHouseCluster/${cluster} not Ready`;
    return true;
  });
  console.log(`ClickHouseCluster/${cluster} (${expectedCh}) and KeeperCluster/${keeper} (${expectedKp}) Ready`);
}

async function chQuery(host, sql, password) {
  const body = Buffer.from(sql, 'utf8');
  const res = await request(host, {
    method: 'POST',
    headers: {
      'Content-Type': 'text/plain; charset=utf-8',
      'Content-Length': body.length,
      'X-ClickHouse-User': 'openpanel',
      'X-ClickHouse-Key': password,
    },
  }, body);
  if (res.status < 200 || res.status >= 300) {
    const err = new Error(`ClickHouse HTTP ${res.status}: ${res.text.slice(0, 200)}`);
    if (res.status >= 400 && res.status < 500 && res.status !== 408 && res.status !== 429) err.fatal = true;
    throw err;
  }
  return res.text.trim();
}

async function initClickHouse() {
  const hosts = (process.env.OPENPANEL_CH_HOSTS || '').split(',').map((s) => s.trim()).filter(Boolean);
  const db = (process.env.OPENPANEL_CH_DB || 'openpanel').trim();
  const password = process.env.CLICKHOUSE_PASSWORD || '';
  const timeout = Number(process.env.OPENPANEL_TIMEOUT || 1800);
  if (!DB_NAME_RE.test(db)) throw fatal(`Invalid ClickHouse database name: ${db}`);
  if (!password) throw fatal('CLICKHOUSE_PASSWORD is required');
  const tableCounts = new Map();

  for (const host of hosts) {
    let created = false;
    await pollUntil(timeout, `init-ch:${host}`, async () => {
      if (!created) {
        await chQuery(host, `CREATE DATABASE IF NOT EXISTS ${db} ENGINE = Atomic`, password);
        const engine = await chQuery(host, `SELECT engine FROM system.databases WHERE name = '${db}'`, password);
        if (engine !== 'Atomic') throw fatal(`${host}: non-Atomic database ${db} (${engine})`);
        created = true;
      }
      const visible = Number(await chQuery(host, "SELECT count() FROM clusterAllReplicas('default', system.clusters) WHERE cluster = 'default' AND is_local", password));
      if (visible !== hosts.length) return `cluster visibility ${visible}/${hosts.length}`;
      const pending = Number(await chQuery(host, "SELECT count() FROM system.asynchronous_loader WHERE status = 'PENDING' OR is_executing = 1 SETTINGS log_queries = 0", password));
      if (pending > 0) return `async loader pending=${pending}`;
      if (hosts.length > 1) {
        tableCounts.set(host, Number(await chQuery(host, `SELECT count() FROM system.tables WHERE database = '${db}'`, password)));
      }
      return true;
    });
  }

  if (hosts.length > 1) {
    const maxTables = Math.max(...hosts.map((h) => tableCounts.get(h) || 0));
    const empty = hosts.filter((h) => (tableCounts.get(h) || 0) === 0);
    if (maxTables >= 5 && empty.length > 0) {
      throw fatal(`Uninitialized ClickHouse member(s) ${empty.join(', ')} (0 tables vs ${maxTables}); initialize DDL before serving queries`);
    }
  }
  console.log(`ClickHouse ready (${hosts.length} node(s), db=${db})`);
}

function parseJsonEachRow(raw) {
  if (!raw) return [];
  return raw.split('\n').filter(Boolean).map((line) => JSON.parse(line));
}

function findMvSourceTable(createQuery, db, depsByTable) {
  const afterAs = String(createQuery || '').split(/\bAS\s+/i).slice(1).join(' AS ');
  const matches = [...afterAs.matchAll(/\bFROM\s+(?:`?([A-Za-z_][A-Za-z0-9_]*)`?\.)?`?([A-Za-z_][A-Za-z0-9_]*)`?/gi)];
  for (const m of matches) {
    const srcDb = m[1];
    const srcTable = m[2];
    if ((!srcDb || srcDb === db) && depsByTable.has(srcTable)) {
      return srcTable;
    }
  }
  return null;
}

async function reattachOrphanedMaterializedViews() {
  const hosts = (process.env.OPENPANEL_CH_HOSTS || '').split(',').map((s) => s.trim()).filter(Boolean);
  const db = (process.env.OPENPANEL_CH_DB || 'openpanel').trim();
  const password = process.env.CLICKHOUSE_PASSWORD || '';
  if (!DB_NAME_RE.test(db)) throw fatal(`Invalid ClickHouse database name: ${db}`);
  if (!hosts.length || !password) throw fatal('OPENPANEL_CH_HOSTS and CLICKHOUSE_PASSWORD are required');

  for (const host of hosts) {
    const tables = parseJsonEachRow(await chQuery(
      host,
      `SELECT name, dependencies_table FROM system.tables WHERE database = '${db}' FORMAT JSONEachRow`,
      password,
    ));
    const depsByTable = new Map(tables.map((t) => [t.name, new Set(t.dependencies_table || [])]));
    const mvs = parseJsonEachRow(await chQuery(
      host,
      `SELECT name, create_table_query FROM system.tables WHERE database = '${db}' AND engine = 'MaterializedView' FORMAT JSONEachRow`,
      password,
    ));

    const reattached = [];
    for (const mv of mvs) {
      if (!DB_NAME_RE.test(mv.name)) throw fatal(`Invalid MaterializedView name: ${mv.name}`);
      const srcTable = findMvSourceTable(mv.create_table_query, db, depsByTable);
      if (!srcTable || depsByTable.get(srcTable).has(mv.name)) continue;
      if (!DB_NAME_RE.test(srcTable)) throw fatal(`Invalid source table name: ${srcTable}`);
      await chQuery(host, `DETACH TABLE ${db}.${mv.name} SYNC`, password);
      await chQuery(host, `ATTACH TABLE ${db}.${mv.name}`, password);
      console.log(`Reattached MaterializedView ${db}.${mv.name} -> ${db}.${srcTable} on ${host}`);
      reattached.push({ mvName: mv.name, srcTable });
    }

    if (reattached.length > 0) {
      const updated = parseJsonEachRow(await chQuery(
        host,
        `SELECT name, dependencies_table FROM system.tables WHERE database = '${db}' FORMAT JSONEachRow`,
        password,
      ));
      const updatedDeps = new Map(updated.map((t) => [t.name, new Set(t.dependencies_table || [])]));
      const missing = reattached.filter(({ mvName, srcTable }) => !updatedDeps.get(srcTable)?.has(mvName));
      if (missing.length > 0) {
        throw fatal(`Failed to reattach MaterializedView(s) on ${host}: ${missing.map((m) => `${m.mvName}->${m.srcTable}`).join(', ')}`);
      }
    }
  }
}

async function migrateCode() {
  const rawUrl = (process.env.CLICKHOUSE_URL || '').trim();
  const migrateHost = (process.env.OPENPANEL_CH_MIGRATE_HOST || '').trim();
  if (!rawUrl) throw fatal('CLICKHOUSE_URL is required');
  const url = new URL(rawUrl.split(',')[0].trim());
  if (migrateHost) {
    url.hostname = migrateHost;
    url.port = '8123';
  }
  const result = spawnSync('bun', ['scripts/migrate-code.ts'], {
    cwd: '/app/packages/db',
    stdio: 'inherit',
    env: { ...process.env, CLICKHOUSE_URL: url.toString() },
  });
  if ((result.status ?? 1) !== 0) {
    process.exit(result.status ?? 1);
  }
  await reattachOrphanedMaterializedViews();
}

const cmd = process.argv[2];
const commands = {
  'wait-prior': waitPrior,
  'wait-migration': waitMigration,
  'wait-kafka': waitKafka,
  'wait-ch': waitClickHouse,
  'init-ch': initClickHouse,
  'migrate-code': migrateCode,
};

if (!commands[cmd]) {
  console.error(`Unknown command: ${cmd}`);
  process.exit(2);
}

Promise.resolve(commands[cmd]()).catch((err) => {
  console.error(err.message || err);
  process.exit(1);
});
