// HTTP-Rand: Geheimnis, Herkunft, Grenzen, Antworten je Ausgang. Lauf, Weckruf und Tipp sind Attrappen.
import assert from 'node:assert/strict';
import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import http from 'node:http';
import { setTimeout as sleep } from 'node:timers/promises';
import { after, before, beforeEach, test } from 'node:test';
import { makeServer } from '../src/server.ts';
import type { PollStatus } from '../src/ingress/types.ts';
import type { KernServer } from '../src/server.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, LogFields, Opened, Registry, RunRequest } from '../src/types.ts';

const OPEN = { ok: true, final: false, state: 'running' };
const DONE = { ok: true, final: true, state: 'done', output: 'Hallo\nNEXT_STEP', error: null, events: [] };
const SECRET = 'test-fake-secret-with-32-characters';
const RUN = '11111111-2222-3333-4444-555555555555';
let port = 0;
let server: KernServer;
let opened: Opened | KernError;
// Antworten von agent.fn_run_collect der Reihe nach; die letzte gilt weiter.
let collected: JsonObject[] = [];
let lastTick: Date | null = null;
let stopping = false;
let dbDown = false;
let app: { listening: boolean } | null = null;
const INGRESS: PollStatus = { on: true, last_ok_at: '2026-06-11T08:00:00.000Z', failures: 3, blocked: 'conflict' };
const runs: RunRequest[] = [];
const collects: JsonObject[] = [];
const wakes: string[] = [];
const taps: object[] = [];
const services: object[] = [];
let served: JsonObject | KernError = {};
const alerts: string[] = [];
const logs: LogFields[] = [];

before(async () => {
  const guard = () => { if (dbDown) throw new KernError('db', 'db_unreachable'); };
  const db = { as: () => ({
    one: async () => { guard(); return { n: 2 }; },
    fn: async (name: string, p: JsonObject) => {
      if (name === 'agent.fn_run_collect') { collects.push(p); guard(); return collected.length > 1 ? collected.shift() : collected[0]; }
      guard(); return p.run_id === RUN ? { ok: true, run: { run_id: RUN } } : { ok: false, reason: 'not_found' };
    },
  }) } as unknown as Db;
  const registry = { agents: new Map([['demo', {}], ['aus', {}]]), tools: new Map([['a:b', {}]]), crons: new Map(), problems: [{ where: 'geheimer Ort', problem: 'x' }] } as unknown as Registry;
  server = makeServer({
    registry, db, secret: SECRET, agents: ['demo'], log: (_e, f = {}) => { logs.push(f); }, stopping: () => stopping,
    open: async (r) => { runs.push(r); if (opened instanceof KernError) throw opened; return opened; }, cronKeys: [{ key: 'demo.daily', enable_key: 'morning' }], lastTickAt: () => lastTick, ingress: () => INGRESS, app: () => app,
    wake: async ({ run_id }) => { wakes.push(run_id); throw new KernError('db', 'db_unreachable'); },
    service: async (p) => { services.push(p); if (served instanceof KernError) throw served; return served; },
    tap: async (p) => { taps.push(p); return { handled: true }; },
    alert: async (where) => { alerts.push(where); },
  });
  port = await server.listen(0, '127.0.0.1');
});
after(() => server.close(0));
// Der Lauf endet nie: Jede Antwort auf POST /runs kommt also vor seinem Ende.
beforeEach(() => { opened = { ok: true, run_id: RUN, outcome: new Promise(() => {}) }; collected = [OPEN]; lastTick = null; stopping = false; dbDown = false; served = { ok: true, prompt_id: 7 }; for (const l of [runs, collects, wakes, taps, services, alerts]) l.length = 0; });

function ask(method: string, path: string, o: { body?: unknown; raw?: string | Buffer; headers?: Record<string, string> } = {}): Promise<{ status: number; body: string; json: JsonObject; headers: http.IncomingHttpHeaders }> {
  const payload = o.raw ?? (o.body === undefined ? undefined : JSON.stringify(o.body));
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path, headers: { 'x-kern-secret': SECRET, ...(payload === undefined ? {} : { 'content-length': Buffer.byteLength(payload) }), ...o.headers } }, (res) => {
      let body = '';
      res.on('data', (c) => { body += c; });
      res.on('end', () => resolve({ status: res.statusCode!, body, json: body ? JSON.parse(body) as JsonObject : {}, headers: res.headers }));
    });
    req.on('error', reject);
    req.end(payload);
  });
}
// Schickt nur die Kopfzeilen: Eine Antwort kommt nur, wenn der Server den Inhalt nicht abwartet.
function headOnly(headers: Record<string, string>, path = '/runs'): Promise<number> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path, headers }, (res) => { resolve(res.statusCode!); req.destroy(); });
    req.on('error', reject);
    req.flushHeaders();
  });
}
const start = (more: JsonObject = {}, headers?: Record<string, string>) => ask('POST', '/runs', { body: { run_id: RUN, agent: 'demo', task: 'Hallo', chat_id: '900501', ...more }, ...(headers ? { headers } : {}) });
const collect = (wait = '', id = RUN) => ask('POST', `/runs/${id}/collect${wait}`);

async function asked(): Promise<void> {
  for (let i = 0; i < 400 && !collects.length; i++) await sleep(5);
  assert.ok(collects.length, 'keine Abfrage');
}

test('Geheimnis: ohne oder falsch gibt 401 ohne Inhalt, vor dem Lesen des Inhalts', async () => {
  for (const [method, path] of [['POST', '/runs'], ['POST', '/services'], ['POST', `/runs/${RUN}/collect`], ['POST', '/telegram/callback'], ['GET', `/runs/${RUN}`], ['GET', '/runs/egal']] as const) {
    for (const given of ['', 'falsch', `${SECRET}x`, SECRET.slice(1)]) {
      const r = await ask(method, path, { headers: { 'x-kern-secret': given }, ...(method === 'POST' ? { raw: '{}' } : {}) });
      assert.deepEqual([r.status, r.body], [401, ''], `${path} mit "${given}"`);
    }
  }
  assert.equal((await ask('POST', '/runs?secret=' + SECRET, { headers: { 'x-kern-secret': '' }, body: {} })).status, 401);
  for (const path of ['/runs', `/runs/${RUN}/collect`]) assert.equal(await headOnly({ 'x-kern-secret': 'falsch', 'content-length': '10' }, path), 401);
  assert.deepEqual([runs.length, collects.length, taps.length, services.length], [0, 0, 0, 0]);
  assert.ok(!JSON.stringify(logs).includes('falsch') && !JSON.stringify(logs).includes(SECRET));
});

test('Herkunft: Origin und fremder Host werden abgelehnt, auch mit Geheimnis', async () => {
  assert.equal((await start({}, { origin: 'http://127.0.0.1' })).status, 403);
  for (const host of ['evil.example', `evil.example:${port}`, '127.0.0.1:1']) assert.equal((await start({}, { host })).status, 403, host);
  assert.equal((await ask('GET', '/health', { headers: { host: 'evil.example' } })).status, 403);
  assert.equal((await start({}, { host: `localhost:${port}` })).status, 202);
  assert.equal(runs.length, 1);
});

test('Agent starten: 202, bevor der Lauf endet; nur fünf Angaben gehen weiter', async () => {
  const r = await start({ chat_id: 900501, role: 'owner', person_id: 'x', depth: 0, is_owner: true });
  assert.deepEqual([r.status, r.json], [202, { ok: true, run_id: RUN }]);
  assert.deepEqual(runs, [{ run_id: RUN, agent: 'demo', task: 'Hallo', chat_id: '900501', deliver: 'poll' }]);
  // Derselbe Lauf besteht schon.
  opened = { ok: true, run_id: RUN, outcome: null };
  const again = await start({ deliver: 'telegram' });
  assert.deepEqual([again.status, again.json, runs[1]!.deliver], [202, { ok: true, run_id: RUN }, 'telegram']);
});

test('Agent starten: jeder Fehler beim Anlegen hat seine Antwort', async () => {
  for (const [error, status] of [['unknown_agent', 404], ['run_id_conflict', 409], ['db_unreachable', 500]] as const) {
    opened = { ok: false, error };
    const r = await start();
    // Den Alarm gibt der Runner.
    assert.deepEqual([r.status, r.json, alerts], [status, { ok: false, error }, []]);
  }
  opened = new KernError('db', 'db_unreachable', { message: 'Inhalt' });
  const thrown = await start();
  assert.deepEqual([thrown.status, thrown.json, alerts], [500, { ok: false, error: 'db_unreachable' }, ['kern /runs']]);
});

test('Agent starten: hat der Aufrufer schon aufgelegt, beginnt kein Lauf', async () => {
  // Trennt die Verbindung genau dann, wenn der Inhalt ganz gelesen ist.
  const cut = (message: unknown): void => { const { request } = message as { request: http.IncomingMessage }; request.once('end', () => { request.socket.destroy(); }); };
  subscribe('http.server.request.start', cut);
  try { await assert.rejects(start()); } finally { unsubscribe('http.server.request.start', cut); }
  assert.deepEqual([runs.length, alerts], [0, []]);
  assert.equal((await start()).status, 202);
});

test('Agent starten: falsche Eingaben', async () => {
  for (const agent of ['fehlt', 'aus', '__proto__', 7, null]) assert.deepEqual([(await start({ agent })).status, (await start({ agent })).json.error], [404, 'unknown_agent']);
  for (const [more, error] of [[{ task: ' ' }, 'invalid_task'], [{ task: { a: 1 } }, 'invalid_task'], [{ chat_id: '-100' }, 'invalid_chat_id'], [{ chat_id: "1' OR 1" }, 'invalid_chat_id'], [{ chat_id: undefined }, 'invalid_chat_id'], [{ deliver: 'mail' }, 'invalid_deliver'],
    [{ run_id: undefined }, 'invalid_run_id'], [{ run_id: 7 }, 'invalid_run_id'], [{ run_id: `${RUN}0` }, 'invalid_run_id'], [{ run_id: "1' OR 1" }, 'invalid_run_id']] as [JsonObject, string][]) {
    const r = await start(more);
    assert.deepEqual([r.status, r.json.error], [400, error]);
  }
  assert.equal((await start({ chat_id: 'test_fall-1' })).status, 202);
  assert.deepEqual((await ask('POST', '/runs', { raw: '{kein json' })).json, { ok: false, error: 'invalid_json' });
  assert.equal((await ask('POST', '/runs', { raw: '[1]' })).status, 404);
  assert.equal(runs.length, 1);
});

test('Antwort abholen: sofort, nach dem Warten oder beim Ende; unbekannt gibt 404', async () => {
  // Ohne wait, mit einem Wert unter 0 und ohne Zahl: genau eine Abfrage.
  for (const wait of ['', '?wait=0', '?wait=-5', '?wait=bald', '?wait=']) {
    collects.length = 0;
    const r = await collect(wait);
    assert.deepEqual([r.status, r.json, collects], [200, OPEN, [{ run_id: RUN }]], wait);
  }
  collects.length = 0;
  let began = performance.now();
  assert.deepEqual((await collect('?wait=1')).json, OPEN);
  const took = performance.now() - began;
  assert.ok(took >= 950 && took < 2500 && collects.length >= 2 && collects.length <= 4, `${took} ms, ${collects.length} Abfragen`);

  collected = [OPEN, { ...OPEN, state: 'waiting' }, DONE];
  collects.length = 0;
  began = performance.now();
  const done = await collect('?wait=25');
  assert.deepEqual([done.status, done.json, collects.length], [200, DONE, 3]);
  assert.ok(performance.now() - began < 5000);

  collected = [{ ok: false, reason: 'not_found' }];
  for (const id of [RUN, 'abc']) assert.deepEqual([(await collect('?wait=25', id)).status, (await collect('', id)).json], [404, { ok: false, reason: 'not_found' }]);
});

test('Antwort abholen: nie länger als 25 Sekunden', async (t) => {
  t.mock.timers.enable({ apis: ['Date'] });
  const waiting = collect('?wait=9999');
  waiting.catch(() => {});
  await asked();
  t.mock.timers.tick(24_000);
  await sleep(1100);
  const until24 = collects.length;
  assert.ok(until24 >= 2, 'nach 24 s wartet er noch');
  t.mock.timers.tick(1_000);
  const end = await Promise.race([waiting, sleep(3000, null)]);
  assert.deepEqual([end?.json, collects.length - until24 <= 1], [OPEN, true]);
});

test('Antwort abholen: Verbindung weg, keine weitere Abfrage; ein Datenbank-Fehler gibt 500', async () => {
  const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: `/runs/${RUN}/collect?wait=25`, headers: { 'x-kern-secret': SECRET } });
  req.on('error', () => {});
  req.end();
  await asked();
  req.destroy();
  // Ab jetzt wäre die Antwort fertig: Jede weitere Abfrage gälte als abgeholt.
  collected = [DONE];
  await sleep(1200);
  assert.deepEqual([collects.length, alerts], [1, []]);

  dbDown = true;
  const down = await collect('?wait=25');
  assert.deepEqual([down.status, down.json, alerts, logs.at(-1)!.path], [500, { ok: false, error: 'db_unreachable' }, ['kern /runs/<id>/collect'], '/runs/<id>/collect']);
});

test('Inhalt über 256 KB: abgelehnt, mit und ohne Längenangabe', async () => {
  assert.equal(await headOnly({ 'x-kern-secret': SECRET, 'content-length': String(256 * 1024 + 1) }), 413);
  const status = await new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: '/runs', headers: { 'x-kern-secret': SECRET } }, (res) => { resolve(res.statusCode); req.destroy(); });
    req.on('error', reject);
    req.write(`{"agent":"demo","chat_id":"900501","task":"${'x'.repeat(256 * 1024)}`);
  });
  assert.deepEqual([status, runs.length], [413, 0]);
});

test('Weckruf: ohne Geheimnis, immer gleiche Antwort, ein Fehler dahinter bleibt innen', async () => {
  for (const path of [`/hitl/wake?run=${RUN}`, '/hitl/wake?run=quatsch', '/hitl/wake']) {
    const r = await ask('POST', path, { headers: { 'x-kern-secret': '' }, raw: '{"choice":"a"}' });
    assert.deepEqual([r.status, r.json], [202, { ok: true }], path);
  }
  assert.deepEqual(wakes, [RUN]);
  stopping = true;
  assert.equal((await ask('POST', `/hitl/wake?run=${RUN}`)).status, 202);
  assert.equal(wakes.length, 1);
});

test('Tipp: nur Knöpfe der Karten, Chat aus der Nachricht', async () => {
  const message = { chat: { id: 900501, type: 'private' } };
  assert.deepEqual((await ask('POST', '/telegram/callback', { body: { id: 'cb1', data: 'hitl:abc:a', from: { id: 1 }, message } })).json, { handled: true });
  assert.deepEqual(taps, [{ data: 'hitl:abc:a', chat_id: '900501', chat_type: 'private', callback_id: 'cb1' }]);
  for (const body of [{ data: 'rem:on:x', message }, { data: 'hitl:abc:a' }, {}, { data: 5, message }]) assert.deepEqual((await ask('POST', '/telegram/callback', { body })).json, { handled: false });
  assert.equal(taps.length, 1);
});

const serve = (more: JsonObject = {}) => ask('POST', '/services', { body: { run_id: RUN, service: 'demo:suchen', args: { id: 3 }, chat_id: '900501', ...more } });
test('Dienst ausführen: Die Antwort ist sein Ergebnis; nur vier Angaben gehen weiter', async () => {
  const r = await serve({ chat_id: 900501, role: 'owner', tap: 'x' });
  assert.deepEqual([r.status, r.json], [200, { ok: true, prompt_id: 7 }]);
  assert.deepEqual(services, [{ run_id: RUN, service: 'demo:suchen', args: { id: 3 }, chat_id: '900501' }]);
  for (const [more, error] of [[{ run_id: 'x' }, 'invalid_run_id'], [{ service: 3 }, 'invalid_service'], [{ args: '{}' }, 'invalid_args'], [{ args: [1] }, 'invalid_args'], [{ chat_id: '1; DROP' }, 'invalid_chat_id']] as [JsonObject, string][]) {
    const bad = await serve(more);
    assert.deepEqual([bad.status, bad.json], [400, { ok: false, error }]);
  }
  assert.equal(services.length, 1);
});

test('Dienst ausführen: Hält der Kern an, sagt er 503 ohne Meldung an den Owner, damit n8n noch einmal fragt', async () => {
  served = new KernError('run', 'stopped');
  assert.deepEqual([(await serve()).status, alerts], [503, []]);
  stopping = true;
  assert.deepEqual([(await serve()).status, services.length], [503, 1]);
});

test('Lauf nachsehen und Zustand', async () => {
  assert.deepEqual((await ask('GET', `/runs/${RUN}`)).json, { ok: true, run: { run_id: RUN } });
  assert.equal((await ask('GET', `/runs/${RUN.replace('1', '2')}`)).status, 404);
  assert.equal((await ask('GET', '/runs/abc')).status, 404);
  const healthy = await ask('GET', '/health', { headers: { 'x-kern-secret': '' } });
  assert.deepEqual([healthy.status, healthy.json], [200, { ok: true, agents: 2, tools: 1, crons: 0, problems: 1, waiting: 2, cron_keys: [{ key: 'demo.daily', enable_key: 'morning' }], last_tick_at: null, ingress: { ...INGRESS } }]);
  dbDown = true;
  const down = await ask('GET', '/health');
  assert.deepEqual([down.status, down.json.ok, down.json.error], [503, false, 'db_unreachable']);
  assert.deepEqual(down.json.ingress, { ...INGRESS }, 'auch ohne Datenbank sichtbar');
  dbDown = false;
  for (const listening of [true, false]) {
    app = { listening };
    const r = await ask('GET', '/health');
    assert.deepEqual([r.status, r.json.app], [200, { listening }], 'der Chat geht auch ohne Übersicht');
  }
  app = null;
  for (const [method, path] of [['POST', '/agent/run'], ['GET', '/runs'], ['GET', `/runs/${RUN}/collect`], ['POST', `/runs/${RUN}`], ['POST', '/health'], ['GET', '/'], ['DELETE', `/runs/${RUN}`]] as const) assert.equal((await ask(method, path)).status, 404, `${method} ${path}`);
});

test('Zustand: der Takt steht nach 180 Sekunden; vor dem ersten Durchgang zählt der Start des Dienstes', async (t) => {
  const seen = async () => { const { status, json } = await ask('GET', '/health'); return [status, json.ok, json.error, json.last_tick_at]; };
  t.mock.timers.enable({ apis: ['Date'], now: Date.now() });
  t.mock.timers.tick(170_000);
  assert.deepEqual(await seen(), [200, true, undefined, null]);
  t.mock.timers.tick(11_000);
  assert.deepEqual(await seen(), [503, false, 'scheduler_stalled', null]);
  lastTick = new Date(Date.now() - 180_000);
  assert.deepEqual(await seen(), [200, true, undefined, lastTick.toISOString()]);
  t.mock.timers.tick(1);
  assert.deepEqual(await seen(), [503, false, 'scheduler_stalled', lastTick.toISOString()]);
});

test('Unlesbare und unbekannte Adressen: 404 ohne Meldung an den Owner, der Text der Anfrage steht nirgends', async () => {
  const before = logs.length;
  for (const path of ['//[Bitte-hier-lang', '//', '///', '//[x', 'http://[', '/Bitte-hier-lang']) {
    for (const secret of ['', SECRET]) assert.equal((await ask('GET', path, { headers: { 'x-kern-secret': secret } })).status, 404, path);
  }
  assert.deepEqual([alerts, JSON.stringify(logs.slice(before)).includes('hier-lang')], [[], false]);
  // Ein Fehler hinter dem Geheimnis meldet den Weg, nie die Adresse.
  dbDown = true;
  assert.equal((await ask('GET', `/runs/${RUN}?Bitte-hier-lang`)).status, 500);
  assert.deepEqual([alerts, logs.at(-1)!.path], [['kern /runs/<id>'], '/runs/<id>']);
});

test('Beim Stopp: keine neuen Läufe, ein Tipp wird noch angenommen', async () => {
  stopping = true;
  const r = await start();
  assert.deepEqual([r.status, r.json, runs.length], [503, { ok: false, error: 'stopping' }, 0]);
  // Ein offener Lauf lässt sich nicht mehr abwarten, ein fertiger noch abholen.
  const waiting = await collect('?wait=25');
  assert.deepEqual([waiting.status, waiting.json], [503, { ok: false, error: 'stopping' }]);
  collected = [DONE];
  assert.deepEqual((await collect()).json, DONE);
  assert.deepEqual((await ask('POST', '/telegram/callback', { body: { data: 'hitl:abc:a', message: { chat: { id: 1, type: 'private' } } } })).json, { handled: true });
});
