// Dienst hinter einem Knopf, von n8n über POST /services gerufen, im ganzen Dienst mit echter Datenbank und ausgeschaltetem Eingang.
// Senden und den Knopf freigeben macht n8n; hier geht nichts in den Chat.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { cpSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { after, afterEach, before, beforeEach, test } from 'node:test';
import type { KernUnderTest } from '../src/main.ts';
import type { Db, JsonObject, Queryable } from '../src/types.ts';
import { call, CHILD, FIXTURE_PACKAGES, freshDb, household, kern, mocks, OWNER, STRANGER, until, waitingAlarms } from './helpers.ts';
import type { Mocks } from './helpers.ts';

const SERVICE = 'demo_svc:probe';
const probe = globalThis as unknown as { serviceRuns: { calls: JsonObject[]; gate: Promise<void> | null } };
let dir: string;
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
let k: KernUnderTest | null = null;

// Ein Dienst nur für Erwachsene, den der Test anhalten kann.
before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'kern-services-'));
  cpSync(FIXTURE_PACKAGES, dir, { recursive: true });
  mkdirSync(join(dir, 'demo_svc/kern/services'));
  writeFileSync(join(dir, 'demo_svc/kern/services/probe.ts'), `export default { timeoutS: 2, async run(ctx, { chatId, args }) {
    globalThis.serviceRuns.calls.push({ chatId, args });
    if (args.fails) throw new Error('kaputt');
    await globalThis.serviceRuns.gate;
    return { ok: true, prompt_id: 41, word: args.word };
  } };`);
  // Die kopierten Werkzeuge zeigen mit einem relativen Weg auf den Dienst.
  const types = JSON.stringify(pathToFileURL(join(import.meta.dirname, '../src/types.ts')).href);
  for (const name of readdirSync(dir, { recursive: true, encoding: 'utf8' }).filter((f) => f.endsWith('.ts'))) {
    const path = join(dir, name);
    writeFileSync(path, readFileSync(path, 'utf8').replace(/'[^']*\/src\/types\.ts'/g, types));
  }
  const file = join(dir, 'demo_svc/manifest.json');
  const manifest = JSON.parse(readFileSync(file, 'utf8')) as { provides: { services: JsonObject } };
  manifest.provides.services.probe = { workflow: 'agent.demo_svc.sub_probe', permission: 'adults_only', description: 'x', inputs: {} };
  writeFileSync(file, JSON.stringify(manifest));
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await admin.many("INSERT INTO core.services (name, workflow_id, package, permission) VALUES ($1, 'kern', 'demo_svc', 'adults_only')", [SERVICE]);
  m = await mocks();
});
beforeEach(() => { probe.serviceRuns = { calls: [], gate: null }; });
afterEach(async () => { await k?.stop({ waitMs: 0 }); k = null; });
after(async () => { await m?.stop(); await drop?.(); });

const begin = async (): Promise<KernUnderTest> => (k = await kern({ db, packagesDir: dir, mocks: m }));
const ask = (on: KernUnderTest, more: JsonObject = {}) => call(on, 'POST', '/services', { run_id: randomUUID(), service: SERVICE, args: { word: 'Erle' }, chat_id: String(OWNER), ...more });
const stateOf = async (id: string) => (await admin.one<{ s: string }>("SELECT state || coalesce(' ' || error_code, '') AS s FROM agent.runs WHERE run_id = $1", [id]))?.s;
const RESULT = { ok: true, prompt_id: 41, word: 'Erle' };
const sent = (): number => m.tgCalls().length;

test('Ergebnis kommt als Antwort; wer noch einmal mit derselben Kennung fragt, bekommt dasselbe, gerechnet wird einmal', async () => {
  const on = await begin();
  const before = sent();
  const run_id = randomUUID();
  let release = (): void => {};
  probe.serviceRuns.gate = new Promise((resolve) => { release = resolve; });
  const first = ask(on, { run_id });
  await until(() => probe.serviceRuns.calls.length > 0, 'Dienst läuft');
  const second = ask(on, { run_id });
  release();
  for (const r of [await first, await second, await ask(on, { run_id })]) assert.deepEqual([r.status, r.body], [200, RESULT]);
  assert.deepEqual(probe.serviceRuns.calls, [{ chatId: String(OWNER), args: { word: 'Erle' } }]);
  assert.deepEqual([await stateOf(run_id), sent()], ['done', before]);
});

test('Nach einem Neustart ist der begonnene Lauf gescheitert: 503 beim Anhalten, danach ok:false, kein zweiter Lauf', async () => {
  const on = await begin();
  const run_id = randomUUID();
  probe.serviceRuns.gate = new Promise(() => {});
  const first = ask(on, { run_id });
  await until(() => probe.serviceRuns.calls.length > 0, 'Dienst läuft');
  await on.stop({ waitMs: 0 });
  assert.equal((await first).status, 503);
  const before = sent();
  const next = await begin();
  assert.deepEqual((await ask(next, { run_id })).body, { ok: false });
  assert.deepEqual([probe.serviceRuns.calls.length, await stateOf(run_id), sent()], [1, 'failed interrupted', before]);
});

test('Absender ohne Recht, abgeschaltetes Paket, unbekannter Dienst: ok:false, ohne dass etwas läuft', async () => {
  const on = await begin();
  for (const chat of [CHILD, STRANGER]) assert.deepEqual([(await ask(on, { chat_id: String(chat) })).body.error], ['not_permitted'], String(chat));
  await admin.many("UPDATE core.package_registry SET status = 'inactive' WHERE package = 'demo_svc'");
  try { assert.equal((await ask(on)).body.error, 'package_unavailable'); } finally { await admin.many("UPDATE core.package_registry SET status = 'active' WHERE package = 'demo_svc'"); }
  assert.equal(probe.serviceRuns.calls.length, 0);
  const r = await ask(on, { service: 'demo_svc:fehlt' });
  assert.deepEqual([r.status, r.body], [200, { ok: false }]);
});

test('Scheitern und Zeitgrenze: ok:false, der Lauf steht als gescheitert im Protokoll und der Owner erfährt es', async () => {
  const on = await begin();
  const [failed, late] = [randomUUID(), randomUUID()];
  assert.deepEqual((await ask(on, { run_id: failed, args: { fails: true } })).body, { ok: false });
  probe.serviceRuns.gate = new Promise(() => {});
  assert.deepEqual((await ask(on, { run_id: late })).body, { ok: false });
  assert.match((await stateOf(failed))!, /^failed /);
  assert.equal(await stateOf(late), 'failed run_timeout');
  assert.deepEqual((await waitingAlarms(admin)).slice(-2), [`${SERVICE} internal_error`, `${SERVICE} run_timeout`]);
});

test('Dieselbe Kennung für einen anderen Dienst: abgelehnt', async () => {
  const on = await begin();
  const { run_id } = await admin.fn<{ run_id: string }>('agent.fn_run_start', { kind: 'cron', name: 'demo.anderer' });
  assert.deepEqual([(await ask(on, { run_id })).body, probe.serviceRuns.calls.length], [{ ok: false }, 0]);
});
