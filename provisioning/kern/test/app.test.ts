// Eingang der Übersicht aus dem Internet: Seite, Köpfe, Schranken und Versand. Sollwerte der Köpfe an n8n gemessen; die Seite ist die, die der
// Ablauf core.main_app_serve ausliefert. Belegter Port und Beenden: main.test.ts.
import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import { cpSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { connect } from 'node:net';
import type { Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { brotliDecompressSync, gunzipSync } from 'node:zlib';
import { encodingFor, LIMITS, loadPage, makeApp } from '../src/app.ts';
import type { App, AppDeps } from '../src/app.ts';
import { KernError } from '../src/types.ts';
import type { Db, Json, JsonObject, Queryable, SendOptions } from '../src/types.ts';
import { collectLog, freePort, freshDb, household, OWNER, REPO, sleep, text, until } from './helpers.ts';

const PATH = 'app-11111111-2222-4333-8444-555555555555';
const URL_PATH = `/webhook/${PATH}`;
const PAGE_DIR = join(REPO, 'packages', 'core', 'build', 'app');
const KEY = Buffer.alloc(32, 0xab);
const SANDBOX = 'sandbox allow-downloads allow-forms allow-modals allow-orientation-lock allow-pointer-lock allow-popups allow-popups-to-escape-sandbox allow-presentation allow-scripts allow-top-navigation-by-user-activation allow-top-navigation-to-custom-protocols';
const PLAIN_ERROR = '{"ok":false,"code":"error"}';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let page: string;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await admin.many('DELETE FROM core.app_secret');
  await admin.many('INSERT INTO core.app_secret (id, webapp_key) VALUES (true, $1)', [KEY]);
  const { app_screens } = JSON.parse(readFileSync(join(REPO, 'packages/finance/manifest.json'), 'utf8')) as { app_screens: Record<string, JsonObject> };
  await admin.many('DELETE FROM core.app_screens');
  for (const [screen, s] of Object.entries(app_screens)) {
    if (screen !== '_comment') await admin.many('INSERT INTO core.app_screens (screen, package, handler_fn, ord, icon) VALUES ($1, $2, $3, $4, $5)', [screen, 'finance', s.handler_fn, s.ord, s.icon]);
  }
  // Ein Bildschirm, dessen Antwort sicher groß genug zum Komprimieren ist.
  await admin.many("CREATE FUNCTION core.fn_kern_big(jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT jsonb_build_object('ok', true, 'text', repeat('Zeile ', 600)) $$");
  await admin.many("INSERT INTO core.app_screens (screen, package, handler_fn, ord, icon) SELECT 'zzbig', 'finance', 'core.fn_kern_big', 99, icon FROM core.app_screens LIMIT 1");
  await admin.many("INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, app_allowed, package) VALUES ('open', 'core.fn_handle_open_cb', true, true, 'core') ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, app_allowed = true");
  page = await loadPage(PAGE_DIR);
});
after(async () => { await drop?.(); });

// Wie Telegram: Schlüssel, Reihenfolge und Trennzeichen aus core.fn_app_verify_init_data.
function signed(uid: number, more: { age?: number; forge?: boolean } = {}): string {
  const at = String(Math.floor(Date.now() / 1000) - (more.age ?? 0));
  const user = JSON.stringify({ id: uid, first_name: 'Test', language_code: 'de' });
  const hash = more.forge ? '0'.repeat(64) : createHmac('sha256', KEY).update(`auth_date=${at}\nuser=${user}`).digest('hex');
  return `auth_date=${at}&user=${encodeURIComponent(user)}&hash=${hash}`;
}

interface Setup { port: number; app: App; alerts: string[]; sent: { chat: string; text: string; opts: SendOptions }[]; rows: ReturnType<typeof collectLog>['rows'] }
const open = new Set<App>();
afterEach(async () => { for (const app of open) await app.close(0); open.clear(); });
async function serve(o: { tx?: Db['tx']; sendText?: (chat: string, body: string) => Promise<number[]>; limits?: Partial<typeof LIMITS>; path?: string | null; pageDir?: string } = {}): Promise<Setup> {
  const alerts: string[] = [];
  const sent: Setup['sent'] = [];
  const { log, rows } = collectLog();
  const port = await freePort();
  const tg = {
    sendText: async (chat: string, body: string, opts: SendOptions = {}) => { const ids = await (o.sendText?.(chat, body) ?? [7]); sent.push({ chat, text: body, opts }); return ids; },
    sendPhoto: async () => { throw new KernError('telegram', 'tg_400'); }, editText: async () => true, editCaption: async () => true,
  };
  const app = makeApp({
    path: o.path === undefined ? PATH : o.path, port, pageDir: o.pageDir ?? PAGE_DIR, log, limits: { ...LIMITS, ...o.limits },
    db: { tx: o.tx ?? ((role, work) => db.tx(role, work)) },
    alert: async (where, err) => { alerts.push(`${where} ${(err as KernError).code}`); },
    sender: { db, tg, log, http: { request: async () => { throw new KernError('http', 'http_unreachable'); } }, painterUrl: 'http://127.0.0.1:1' } as unknown as AppDeps['sender'],
  });
  open.add(app);
  await app.start();
  // Den gefundenen Port kann inzwischen ein anderer Test haben, dann antwortete dessen Attrappe.
  if (rows.some((r) => r.fields.code === 'app_port_busy')) { open.delete(app); await app.close(0); return serve(o); }
  return { port, app, alerts, sent, rows };
}
// Antwort der Datenbank-Funktion von Hand.
const answers = (r: Json | (() => Promise<Json>)): Db['tx'] => ((_role: unknown, work: (q: Queryable) => Promise<unknown>) => work({
  many: async () => [], one: async () => ({ r: typeof r === 'function' ? await r() : r }), fn: async () => assert.fail('nur fn_app_screen'),
} as unknown as Queryable)) as Db['tx'];

interface Reply { status: number; body: Buffer; headers: http.IncomingHttpHeaders }
function ask(port: number, method: string, o: { path?: string; body?: string | Buffer; headers?: Record<string, string> } = {}): Promise<Reply> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path: o.path ?? URL_PATH, agent: false, headers: { ...(o.body === undefined ? {} : { 'content-type': 'text/plain', 'content-length': String(Buffer.byteLength(o.body)) }), ...o.headers } }, (res) => {
      const chunks: Buffer[] = [];
      res.on('data', (c: Buffer) => { chunks.push(c); });
      res.on('end', () => { resolve({ status: res.statusCode!, body: Buffer.concat(chunks), headers: res.headers }); });
    });
    req.on('error', reject);
    req.end(o.body);
  });
}
const post = (s: Setup, body: string | Buffer | JsonObject, headers?: Record<string, string>) =>
  ask(s.port, 'POST', { body: typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body), ...(headers ? { headers } : {}) });
const jsonOf = (r: Reply): JsonObject => JSON.parse(r.body.toString('utf8')) as JsonObject;
const fromDb = async (body: string): Promise<JsonObject> => (await admin.one<{ r: JsonObject }>('SELECT core.fn_app_screen($1) AS r', [body]))!.r;
const codeIn = (r: Reply): unknown => [r.status, jsonOf(r).ok, jsonOf(r).code];

test('Die Seite ist byte-gleich mit der des ausgelieferten Ablaufs; der Renderer steht nur in ui_render.js', () => {
  const dir = join(REPO, 'packages/core/workflows');
  const file = readdirSync(dir).find((f) => f.endsWith('-core.main_app_serve.json'))!;
  const { nodes } = JSON.parse(readFileSync(join(dir, file), 'utf8')) as { nodes: { name: string; parameters: { responseBody?: string } }[] };
  const shipped = nodes.find((n) => n.name === 'Send page')!.parameters.responseBody!;
  const sha = (s: string): string => createHash('sha256').update(s, 'utf8').digest('hex');
  assert.deepEqual([Buffer.byteLength(page), sha(page)], [Buffer.byteLength(shipped), sha(shipped)]);
  assert.ok(!readFileSync(join(REPO, 'scripts/build/lib/build_helpers.ps1'), 'utf8').includes('function uiRender('));
});

test('Seite = index.html, darin ui_render.js wörtlich an seiner Stelle', async () => {
  const [html, renderer] = ['index.html', 'ui_render.js'].map((f) => readFileSync(join(PAGE_DIR, f), 'utf8')) as [string, string];
  const parts = html.split('/*__UI_RENDER_LIB__*/');
  assert.equal(parts.length, 2);
  assert.equal(page, parts.join(renderer.slice(0, -1)));
  // Ersatz-Zeichen von String.replace im Renderer bleiben Text.
  const dir = mkdtempSync(join(tmpdir(), 'kern-app-'));
  writeFileSync(join(dir, 'index.html'), 'a/*__UI_RENDER_LIB__*/b');
  writeFileSync(join(dir, 'ui_render.js'), "$& $' $1 $$\n");
  assert.equal(await loadPage(dir), "a$& $' $1 $$b");
});

test('GET: ganze Seite mit den Köpfen, die der Browser braucht; Frage-Teil, Schrägstrich am Ende und If-None-Match ändern nichts', async () => {
  const s = await serve();
  const plain = { 'content-security-policy': SANDBOX, 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', 'referrer-policy': 'no-referrer', vary: 'Accept-Encoding', 'content-length': String(Buffer.byteLength(page)) };
  for (const [name, o, more] of [
    ['einfach', {}, {}], ['Frage-Teil', { path: `${URL_PATH}?tgWebAppVersion=9` }, {}], ['Schrägstrich', { path: `${URL_PATH}/` }, {}],
    ['Ursprung null', { headers: { origin: 'null' } }, { 'access-control-allow-origin': 'null' }], ['fremder Ursprung', { headers: { origin: 'https://example.test' } }, { 'access-control-allow-origin': 'https://example.test' }],
    ['bedingt', { headers: { 'if-none-match': '"x"', range: 'bytes=0-9' } }, {}],
  ] as const) {
    const r = await ask(s.port, 'GET', o);
    const { date, connection, 'keep-alive': _alive, ...headers } = r.headers;
    assert.ok(date && connection, name);
    assert.deepEqual([r.status, headers], [200, { ...plain, ...more }], name);
    assert.ok(r.body.equals(Buffer.from(page)), name);
  }
});

test('Seite komprimiert, wenn der Browser es kann: br vor gzip, q=0 zählt als Nein', async () => {
  const s = await serve();
  for (const [accept, want, unpack] of [['gzip, deflate, br, zstd', 'br', brotliDecompressSync], ['gzip', 'gzip', gunzipSync], ['br;q=0, gzip;q=0.5', 'gzip', gunzipSync], ['deflate', undefined, (b: Buffer) => b]] as const) {
    const r = await ask(s.port, 'GET', { headers: { 'accept-encoding': accept } });
    assert.deepEqual([r.headers['content-encoding'], r.headers.vary, r.headers['content-length']], [want, 'Accept-Encoding', String(r.body.length)], accept);
    assert.ok(unpack(r.body).equals(Buffer.from(page)), accept);
    if (want) assert.ok(r.body.length < 25_000, `${accept}: ${r.body.length} Bytes`);
  }
  assert.deepEqual([undefined, '', 'BR', 'br ; q=0.0', 'x-br'].map((h) => encodingFor(h)), [null, null, 'br', null, null]);
});

test('Alles andere bekommt eine feste JSON-404 ohne den gefragten Pfad: innere Wege, falscher Pfad, HEAD, OPTIONS, PUT', async () => {
  const s = await serve();
  const want = '{"ok":false,"code":"not_found"}';
  const cases: [string, string][] = [
    ...['/', '/health', '/runs', '/services', '/hitl/wake?run=x', '/telegram/callback', '/healthz', '/webhook/', '/webhook', `/webhook/${PATH}/x`, `/webhook/${PATH}//`, `//webhook/${PATH}`, URL_PATH.toUpperCase(), `/webhook-test/${PATH}`,
      `/webhook/%61${PATH.slice(1)}`, `/webhook/${PATH.slice(0, -1)}6`, '/webhook-waiting/1', '//[x', '*'].flatMap((p): [string, string][] => [['GET', p], ['POST', p]]),
    ...['HEAD', 'OPTIONS', 'PUT', 'PATCH', 'DELETE'].map((method): [string, string] => [method, URL_PATH]),
  ];
  for (const [method, path] of cases) {
    const r = await ask(s.port, method, { path, headers: { origin: 'null' } });
    assert.deepEqual([r.status, r.body.toString(), r.headers['content-type'], r.headers['content-length']], [404, method === 'HEAD' ? '' : want, 'application/json; charset=utf-8', String(want.length)], `${method} ${path}`);
    assert.equal(r.headers['x-frame-options'], undefined);
  }
  assert.deepEqual([s.alerts, s.rows.filter((r) => r.event === 'ingress_error')], [[], []]);
});

test('POST: dieselbe Antwort wie die Datenbank, mit gespiegeltem Ursprung; kleine Antworten unkomprimiert, große komprimiert', async () => {
  const s = await serve();
  const good = JSON.stringify({ init_data: signed(OWNER) });
  const br = { origin: 'null', 'accept-encoding': 'gzip, br' };
  for (const [name, body, code, packed] of [
    ['Navigation', good, undefined, false], ['Bildschirm', JSON.stringify({ init_data: signed(OWNER), screen: 'zzbig' }), undefined, true],
    ['unbekannter Bildschirm', JSON.stringify({ init_data: signed(OWNER), screen: 'zz' }), 'unknown_screen', false], ['gefälscht', JSON.stringify({ init_data: signed(OWNER, { forge: true }) }), 'bad_signature', false],
    ['abgelaufen', JSON.stringify({ init_data: signed(OWNER, { age: 7200 }) }), 'expired', false],
    ['kein JSON', 'das ist kein JSON', 'malformed', false], ['leer', '', 'malformed', false], ['Formular', 'init_data=x&action=lang:xx', 'malformed', false], ['NUL als JSON', '{"init_data":"a\\u0000b"}', 'malformed', false],
  ] as const) {
    const r = await post(s, body, br);
    const raw = r.headers['content-encoding'] === 'br' ? brotliDecompressSync(r.body) : r.body;
    const got = JSON.parse(raw.toString('utf8')) as JsonObject;
    assert.deepEqual([r.status, got.code, r.headers['content-encoding']], [200, code, packed ? 'br' : undefined], name);
    assert.deepEqual(got, await fromDb(body), name);
    assert.deepEqual([r.headers['access-control-allow-origin'], r.headers['access-control-allow-credentials'], r.headers.vary, r.headers['cache-control'], r.headers['content-type'], r.headers['content-security-policy'], r.headers['x-frame-options']],
      ['null', undefined, 'Accept-Encoding', 'no-store', 'application/json; charset=utf-8', SANDBOX, undefined], name);
  }
  assert.equal((await post(s, good)).headers['access-control-allow-origin'], undefined, 'ohne Ursprung');
  assert.deepEqual(codeIn(await post(s, Buffer.from([0xff, 0xfe, 0x7b]))), [200, false, 'malformed'], 'kaputtes UTF-8');
  assert.deepEqual(s.alerts, []);
});

test('Rohes NUL, Unsinn der Datenbank oder ihr Ausfall: 200 mit code error, kein Alarm', async () => {
  const s = await serve();
  assert.deepEqual([(await post(s, 'a\0b')).body.toString(), (await post(s, 'a\0b')).status], [PLAIN_ERROR, 200]);
  for (const [name, tx] of [['weg', (async () => { throw new KernError('db', 'db_unreachable'); }) as Db['tx']], ['null', answers(null)], ['Text', answers('x')], ['Liste', answers([])]] as const) {
    const x = await serve({ tx });
    const r = await post(x, { init_data: 'x' }, { origin: 'null' });
    assert.deepEqual([r.status, r.body.toString(), r.headers['access-control-allow-origin'], x.alerts], [200, PLAIN_ERROR, 'null', []], name);
  }
  assert.deepEqual(s.alerts, []);
});

test('Inhalt: 64 KB gehen durch, ein Byte mehr ist 413, mit Länge schon vor dem Lesen', async () => {
  let asked = 0;
  const s = await serve({ tx: answers(async () => { asked++; return { ok: false, code: 'malformed' }; }) });
  assert.deepEqual([(await post(s, 'x'.repeat(65_536))).status, asked], [200, 1]);
  const early = await new Promise<number>((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port: s.port, method: 'POST', path: URL_PATH, headers: { 'content-length': '65537' } }, (res) => { resolve(res.statusCode!); req.destroy(); });
    req.on('error', reject);
    req.flushHeaders();
  });
  const chunked = await new Promise<number>((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port: s.port, method: 'POST', path: URL_PATH, headers: { 'transfer-encoding': 'chunked' } }, (res) => { resolve(res.statusCode!); req.destroy(); });
    req.on('error', reject);
    req.write('x'.repeat(65_537));
  });
  assert.deepEqual([early, chunked, asked, s.alerts], [413, 413, 1, []]);
});

// Meldet, wann der Server die Leitung kappt.
async function cutAfter(port: number, write: (c: Socket) => void): Promise<number> {
  const begun = Date.now();
  const c = connect(port, '127.0.0.1');
  c.on('error', () => {});
  c.on('data', () => {});
  await new Promise<void>((resolve) => { c.once('connect', () => { resolve(); }); });
  write(c);
  await new Promise<void>((resolve) => { c.once('close', () => { resolve(); }); });
  return Date.now() - begun;
}

test('Zu langsam: Wer nichts schickt, Kopf oder Inhalt nicht zu Ende bringt, verliert die Leitung; ein Rest in Häppchen hilft nicht', async () => {
  const s = await serve({ limits: { headersMs: 500, requestMs: 900 }, tx: answers({ ok: true }) });
  const drip = (c: Socket): void => { const t = setInterval(() => { c.write('x'); }, 50); c.once('close', () => { clearInterval(t); }); };
  const [silent, head, body] = await Promise.all([
    cutAfter(s.port, () => {}), cutAfter(s.port, (c) => { c.write(`GET ${URL_PATH} HTTP/1.1\r\nHost: x\r\nX-A: `); drip(c); }),
    cutAfter(s.port, (c) => { c.write(`POST ${URL_PATH} HTTP/1.1\r\nHost: x\r\nContent-Length: 5000\r\n\r\n`); drip(c); }),
  ]);
  for (const [name, ms, from] of [['still', silent, 400], ['Kopf', head, 400], ['Inhalt', body, 800]] as const) assert.ok(ms >= from && ms < 4_000, `${name}: ${ms} ms`);
  assert.deepEqual([(await ask(s.port, 'GET')).status, s.alerts], [200, []]);
  assert.ok(LIMITS.headersMs <= LIMITS.requestMs && LIMITS.requestMs <= 15_000);
});

test('Viele Anfragen auf einmal auf derselben Leitung: Einige bekommen ihre Antwort, bei einem Schwall ist die Leitung weg; nacheinander gehen beliebig viele', async () => {
  const s = await serve();
  // Zählt die Antworten, bis der Server die Leitung schließt.
  const burst = (count: number, path: string): Promise<number> => new Promise((resolve) => {
    const c = connect(s.port, '127.0.0.1');
    let got = '';
    c.on('error', () => {});
    c.on('data', (d) => { got += d.toString('latin1'); });
    c.once('close', () => { resolve(got.split('HTTP/1.1 ').length - 1); });
    c.write(`${`GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n`.repeat(count - 1)}GET ${path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n`);
  });
  assert.deepEqual([await burst(5, URL_PATH), await burst(5, '/x')], [5, 5]);
  for (const path of [URL_PATH, '/x']) { const n = await burst(500, path); assert.ok(n <= LIMITS.openPerConnection, `${n} Antworten`); }
  const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
  const ports = new Set<number | undefined>();
  for (let i = 0; i < 30; i++) {
    await new Promise<void>((resolve, reject) => {
      http.get({ host: '127.0.0.1', port: s.port, path: URL_PATH, agent }, (res) => { ports.add(res.socket.localPort); assert.equal(res.statusCode, 200); res.resume(); res.once('end', () => { resolve(); }); }).on('error', reject);
    });
  }
  agent.destroy();
  assert.deepEqual([ports.size, s.alerts], [1, []], 'eine Leitung für alle');
});

test('Schließen: Begonnenes wird samt Nachricht noch fertig, auch wenn die Leitung schon gekappt ist; was hängt, hält nur bis zur Frist auf', async (t) => {
  for (const finishes of [true, false]) {
    const gate = Promise.withResolvers<void>();
    t.after(() => { gate.resolve(); });
    let asked = false;
    const s = await serve({ tx: answers(async () => { asked = true; await gate.promise; return messages('Eins'); }) });
    const reply = post(s, { init_data: 'x' }).then(() => 'Antwort', () => 'gekappt');
    await until(() => asked, 'Abfrage läuft');
    const begun = Date.now();
    const closed = s.app.close(50, 600);
    assert.equal(await reply, 'gekappt');
    if (finishes) gate.resolve();
    await closed;
    const ms = Date.now() - begun;
    assert.deepEqual([s.sent.length, finishes ? ms < 500 : ms >= 590 && ms < 2_000], [finishes ? 1 : 0, true], `${ms} ms`);
  }
});

test('Hängt die Datenbank: höchstens vier Abfragen zugleich, jeder bekommt nach der Zeitgrenze eine Antwort, die Seite kommt weiter; danach geht es normal', async () => {
  let running = 0;
  let most = 0;
  let begun = 0;
  const gate = Promise.withResolvers<void>();
  const tx = answers(async () => { begun++; most = Math.max(most, ++running); await gate.promise; running--; return { ok: true, screens: [] }; });
  const s = await serve({ tx, limits: { databaseMs: 400, waiting: 3 } });
  const all = Array.from({ length: 12 }, () => post(s, { init_data: 'x' }));
  await until(() => running === 4, 'vier Abfragen');
  assert.equal((await ask(s.port, 'GET')).status, 200);
  assert.deepEqual((await Promise.all(all)).map((r) => r.body.toString()), Array(12).fill(PLAIN_ERROR));
  gate.resolve();
  await until(() => running === 0, 'alle fertig');
  await sleep(50);
  assert.deepEqual([most, begun], [4, 4], 'wer schon eine Absage hat, wird nicht nachträglich bearbeitet');
  assert.deepEqual([jsonOf(await post(s, { init_data: 'x' })), s.alerts], [{ ok: true, screens: [] }, []]);
});

test('Überlast: Abgewiesene Anfragen stehen gesammelt im Protokoll, eine Zeile je Zeitraum mit ihrer Anzahl; das Beenden schreibt den Rest', async () => {
  const gate = Promise.withResolvers<void>();
  let running = 0;
  const s = await serve({ tx: answers(async () => { running++; await gate.promise; return { ok: true }; }), limits: { waiting: 0, busyLogMs: 600 } });
  const lines = () => s.rows.filter((r) => r.event === 'ingress_error').map((r) => r.fields);
  const held = Array.from({ length: 4 }, () => post(s, { init_data: 'x' }));
  await until(() => running === 4, 'vier Abfragen');
  const refused = async (n: number) => { for (const r of await Promise.all(Array.from({ length: n }, () => post(s, { init_data: 'x' })))) assert.equal(r.body.toString(), PLAIN_ERROR); };
  await refused(30);
  await until(() => lines().length > 0, 'erste Zeile');
  assert.deepEqual(lines(), [{ where: 'app', code: 'app_busy', count: 30 }]);
  await sleep(700);
  assert.equal(lines().length, 1, 'ohne neue Abweisung keine neue Zeile');
  await refused(5);
  gate.resolve();
  await Promise.all(held);
  await s.app.close(0);
  assert.deepEqual(lines().slice(1), [{ where: 'app', code: 'app_busy', count: 5 }]);
  assert.equal(LIMITS.busyLogMs, 60_000);
});

test('Zu langsame Aktion: Die Datenbank bricht selbst ab und nimmt zurück, was die Seite als Fehler gemeldet bekam', async () => {
  let ended: unknown = null;
  const tx: Db['tx'] = (role, work) => db.tx(role, (q) => work({ ...q, many: q.many, fn: q.fn, one: async (sql, p) => {
    await q.many("INSERT INTO core.config (category, key, value, package) VALUES ('app', 'zz_kern_test', 'x', 'core')");
    await q.one('SELECT pg_sleep(5)');
    return q.one(sql, p);
  } })).catch((err: unknown) => { ended = err; throw err; });
  const s = await serve({ tx, limits: { databaseMs: 300 } });
  assert.equal((await post(s, { init_data: 'x' })).body.toString(), PLAIN_ERROR);
  assert.equal((await until(() => ended as KernError | null, 'Abfrage abgebrochen', 2_000)).code, 'db_57014');
  assert.deepEqual(await admin.many("SELECT 1 FROM core.config WHERE key = 'zz_kern_test'"), []);
});

const messages = (...texts: string[]): JsonObject => ({ ok: true, toast: 'Kommt.', close: true, send: { kind: 'message', messages: texts.map((t) => ({ chat_id: String(OWNER), text: t })), failed_toast: 'Ging nicht.' } });
const CLOSED = { ok: true, toast: 'Kommt.', close: true };
const FAILED = { ok: false, toast: 'Ging nicht.' };

test('Nachricht in den Chat: Die Seite bekommt ihre Antwort erst, wenn Telegram angenommen hat', async () => {
  const gate = Promise.withResolvers<number[]>();
  let began = false;
  const s = await serve({ tx: answers(messages('Eins')), sendText: () => { began = true; return gate.promise; } });
  let answered = false;
  const reply = post(s, { init_data: 'x' }).then((r) => { answered = true; return r; });
  await until(() => began, 'Versand beginnt');
  await sleep(150);
  assert.equal(answered, false);
  gate.resolve([7]);
  assert.deepEqual([jsonOf(await reply), s.sent.map((x) => [x.chat, x.text, x.opts.unasked])], [CLOSED, [[String(OWNER), 'Eins', undefined]]]);
});

test('Mehrere Nachrichten: Scheitert die erste, geht nichts weiter hinaus; scheitert eine spätere, schließt die Seite trotzdem, und der Owner erfährt es', async () => {
  for (const [bad, want, sent, alerts] of [['Eins', FAILED, [], []], ['Zwei', CLOSED, ['Eins', 'Drei'], ['kern app tg_502']], ['', CLOSED, ['Eins', 'Zwei', 'Drei'], []]] as const) {
    const s = await serve({ tx: answers(messages('Eins', 'Zwei', 'Drei')), sendText: async (_chat, body) => { if (body === bad) throw new KernError('telegram', 'tg_502'); return [7]; } });
    assert.deepEqual([jsonOf(await post(s, { init_data: 'x' })), s.sent.map((x) => x.text), s.alerts], [want, sent, alerts], bad || 'alle kommen an');
  }
  for (const send of [{ kind: 'message', messages: [], failed_toast: 'Ging nicht.' }, { kind: 'neu', failed_toast: 'Ging nicht.' }]) {
    const s = await serve({ tx: answers({ ok: true, toast: 'Kommt.', close: true, send }) });
    assert.deepEqual([jsonOf(await post(s, { init_data: 'x' })), s.sent], [FAILED, []], send.kind);
  }
});

test('Offene Frage: Sie geht mit ihren Knöpfen in den Chat; ist keine da oder nimmt Telegram sie nicht an, bleibt die Seite offen', async () => {
  const prompt = answers({ ok: true, toast: 'Kommt.', close: true, send: { kind: 'prompt', chat_id: String(OWNER), failed_toast: 'Ging nicht.' } });
  const none = await serve({ tx: prompt });
  assert.deepEqual([jsonOf(await post(none, { init_data: 'x' })), none.sent], [FAILED, []]);
  await admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_kern_cb', 'core') ON CONFLICT DO NOTHING");
  const { id } = (await admin.one<{ id: string }>(`INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
    VALUES ($1, 'kern_erika', 'agent.rat', 'kern', 'queued', '{"lines": [{"kind": "text", "text": "Welcher Kurs?"}]}', '[{"key": "yes", "label": "Ja"}]') RETURNING id`, [String(OWNER)]))!;
  const s = await serve({ tx: prompt });
  assert.deepEqual(jsonOf(await post(s, { init_data: 'x' })), CLOSED);
  assert.deepEqual(s.sent.map((x) => [x.text, x.opts.buttons]), [['Welcher Kurs?', [[{ text: 'Ja', data: `q:${id}:yes` }]]]]);
  await admin.many("UPDATE agent.chat_prompts SET status = 'queued', message_id = NULL WHERE id = $1", [id]);
  const refused = await serve({ tx: prompt, sendText: async () => { throw new KernError('telegram', 'tg_502'); } });
  assert.deepEqual([jsonOf(await post(refused, { init_data: 'x' })), refused.alerts], [FAILED, []]);
});

test('Tipp auf einen Hinweis, ganzer Weg mit echter Datenbank: Erledigtes sagt es und lässt die Seite offen', async () => {
  const s = await serve();
  const r = jsonOf(await post(s, { init_data: signed(OWNER), action: 'open:price_up:1' }));
  assert.deepEqual([r.ok, r.close, r.toast, s.sent], [false, undefined, text('core.open.toast_gone'), []]);
});

test('Protokoll: nie Pfad, Anmeldung, Inhalt oder Beträge, auch nicht bei Fehlern', async () => {
  const secret = 'auth_date=1&user=erfunden&hash=00';
  const s = await serve({ tx: answers(messages('Du hast 1234,56 € frei')), sendText: async () => { throw new Error('1234,56 € an erfunden abgelehnt'); } });
  await post(s, { init_data: secret });
  await ask(s.port, 'GET', { path: '/webhook/fremd-9876' });
  const down = await serve({ tx: (async () => { throw new Error(secret); }) as Db['tx'] });
  await post(down, { init_data: secret });
  const all = JSON.stringify([s.rows, down.rows]);
  for (const word of [PATH, 'webhook', 'erfunden', 'auth_date', '1234', 'fremd', '9876']) assert.ok(!all.includes(word), word);
  assert.ok(down.rows.some((r) => r.event === 'ingress_error' && r.fields.where === 'app' && r.fields.code === 'internal_error'));
});

test('Ohne Pfad oder ohne vollständige Seite lauscht nichts; der Grund steht einmal im Protokoll', async () => {
  const codes = (s: Setup) => s.rows.filter((r) => r.event === 'ingress_error').map((r) => r.fields);
  const lost = await serve({ path: null, limits: { retryMs: 20 } });
  assert.deepEqual([lost.app.listening(), codes(lost)], [false, [{ where: 'app', code: 'app_path_missing' }]]);
  await assert.rejects(ask(lost.port, 'GET'));

  const dir = mkdtempSync(join(tmpdir(), 'kern-app-'));
  const half = await serve({ pageDir: dir, limits: { retryMs: 20 } });
  await sleep(120);
  assert.deepEqual([half.app.listening(), codes(half)], [false, [{ where: 'app', code: 'app_page_missing' }]]);
  cpSync(PAGE_DIR, dir, { recursive: true });
  writeFileSync(join(dir, 'index.html'), '<!doctype html>ohne Stelle');
  await until(() => codes(half).length === 2, 'zweiter Grund');
  assert.deepEqual(codes(half)[1], { where: 'app', code: 'app_page_invalid' });
  cpSync(PAGE_DIR, dir, { recursive: true });
  await until(() => half.app.listening(), 'Seite da');
  assert.equal((await ask(half.port, 'GET')).status, 200);
});
