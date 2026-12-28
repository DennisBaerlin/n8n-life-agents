import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { KernError, type Db, type JsonObject } from '../src/types.ts';
import { emptyUsage, makeUsageWriter, type UsageRow } from '../src/usage.ts';
import { collectLog, freshDb } from './helpers.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
before(async () => { t = await freshDb(); });
after(() => t.drop());

const row = (more: Partial<UsageRow> = {}): UsageRow => ({ ...emptyUsage(), wf: 'agent.demo_agent', model: 'claude-test', keepalive: false, status: 200, err: null, ...more });

test('eine Zeile je Anfrage kommt in core.llm_usage an', async () => {
  const { log, rows } = collectLog();
  const w = makeUsageWriter({ db: t.db, log });
  w.add(row({ input_tokens: 5, cache_creation_input_tokens: 100, ephemeral_1h_input_tokens: 80, cache_read_input_tokens: 50, output_tokens: 7, web_search_requests: 2 }));
  w.add(row({ status: 529, err: 'overloaded' }));
  w.add(row({ status: 0, err: 'unreachable', keepalive: true }));
  await w.flush();
  const saved = await t.admin.many<JsonObject>("SELECT to_jsonb(u) AS u FROM core.llm_usage u WHERE wf = 'agent.demo_agent' ORDER BY id");
  assert.deepEqual(rows, []);
  assert.equal(saved.length, 3, JSON.stringify(saved));
  const first = saved[0]!.u as JsonObject;
  assert.match(String(first.id), /^\d{13}-[0-9a-f]{6}-\d{6}$/);
  assert.equal(Object.values(first).includes(80), true, JSON.stringify(first));
  await w.flush();
});

test('Fehler der Datenbank wirft nicht; die Zeilen gehen beim nächsten Mal hinaus, einmal', async () => {
  const seen: JsonObject[][] = [];
  let down = true;
  const db = { as: () => ({ fn: (_n: string, p: JsonObject) => { if (down) return Promise.reject(new KernError('db', 'db_unreachable')); seen.push(p.rows as JsonObject[]); return Promise.resolve({}); } }) } as unknown as Db;
  const { log, rows } = collectLog();
  const w = makeUsageWriter({ db, log });
  w.add(row()); await w.flush();
  assert.deepEqual(rows, [{ event: 'db_error', fields: { where: 'usage', code: 'db_unreachable', rows: 1 } }]);
  down = false;
  w.add(row()); await w.flush(); await w.flush();
  assert.equal(seen.length, 1);
  assert.equal(new Set(seen[0]!.map((r) => r.id)).size, 2);
});

test('schreibt ohne flush von selbst nach einer Sekunde, gebündelt', async () => {
  const seen: number[] = [];
  const db = { as: () => ({ fn: (_n: string, p: JsonObject) => { seen.push((p.rows as JsonObject[]).length); return Promise.resolve({}); } }) } as unknown as Db;
  const w = makeUsageWriter({ db, log: () => {} });
  w.add(row()); w.add(row());
  await new Promise((r) => { setTimeout(r, 1200); });
  assert.deepEqual(seen, [2]);
});
