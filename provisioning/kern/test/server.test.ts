// HTTP-Rand: Herkunft, Zustand, und dass es sonst keinen Weg gibt. Datenbank, Zeitplaner und Eingang sind Attrappen.
import assert from 'node:assert/strict';
import http from 'node:http';
import { after, before, beforeEach, test } from 'node:test';
import { makeServer } from '../src/server.ts';
import type { PollStatus } from '../src/ingress/types.ts';
import type { KernServer } from '../src/server.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, LogFields, Registry } from '../src/types.ts';

const RUN = '11111111-2222-3333-4444-555555555555';
let port = 0;
let server: KernServer;
let lastTick: Date | null = null;
let dbDown = false;
let broken = false;
let asked = 0;
let app: { listening: boolean } | null = null;
const INGRESS: PollStatus = { on: true, last_ok_at: '2026-06-11T08:00:00.000Z', failures: 3, blocked: 'conflict' };
const alerts: string[] = [];
const logs: LogFields[] = [];

before(async () => {
  const db = { as: () => ({ one: async () => { asked++; if (dbDown) throw new KernError('db', 'db_unreachable'); return { n: 2 }; }, fn: async () => assert.fail('kein Weg führt hierher') }) } as unknown as Db;
  const registry = { agents: new Map([['demo', {}], ['aus', {}]]), tools: new Map([['a:b', {}]]), crons: new Map(), problems: [{ where: 'geheimer Ort', problem: 'x' }] } as unknown as Registry;
  server = makeServer({
    registry, db, log: (_e, f = {}) => { logs.push(f); }, cronKeys: [{ key: 'demo.daily', enable_key: 'morning' }], lastTickAt: () => lastTick, app: () => app,
    ingress: () => { if (broken) throw new Error('Bitte-hier-lang'); return INGRESS; },
    alert: async (where) => { alerts.push(where); },
  });
  port = await server.listen(0);
});
after(() => server.close(0));
beforeEach(() => { lastTick = null; dbDown = broken = false; asked = 0; app = null; alerts.length = logs.length = 0; });

function ask(method: string, path: string, o: { body?: string; headers?: Record<string, string> } = {}): Promise<{ status: number; body: string; json: JsonObject; headers: http.IncomingHttpHeaders }> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path, headers: { ...(o.body === undefined ? {} : { 'content-length': Buffer.byteLength(o.body) }), ...o.headers } }, (res) => {
      let body = '';
      res.on('data', (c) => { body += c; });
      res.on('end', () => resolve({ status: res.statusCode!, body, json: JSON.parse(body) as JsonObject, headers: res.headers }));
    });
    req.on('error', reject);
    req.end(o.body);
  });
}
const NOT_FOUND = { ok: false, error: 'not_found' };

test('Herkunft: Origin und fremder Host werden abgelehnt', async () => {
  assert.equal((await ask('GET', '/health', { headers: { origin: 'http://127.0.0.1' } })).status, 403);
  for (const host of ['evil.example', `evil.example:${port}`, '127.0.0.1:1']) assert.equal((await ask('GET', '/health', { headers: { host } })).status, 403, host);
  assert.equal(asked, 0);
  assert.equal((await ask('GET', '/health', { headers: { host: `localhost:${port}` } })).status, 200);
});

test('Zustand: Zahlen, Zeitpläne, Eingang und Übersicht; ohne Datenbank 503', async () => {
  const healthy = await ask('GET', '/health');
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

test('Jeder andere Weg antwortet 404, auch die früheren zum Starten, Abholen, Wecken und Tippen', async () => {
  for (const [method, path] of [
    ['POST', '/runs'], ['GET', '/runs'], ['GET', `/runs/${RUN}`], ['DELETE', `/runs/${RUN}`], ['POST', `/runs/${RUN}/collect`], ['POST', `/runs/${RUN}/collect?wait=25`],
    ['POST', '/services'], ['POST', '/hitl/wake'], ['POST', `/hitl/wake?run=${RUN}`], ['POST', '/telegram/callback'], ['POST', '/agent/run'], ['POST', '/health'], ['GET', '/health/'], ['GET', '/'],
  ] as const) {
    const r = await ask(method, path, method === 'POST' ? { body: '{}' } : {});
    assert.deepEqual([r.status, r.json], [404, NOT_FOUND], `${method} ${path}`);
  }
  assert.deepEqual([asked, alerts, logs], [0, [], []]);
});

test('Ein nicht gelesener Inhalt gilt nicht als nächste Anfrage: Die Verbindung endet', async () => {
  const status = await new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: '/runs', headers: { 'content-length': '1000000' } }, (res) => { resolve([res.statusCode, res.headers.connection]); req.destroy(); });
    req.on('error', reject);
    req.flushHeaders();
  });
  assert.deepEqual(status, [404, 'close']);
});

test('Unlesbare und unbekannte Adressen: 404 ohne Meldung an den Owner; ein Fehler innen gibt 500, sein Text steht nirgends', async () => {
  for (const path of ['//[Bitte-hier-lang', '//', '///', '//[x', 'http://[', '/Bitte-hier-lang']) assert.equal((await ask('GET', path)).status, 404, path);
  assert.deepEqual([alerts, logs], [[], []]);
  broken = true;
  const r = await ask('GET', '/health?Bitte-hier-lang');
  assert.deepEqual([r.status, r.json, alerts, logs], [500, { ok: false, error: 'internal_error' }, ['kern /health'], [{ where: 'server', code: 'internal_error' }]]);
});
