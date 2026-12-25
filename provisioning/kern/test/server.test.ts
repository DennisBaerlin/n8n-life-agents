// HTTP-Rand: Geheimnis, Herkunft, Grenzen, Antworten je Ausgang. Lauf, Weckruf und Tipp sind Attrappen.
import assert from 'node:assert/strict';
import http from 'node:http';
import { after, before, beforeEach, test } from 'node:test';
import { makeServer } from '../src/server.ts';
import type { KernServer } from '../src/server.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, LogFields, Registry, RunOutcome, RunRequest } from '../src/types.ts';

const SECRET = 'test-fake-secret-with-32-characters';
const RUN = '11111111-2222-3333-4444-555555555555';
let port = 0;
let server: KernServer;
let outcome: RunOutcome | KernError;
let stopping = false;
let dbDown = false;
const runs: RunRequest[] = [];
const wakes: string[] = [];
const taps: object[] = [];
const alerts: string[] = [];
const logs: LogFields[] = [];

before(async () => {
  const guard = () => { if (dbDown) throw new KernError('db', 'db_unreachable'); };
  const db = { as: () => ({
    one: async () => { guard(); return { n: 2 }; },
    fn: async (_name: string, p: JsonObject) => { guard(); return p.run_id === RUN ? { ok: true, run: { run_id: RUN } } : { ok: false, reason: 'not_found' }; },
  }) } as unknown as Db;
  const registry = { agents: new Map([['demo', {}], ['aus', {}]]), tools: new Map([['a:b', {}]]), crons: new Map(), problems: [{ where: 'geheimer Ort', problem: 'x' }] } as unknown as Registry;
  server = makeServer({
    registry, db, secret: SECRET, agents: ['demo'], log: (_e, f = {}) => { logs.push(f); }, stopping: () => stopping,
    run: async (r) => { runs.push(r); if (outcome instanceof KernError) throw outcome; return outcome; },
    wake: async ({ run_id }) => { wakes.push(run_id); throw new KernError('db', 'db_unreachable'); },
    tap: async (p) => { taps.push(p); return { handled: true }; },
    alert: async (where) => { alerts.push(where); },
  });
  port = await server.listen(0, '127.0.0.1');
});
after(() => server.close(0));
beforeEach(() => { outcome = { status: 'done', run_id: RUN, output: 'Hallo', steps: [] }; stopping = false; dbDown = false; for (const l of [runs, wakes, taps, alerts]) l.length = 0; });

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
function headOnly(headers: Record<string, string>): Promise<number> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: '/agent/run', headers }, (res) => { resolve(res.statusCode!); req.destroy(); });
    req.on('error', reject);
    req.flushHeaders();
  });
}
const start = (more: JsonObject = {}, headers?: Record<string, string>) => ask('POST', '/agent/run', { body: { agent: 'demo', task: 'Hallo', chat_id: '900501', ...more }, ...(headers ? { headers } : {}) });

test('Geheimnis: ohne oder falsch gibt 401 ohne Inhalt, vor dem Lesen des Inhalts', async () => {
  for (const [method, path] of [['POST', '/agent/run'], ['POST', '/telegram/callback'], ['GET', `/runs/${RUN}`], ['GET', '/runs/egal']] as const) {
    for (const given of ['', 'falsch', `${SECRET}x`, SECRET.slice(1)]) {
      const r = await ask(method, path, { headers: { 'x-kern-secret': given }, ...(method === 'POST' ? { raw: '{}' } : {}) });
      assert.deepEqual([r.status, r.body], [401, ''], `${path} mit "${given}"`);
    }
  }
  assert.equal((await ask('POST', '/agent/run?secret=' + SECRET, { headers: { 'x-kern-secret': '' }, body: {} })).status, 401);
  assert.equal(await headOnly({ 'x-kern-secret': 'falsch', 'content-length': '10' }), 401);
  assert.deepEqual([runs.length, taps.length], [0, 0]);
  assert.ok(!JSON.stringify(logs).includes('falsch') && !JSON.stringify(logs).includes(SECRET));
});

test('Herkunft: Origin und fremder Host werden abgelehnt, auch mit Geheimnis', async () => {
  assert.equal((await start({}, { origin: 'http://127.0.0.1' })).status, 403);
  for (const host of ['evil.example', `evil.example:${port}`, '127.0.0.1:1']) assert.equal((await start({}, { host })).status, 403, host);
  assert.equal((await ask('GET', '/health', { headers: { host: 'evil.example' } })).status, 403);
  assert.equal((await start({}, { host: `localhost:${port}` })).status, 200);
  assert.equal(runs.length, 1);
});

test('Agent starten: nur vier Angaben gehen weiter', async () => {
  const r = await start({ chat_id: 900501, role: 'owner', person_id: 'x', depth: 0, is_owner: true });
  assert.deepEqual([r.status, r.json], [200, { ok: true, run_id: RUN, output: 'Hallo' }]);
  assert.deepEqual(runs, [{ agent: 'demo', task: 'Hallo', chat_id: '900501', deliver: 'poll' }]);
});

test('Agent starten: jeder Ausgang hat seine Antwort', async () => {
  outcome = { status: 'refused', error: 'household_only', output: 'Nur für Erwachsene' };
  assert.deepEqual([(await start()).status, (await start()).json], [200, { ok: false, error: 'household_only', output: 'Nur für Erwachsene' }]);
  outcome = { status: 'parked', run_id: RUN, token: 'geheimer-token' };
  const parked = await start({ deliver: 'telegram' });
  assert.deepEqual([parked.status, parked.json], [202, { ok: true, run_id: RUN, parked: true }]);
  outcome = { status: 'failed', run_id: RUN, code: 'max_iterations' };
  const failed = await start();
  assert.deepEqual([failed.status, failed.json, alerts], [500, { ok: false, error: 'max_iterations', run_id: RUN }, []]);
  outcome = new KernError('db', 'db_unreachable', { message: 'Inhalt' });
  const thrown = await start();
  assert.deepEqual([thrown.status, thrown.json, alerts], [500, { ok: false, error: 'db_unreachable' }, ['kern /agent/run']]);
});

test('Agent starten: falsche Eingaben', async () => {
  for (const agent of ['fehlt', 'aus', '__proto__', 7, null]) assert.deepEqual([(await start({ agent })).status, (await start({ agent })).json.error], [404, 'unknown_agent']);
  for (const [more, error] of [[{ task: ' ' }, 'invalid_task'], [{ task: { a: 1 } }, 'invalid_task'], [{ chat_id: '-100' }, 'invalid_chat_id'], [{ chat_id: "1' OR 1" }, 'invalid_chat_id'], [{ chat_id: undefined }, 'invalid_chat_id'], [{ deliver: 'mail' }, 'invalid_deliver']] as [JsonObject, string][]) {
    const r = await start(more);
    assert.deepEqual([r.status, r.json.error], [400, error]);
  }
  assert.equal((await start({ chat_id: 'test_fall-1' })).status, 200);
  assert.deepEqual((await ask('POST', '/agent/run', { raw: '{kein json' })).json, { ok: false, error: 'invalid_json' });
  assert.equal((await ask('POST', '/agent/run', { raw: '[1]' })).status, 404);
  assert.equal(runs.length, 1);
});

test('Inhalt über 256 KB: abgelehnt, mit und ohne Längenangabe', async () => {
  assert.equal(await headOnly({ 'x-kern-secret': SECRET, 'content-length': String(256 * 1024 + 1) }), 413);
  const status = await new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: '/agent/run', headers: { 'x-kern-secret': SECRET } }, (res) => { resolve(res.statusCode); req.destroy(); });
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

test('Lauf nachsehen und Zustand', async () => {
  assert.deepEqual((await ask('GET', `/runs/${RUN}`)).json, { ok: true, run: { run_id: RUN } });
  assert.equal((await ask('GET', `/runs/${RUN.replace('1', '2')}`)).status, 404);
  assert.equal((await ask('GET', '/runs/abc')).status, 404);
  const healthy = await ask('GET', '/health', { headers: { 'x-kern-secret': '' } });
  assert.deepEqual([healthy.status, healthy.json], [200, { ok: true, agents: 2, tools: 1, crons: 0, problems: 1, waiting: 2 }]);
  dbDown = true;
  const down = await ask('GET', '/health');
  assert.deepEqual([down.status, down.json.ok, down.json.error], [503, false, 'db_unreachable']);
  for (const [method, path] of [['GET', '/agent/run'], ['POST', '/health'], ['GET', '/'], ['DELETE', `/runs/${RUN}`]] as const) assert.equal((await ask(method, path)).status, 404, `${method} ${path}`);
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
  assert.deepEqual((await ask('POST', '/telegram/callback', { body: { data: 'hitl:abc:a', message: { chat: { id: 1, type: 'private' } } } })).json, { handled: true });
});
