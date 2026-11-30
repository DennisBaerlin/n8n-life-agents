// Huelle des Bild-Malers (provisioning/card_renderer/server.mjs): Antworten und Grenzen gegen Fehlbedienung und Ueberlast,
// Ruhezustand (Mal-Prozess endet ohne Anfrage), Zeitgrenze. Echter Kind-Prozess, kein Netz nach aussen.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createServer } from '../../provisioning/card_renderer/server.mjs';

const CARDS = path.resolve(import.meta.dirname, '..', '..', 'packages', 'core', 'build', 'cards');
const ex = JSON.parse(fs.readFileSync(path.join(CARDS, 'examples', 'konten.json'), 'utf8'));
const quiet = () => {};
const servers = [];
// Zeitlimit grosszuegig: das erste Malen eines Servers ist ein Kaltstart des Mal-Prozesses und kann auf belasteter Maschine laenger
// als die 8 s der Vorgabe dauern (dann ein anderer Grund als erwartet). Die Zeitgrenze selbst prueft der Fall 'Zeitgrenze'.
async function start(opts) {
  const s = createServer(Object.assign({ templatesDir: CARDS, log: quiet, timeoutMs: 60000 }, opts));
  servers.push(s);
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  return 'http://127.0.0.1:' + s.address().port;
}
after(() => servers.forEach((s) => s.close()));
const post = (base, body) => fetch(base + '/render', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: typeof body === 'string' ? body : JSON.stringify(body) });
const ok = () => ({ template: 'list', theme: 'light', lang: 'de', data: ex.data });

test('health und ein Bild', async () => {
  const base = await start({});
  assert.deepEqual(await (await fetch(base + '/health')).json(), { ok: true });
  const r = await post(base, ok());
  assert.equal(r.status, 200);
  assert.equal(r.headers.get('content-type'), 'image/png');
  assert.equal(Buffer.from(await r.arrayBuffer()).subarray(1, 4).toString('latin1'), 'PNG');
});

test('Grenzen: Groesse, Zeilen, Feldlaenge, Form, Vorlage', async () => {
  const base = await start({});
  const reason = async (body) => { const r = await post(base, body); return r.status + ' ' + (await r.json()).reason; };
  assert.equal(await reason('x'.repeat(70 * 1024)), '422 bad_data');
  assert.equal(await reason('{kaputt'), '422 bad_data');
  const many = structuredClone(ex.data); many.groups[0].rows = Array.from({ length: 13 }, (_, i) => ({ symbol: '🏦', name: 'K' + i, value: '1,00 €' }));
  assert.equal(await reason(Object.assign(ok(), { data: many })), '422 bad_data');
  const long = structuredClone(ex.data); long.groups[0].rows[0].name = 'N'.repeat(201);
  assert.equal(await reason(Object.assign(ok(), { data: long })), '422 bad_data');
  assert.equal(await reason(Object.assign(ok(), { theme: 'pink' })), '422 bad_data');
  assert.equal(await reason(Object.assign(ok(), { lang: 'deutsch' })), '422 bad_data');
  assert.equal(await reason(Object.assign(ok(), { template: '../x' })), '422 bad_template');
  assert.equal(await reason(Object.assign(ok(), { template: 'unbekannt' })), '422 bad_template');
  assert.equal(await reason({ template: 'progress', theme: 'light', lang: 'de', data: { cells: 1e8, filled: 1 } }), '422 bad_data');
  assert.equal(await reason(Object.assign(ok(), { template: 'constructor' })), '422 bad_template');
  const zh = structuredClone(ex.data); zh.groups[0].rows[0].name = '你好';
  assert.equal(await reason(Object.assign(ok(), { data: zh })), '422 missing_glyph');
});

test('ein Bild zur Zeit, hoechstens 3 wartende, sonst busy', async () => {
  const base = await start({});
  const res = await Promise.all(Array.from({ length: 6 }, () => post(base, ok())));
  const codes = res.map((r) => r.status).sort();
  assert.deepEqual(codes.filter((c) => c === 200).length, 4, 'gemalt: ' + codes);
  assert.deepEqual(codes.filter((c) => c === 429).length, 2, 'abgelehnt: ' + codes);
});

test('Ruhezustand: Mal-Prozess endet ohne Anfrage und startet bei der naechsten neu', async () => {
  const s = createServer({ templatesDir: CARDS, log: quiet, idleMs: 300 });
  servers.push(s);
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  const base = 'http://127.0.0.1:' + s.address().port;
  assert.equal((await post(base, ok())).status, 200);
  assert.equal(s.painterRunning(), true);
  await new Promise((r) => setTimeout(r, 800));
  assert.equal(s.painterRunning(), false);
  assert.equal((await post(base, ok())).status, 200);
});

test('Zeitgrenze: Abbruch mit timeout', async () => {
  const base = await start({ timeoutMs: 1 });
  const r = await post(base, ok());
  assert.equal(r.status, 504);
  assert.equal((await r.json()).reason, 'timeout');
});
