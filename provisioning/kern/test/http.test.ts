// HTTP nach außen: Sperre interner Ziele, Umleitungen, Grenzen. Gegenspieler sind eigene Server auf Loopback.
import assert from 'node:assert/strict';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { after, before, test } from 'node:test';
import { isPublicAddress, makeHttp, redirected } from '../src/http.ts';
import type { Address } from '../src/http.ts';
import type { KernError, LogFields } from '../src/types.ts';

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
  for (const a of ['8.8.8.8', '172.15.255.255', '172.32.0.1', '100.128.0.1', '2a00:1450:4001:82a::200e']) assert.equal(isPublicAddress(a), true, a);
  for (const a of ['127.0.0.1', '192.168.1.50', '169.254.169.254', '100.64.0.1', '0.0.0.0', '224.0.0.1', '255.255.255.255', '198.18.0.1',
    '::', '::1', 'fe80::1', 'fd00::1', 'ff02::1', '::ffff:127.0.0.1', '::ffff:8.8.8.8', '64:ff9b::7f00:1', '2002:7f00:1::', '2001:0:1::', '2001:db8::1', 'kein-ip', '']) assert.equal(isPublicAddress(a), false, a);
  // Heimnetz-Bereiche an ihren Rändern: gesperrt ist genau der Bereich, die Nachbarn sind öffentlich.
  for (const n of [9, 10, 11]) assert.equal(isPublicAddress(`${n}.1.2.3`), n !== 10, `${n}/8`);
  for (const n of [15, 16, 31, 32]) assert.equal(isPublicAddress(`172.${n}.0.1`), n < 16 || n > 31, `172.${n}/16`);
  for (const n of [167, 168, 169]) assert.equal(isPublicAddress(`192.${n}.0.1`), n !== 168, `192.${n}/16`);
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

test('Protokoll: nur Host, Status, Dauer, Code', () => {
  assert.ok(rows.length > 20);
  for (const row of rows) for (const key of Object.keys(row)) assert.ok(['host', 'status', 'ms', 'code'].includes(key), key);
  assert.ok(!JSON.stringify(rows).includes('titel') && !JSON.stringify(rows).includes('/innen'));
});
