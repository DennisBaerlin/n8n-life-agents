// HTTP nach außen: Sperre interner Ziele, Umleitungen, Grenzen. Gegenspieler sind eigene Server auf Loopback.
import assert from 'node:assert/strict';
import { getEventListeners } from 'node:events';
import http from 'node:http';
import https from 'node:https';
import type { AddressInfo } from 'node:net';
import { after, before, mock, test } from 'node:test';
import { isPublicAddress, makeHttp, redirected } from '../src/http.ts';
import type { Address } from '../src/http.ts';
import { KernError } from '../src/types.ts';
import type { HttpRequest, LogFields } from '../src/types.ts';
import { until } from './helpers.ts';

let base = '';
let other = '';
let hits: { path: string; method: string; headers: http.IncomingHttpHeaders; body: string }[] = [];
const servers: http.Server[] = [];
async function listen(handler: http.RequestListener): Promise<string> {
  const server = http.createServer(handler);
  servers.push(server);
  await new Promise<void>((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}
before(async () => {
  const handler: http.RequestListener = (req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      const url = new URL(req.url!, 'http://x');
      hits.push({ path: url.pathname, method: req.method!, headers: req.headers, body });
      const to = url.searchParams.get('to');
      if (to) { res.writeHead(Number(url.searchParams.get('code') ?? 302), { location: to }).end(); return; }
      if (url.pathname === '/slow') return;
      if (url.pathname === '/stream') { res.writeHead(200); res.write('x'.repeat(600)); res.end('x'.repeat(600)); return; }
      res.writeHead(url.pathname === '/missing' ? 404 : 200, { 'content-type': 'application/json' }).end(url.pathname === '/text' ? 'kein json' : JSON.stringify({ path: url.pathname, body }));
    });
  };
  base = await listen(handler);
  other = await listen(handler);
});
after(() => { for (const s of servers) { s.closeAllConnections(); s.close(); } });

const rows: LogFields[] = [];
const client = (allow: string[], resolve?: (host: string) => Promise<Address[]>) => makeHttp({ allow }, { log: (_e, f = {}) => { rows.push(f); }, ...(resolve ? { resolve } : {}) });
const fails = (code: string) => (e: KernError) => e.kind === 'http' && e.code === code;

test('Welche Adressen öffentlich sind', () => {
  for (const a of ['8.8.8.8', '9.1.2.3', '11.1.2.3', '172.15.255.255', '172.32.0.1', '192.167.0.1', '192.169.0.1', '100.128.0.1', '2a00:1450:4001:82a::200e']) assert.equal(isPublicAddress(a), true, a);
  for (const a of ['127.0.0.1', '192.168.1.50', '169.254.169.254', '100.64.0.1', '0.0.0.0', '224.0.0.1', '255.255.255.255', '198.18.0.1',
    '::', '::1', 'fe80::1', 'fd00::1', 'ff02::1', '::ffff:127.0.0.1', '::ffff:8.8.8.8', '64:ff9b::7f00:1', '2002:7f00:1::', '2001:0:1::', '2001:db8::1', 'kein-ip', '']) assert.equal(isPublicAddress(a), false, a);
});

test('Eingestelltes Ziel: GET und POST, Status ohne Ausnahme, kein JSON', async () => {
  const http = client([base]);
  const r = await http.request({ url: `${base}/a?x=1` });
  assert.deepEqual([r.status, r.contentType, r.json()], [200, 'application/json', { path: '/a', body: '' }]);
  hits = [];
  await http.request({ url: `${base}/b`, json: { titel: 'Übung' }, headers: { 'x-test': '1' } });
  assert.deepEqual([hits[0]!.method, hits[0]!.body, hits[0]!.headers['content-type'], hits[0]!.headers['x-test']], ['POST', '{"titel":"Übung"}', 'application/json', '1']);
  assert.equal((await http.request({ url: `${base}/missing` })).status, 404);
  const text = await http.request({ url: `${base}/text` });
  assert.throws(() => text.json(), fails('http_invalid_json'));
});

test('Gesperrt: http, Loopback, interne Namen, Zugangsdaten in der Adresse', async () => {
  hits = [];
  const http = client([base], async (host) => (host === 'mixed.example' ? [{ address: '8.8.8.8', family: 4 }, { address: '192.168.1.50', family: 4 }] : [{ address: '127.0.0.1', family: 4 }]));
  const port = new URL(other).port;
  for (const url of [other, `https://127.0.0.1:${port}/`, `https://[::1]:${port}/`, `https://2130706433:${port}/`, `https://intern.example:${port}/`, 'https://mixed.example/', 'http://8.8.8.8/', 'file:///etc/passwd', 'gar keine', base.replace('//', '//u:p@')]) {
    await assert.rejects(http.request({ url }), fails('http_blocked'), url);
  }
  assert.equal(hits.length, 0);
});

test('Umleitung: nie nach innen, auch nicht auf ein eingestelltes Ziel', async () => {
  hits = [];
  const http = client([base, other], async () => [{ address: '127.0.0.1', family: 4 }]);
  // Auch ein eingestelltes Ziel ist nach einer Umleitung keins mehr.
  for (const to of [`${other}/innen`, `${base}/innen`, '/innen', `https://127.0.0.1:${new URL(other).port}/innen`, 'https://intern.example/innen']) {
    await assert.rejects(http.request({ url: `${base}/r?to=${encodeURIComponent(to)}` }), fails('http_blocked'), to);
  }
  assert.deepEqual([...new Set(hits.map((h) => h.path))], ['/r']);
});

test('Umleitung: Schlüssel und Inhalt bleiben beim ersten Ziel', () => {
  const from = { url: new URL('https://a.example/x'), method: 'POST', headers: { 'x-api-key': 'test-fake' }, body: '{}' };
  assert.deepEqual(redirected(from, 307, '/y'), { ...from, url: new URL('https://a.example/y') });
  assert.deepEqual(redirected(from, 303, '/y'), { ...from, url: new URL('https://a.example/y'), method: 'GET', body: undefined });
  const away = redirected(from, 302, 'https://b.example/y');
  assert.deepEqual([away.method, away.body, away.headers], ['GET', undefined, { 'accept-encoding': 'identity', 'user-agent': 'lifeagents-kern' }]);
  assert.throws(() => redirected(from, 307, 'https://b.example/y'), fails('http_blocked'));
});

test('Verbunden wird mit der geprüften Adresse, der Name bleibt im Host', async () => {
  hits = [];
  const asked: string[] = [];
  const target = `http://karten.example:${new URL(base).port}`;
  const http = client([target], async (host) => { asked.push(host); return [{ address: '127.0.0.1', family: 4 }]; });
  assert.equal((await http.request({ url: `${target}/x` })).status, 200);
  assert.deepEqual([asked, hits[0]!.headers.host], [['karten.example'], new URL(target).host]);
});

test('Grenzen: Größe mit und ohne Längenangabe, Zeit, nicht erreichbar', async () => {
  const http = client([base, 'http://127.0.0.1:1']);
  await assert.rejects(http.request({ url: `${base}/a`, maxBytes: 5 }), fails('http_too_large'));
  await assert.rejects(http.request({ url: `${base}/stream`, maxBytes: 1000 }), fails('http_too_large'));
  await assert.rejects(http.request({ url: `${base}/slow`, timeoutMs: 100 }), fails('http_timeout'));
  await assert.rejects(client([base], () => new Promise(() => {})).request({ url: 'https://haengt.example/', timeoutMs: 100 }), fails('http_timeout'));
  await assert.rejects(http.request({ url: 'http://127.0.0.1:1/' }), fails('http_unreachable'));
  await assert.rejects(client([], async () => []).request({ url: 'https://leer.example/' }), fails('http_unreachable'));
});

test('Vertraute Adresse: http im eigenen Netz, Umleitung im selben Ursprung behält Kopfzeilen und Inhalt', async () => {
  const http = client([]);
  const to = (path: string, code: number) => ({ url: `${base}/r?code=${code}&to=${encodeURIComponent(path)}`, trustedOrigin: base, headers: { authorization: 'test-fake' } });
  await assert.rejects(http.request({ url: `${base}/a` }), fails('http_blocked'), 'ohne Angabe bleibt die Sperre');
  hits = [];
  assert.equal((await http.request({ ...to('/ziel', 302) })).status, 200);
  assert.deepEqual(hits.map((h) => [h.path, h.method, h.headers.authorization]), [['/r', 'GET', 'test-fake'], ['/ziel', 'GET', 'test-fake']]);
  hits = [];
  await http.request({ ...to(`${base}/ziel`, 307), json: { frage: 1 } });
  assert.deepEqual(hits.map((h) => [h.method, h.body, h.headers.authorization]), [['POST', '{"frage":1}', 'test-fake'], ['POST', '{"frage":1}', 'test-fake']]);
  hits = [];
  await http.request({ ...to('/ziel', 303), json: { frage: 1 } });
  assert.deepEqual([hits[1]!.method, hits[1]!.body], ['GET', '']);
  const chain = ['/1', '/2', '/3', '/4'].reduceRight((next, path) => `${path}?to=${encodeURIComponent(next)}`, '/ende');
  await assert.rejects(http.request({ url: `${base}${chain}`, trustedOrigin: base }), fails('http_blocked'), 'höchstens drei Umleitungen');
});

test('Vertraute Adresse: nur genau der Ursprung der Anfrage, nur http und https, keine Zugangsdaten', async () => {
  hits = [];
  const http = client([], async () => [{ address: '127.0.0.1', family: 4 }]);
  const port = new URL(base).port;
  for (const [url, trustedOrigin] of [[`${base}/x`, other], [`${base}/x`, `${base}/`], [`${base}/x`, ''], [`${base}/x`, `https://127.0.0.1:${port}`], [`http://localhost:${port}/x`, base],
    ['file:///etc/passwd', 'null'], ['ftp://127.0.0.1/x', 'ftp://127.0.0.1'], [`${base.replace('//', '//u:p@')}/x`, base]] as const) {
    await assert.rejects(http.request({ url, trustedOrigin }), fails('http_blocked'), `${url} ${trustedOrigin}`);
  }
  assert.equal(hits.length, 0);
});

test('Vertraute Adresse: ein anderer Ursprung läuft durch die Sperre', async () => {
  hits = [];
  const http = client([other]);
  for (const to of [`${other}/innen`, base.replace('127.0.0.1', 'localhost'), base.replace('http:', 'https:')]) {
    await assert.rejects(http.request({ url: `${base}/r?to=${encodeURIComponent(to)}`, trustedOrigin: base, headers: { authorization: 'test-fake' } }), fails('http_blocked'), to);
  }
  assert.deepEqual([...new Set(hits.map((h) => h.path))], ['/r']);
});

// https auf eine öffentliche Adresse gibt es hier nicht: Der Aufruf landet beim eigenen Server, Ziel und Kopfzeilen bleiben die echten.
test('Vertraute Adresse: öffentlicher Ursprung bekommt keine Kopfzeilen, und zurück ins eigene Netz geht es nicht', async (t) => {
  hits = [];
  const away: { url: string; headers: unknown; address: unknown }[] = [];
  let answer = '/oeffentlich';
  const real = http.request;
  mock.method(https, 'request', ((url: URL, options: http.RequestOptions, done: (res: http.IncomingMessage) => void) => {
    const { lookup, headers, method } = options;
    let address: unknown;
    lookup!(url.hostname, {}, (_e, a) => { address = a; });
    away.push({ url: url.href, headers, address });
    return real(`${other}${answer}`, { method, headers }, done);
  }) as unknown as typeof https.request);
  t.after(() => mock.restoreAll());
  const kern = client([], async () => [{ address: '8.8.8.8', family: 4 }]);
  const start = { url: `${base}/r?to=${encodeURIComponent('https://fremd.example/y')}`, trustedOrigin: base, headers: { authorization: 'test-fake' } };
  assert.equal((await kern.request(start)).status, 200);
  assert.deepEqual(away, [{ url: 'https://fremd.example/y', headers: { 'accept-encoding': 'identity', 'user-agent': 'lifeagents-kern' }, address: '8.8.8.8' }]);
  assert.deepEqual(hits.map((h) => [h.path, h.headers.authorization]), [['/r', 'test-fake'], ['/oeffentlich', undefined]]);
  hits = [];
  answer = `/r?to=${encodeURIComponent(`${base}/zurueck`)}`;
  await assert.rejects(kern.request(start), fails('http_blocked'));
  assert.ok(!hits.some((h) => h.path === '/zurueck'));
  away.length = 0;
  await assert.rejects(kern.request({ url: 'https://fremd.example/', trustedOrigin: base }), fails('http_blocked'), 'auch eine öffentliche Adresse muss zur Angabe passen');
  assert.equal(away.length, 0);
});

test('Abbruch: sofort und mit dem Grund des Rufers, auch in einer Umleitung und bei der Namens-Auflösung', async () => {
  const reason = new KernError('run', 'stopped');
  const same = (e: unknown) => e === reason;
  const http = client([base]);
  const ended = async (req: HttpRequest, by = http): Promise<number> => {
    const stop = new AbortController();
    const running = assert.rejects(by.request({ ...req, signal: stop.signal }), same);
    await until(() => hits.some((h) => h.path === '/slow') || req.url.startsWith('https://'), 'Anfrage beim Server');
    const at = performance.now();
    stop.abort(reason);
    await running;
    return performance.now() - at;
  };
  hits = [];
  assert.ok(await ended({ url: `${base}/slow` }) < 1000);
  hits = [];
  assert.ok(await ended({ url: `${base}/r?to=${encodeURIComponent('/slow')}`, trustedOrigin: base }) < 1000);
  assert.deepEqual(hits.map((h) => h.path), ['/r', '/slow']);
  assert.ok(await ended({ url: 'https://haengt.example/' }, client([], () => new Promise(() => {}))) < 1000);
  assert.equal(rows.at(-1)!.code, 'aborted');
  hits = [];
  for (const by of [http, client([base], () => new Promise(() => {}))]) {
    await assert.rejects(by.request({ url: `${base}/a`, signal: AbortSignal.abort(reason) }), same, 'schon abgebrochen');
    await assert.rejects(by.request({ url: 'https://haengt.example/', signal: AbortSignal.abort(reason) }), same);
  }
  assert.equal(hits.length, 0);
  await assert.rejects(http.request({ url: `${base}/slow`, timeoutMs: 100, signal: new AbortController().signal }), fails('http_timeout'), 'die Zeitgrenze gilt weiter');
  assert.equal((await http.request({ url: `${base}/a`, signal: new AbortController().signal })).status, 200);
});

// Node hält ein solches Signal samt Zuhörer, bis die Zeitgrenze auslöst, und mit ihm den Inhalt der Antwort.
test('Fertige Anfrage: nichts hängt mehr am Signal, mit und ohne Signal des Rufers, auch nach einem Fehler', async (t) => {
  const made: AbortSignal[] = [];
  const [any, timeout] = [AbortSignal.any.bind(AbortSignal), AbortSignal.timeout.bind(AbortSignal)];
  t.mock.method(AbortSignal, 'any', (signals: AbortSignal[]) => { const s = any(signals); made.push(s); return s; });
  t.mock.method(AbortSignal, 'timeout', (ms: number) => { const s = timeout(ms); made.push(s); return s; });
  const http = client([base]);
  for (const more of [{}, { signal: new AbortController().signal }]) {
    made.length = 0;
    assert.equal((await http.request({ url: `${base}/a`, ...more })).status, 200);
    await assert.rejects(http.request({ url: `${other}/a`, ...more }), fails('http_blocked'));
    assert.equal(made.length, 'signal' in more ? 4 : 2);
    await until(() => made.every((s) => getEventListeners(s, 'abort').length === 0), 'kein Zuhörer mehr', 2000);
  }
});

test('Protokoll: nur Host, Status, Dauer, Code', () => {
  assert.ok(rows.length > 20);
  for (const row of rows) for (const key of Object.keys(row)) assert.ok(['host', 'status', 'ms', 'code'].includes(key), key);
  assert.ok(!JSON.stringify(rows).includes('titel') && !JSON.stringify(rows).includes('/innen') && !JSON.stringify(rows).includes('test-fake'));
});
