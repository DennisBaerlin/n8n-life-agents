// Datei von Telegram: eigener kleiner Server für genaue Fehler und Größen, dazu die Attrappe des Repos für die Adressen.
import assert from 'node:assert/strict';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { after, before, test } from 'node:test';
import { inspect } from 'node:util';
import { makeTelegramFiles } from '../src/telegram_file.ts';
import type { TelegramFiles } from '../src/types.ts';
import { collectLog, startMock } from './helpers.ts';
import type { LogRow } from './helpers.ts';

const TOKEN = 'test-fake-bot';
const MB = 1024 * 1024;
const NOTHING = { ok: false, error: 'no binary file received from Telegram' };
const TOO_LARGE = { ok: false, error: 'file too large (max 10 MB)' };

type Answer = { status?: number; body?: string | Buffer; drop?: true; cut?: true; location?: string; unsized?: true; open?: true };
let calls: { method: string; url: string; body: string }[] = [];
let lookups: Answer[] = [];
let downloads: Answer[] = [];
let waits: number[] = [];
let rows: LogRow[] = [];
let files: TelegramFiles;

const found = (path: unknown, size?: number): Answer => ({ body: JSON.stringify({ ok: true, result: { file_id: 'x', file_path: path, file_size: size } }) });
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    calls.push({ method: req.method!, url: req.url!, body });
    const a = (req.url!.startsWith('/file/') ? downloads : lookups).shift() ?? { status: 500 };
    if (a.drop) { req.socket.destroy(); return; }
    const bytes = Buffer.from(a.body ?? '');
    res.writeHead(a.status ?? 200, { ...(a.unsized ? {} : { 'content-length': a.cut ? bytes.length + 10 : bytes.length }), ...(a.location ? { location: a.location } : {}) });
    if (a.cut) { res.write(bytes, () => req.socket.destroy()); return; }
    if (a.open) { res.write(bytes); return; }
    res.end(bytes);
  });
});
let base = '';
before(async () => {
  await new Promise<void>((r) => { server.listen(0, '127.0.0.1', r); });
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});
after(() => { server.closeAllConnections(); server.close(); });

function reset(look: Answer[], load: Answer[] = [], baseUrl = `${base}/`): void {
  const log = collectLog();
  calls = []; waits = []; lookups = look; downloads = load; rows = log.rows;
  files = makeTelegramFiles({ baseUrl, token: TOKEN }, { log: log.log, wait: async (ms) => { waits.push(ms); } });
}
const paths = (): string[] => calls.map((c) => c.url);

test('Holen: erst getFile, dann der Pfad; Bytes unverändert, Art aus der Endung', async () => {
  const bytes = Buffer.from([0x25, 0x50, 0x44, 0x46, 0, 255, 13, 10]);
  reset([found('documents/file_12.pdf', 8)], [{ body: bytes }]);
  assert.deepEqual(await files.fetch(' AgAC-x_1 '), { ok: true, bytes, mime: 'application/pdf' });
  assert.deepEqual(calls, [
    { method: 'POST', url: `/bot${TOKEN}/getFile`, body: '{"file_id":"AgAC-x_1"}' },
    { method: 'GET', url: `/file/bot${TOKEN}/documents/file_12.pdf`, body: '' },
  ]);
  assert.deepEqual([waits, rows], [[], []]);
});

test('Art: aus der Endung, null ohne Endung, application/octet-stream bei einer unbekannten', async () => {
  for (const [path, mime] of [
    ['photos/file_1.jpg', 'image/jpeg'], ['photos/FILE.JPEG', 'image/jpeg'], ['a/b.png', 'image/png'], ['a/b.webp', 'image/webp'], ['a/b.gif', 'image/gif'],
    ['a/b.heic', 'image/heic'], ['a/b.heif', 'image/heif'], ['a/b.csv', 'text/csv'], ['a/b.xls', 'application/vnd.ms-excel'],
    ['a/b.xlsx', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'], ['a/b.txt', 'text/plain'], ['a/b.zip', 'application/zip'],
    ['documents/file_7', null], ['v1.2/file_7', null], ['a/b.constructor', 'application/octet-stream'], ['a/b.xyz', 'application/octet-stream'],
  ] as const) {
    reset([found(path)], [{ body: 'x' }]);
    assert.deepEqual(await files.fetch('id'), { ok: true, bytes: Buffer.from('x'), mime }, path);
  }
});

test('Ein Pfad mit Sonderzeichen bleibt ein Pfad', async () => {
  reset([found('documents/Mein Lebenslauf?#1.pdf')], [{ body: 'x' }]);
  assert.equal((await files.fetch('id')).ok, true);
  assert.equal(calls[1]!.url, `/file/bot${TOKEN}/documents/Mein%20Lebenslauf%3F%231.pdf`);
});

test('Ohne Kennung geht keine Anfrage hinaus', async () => {
  reset([]);
  for (const id of ['', '   ']) assert.deepEqual(await files.fetch(id), { ok: false, error: 'No file_id given.' });
  assert.equal(calls.length, 0);
});

test('Zweiter Versuch nach 3 s, für beide Schritte zusammen', async () => {
  const good = found('a/b.png');
  for (const [look, load, urls] of [
    [[{ status: 500 }, good], [{ body: 'x' }], 3], [[{ drop: true }, good], [{ body: 'x' }], 3], [[good, good], [{ status: 502 }, { body: 'x' }], 4],
    [[good, good], [{ drop: true }, { body: 'x' }], 4], [[good, good], [{ body: 'halb', cut: true }, { body: 'x' }], 4],
  ] as [Answer[], Answer[], number][]) {
    reset(look, load);
    assert.deepEqual(await files.fetch('id'), { ok: true, bytes: Buffer.from('x'), mime: 'image/png' });
    assert.deepEqual([calls.length, waits, rows.map((r) => r.event)], [urls, [3000], ['telegram_retry']]);
  }
});

test('Zwei Fehlversuche: fester Satz, nie eine Ausnahme, Code im Protokoll', async () => {
  const good = found('a/b.png');
  const twice = (a: Answer): Answer[] => [a, a];
  for (const [look, load, method, code] of [
    [twice({ status: 400, body: '{"ok":false,"error_code":400,"description":"geheim"}' }), [], 'getFile', 'tg_400'],
    [twice({ body: '{"ok":false,"error_code":403}' }), [], 'getFile', 'tg_403'],
    [twice({ body: '<html>' }), [], 'getFile', 'tg_500'],
    [twice({ drop: true }), [], 'getFile', 'tg_unreachable'],
    [twice(found(undefined)), [], 'getFile', 'tg_no_file_path'],
    [twice(found({ a: 1 })), [], 'getFile', 'tg_no_file_path'],
    [twice(good), twice({ status: 404, body: 'geheim' }), 'downloadFile', 'tg_404'],
    [twice(good), twice({ drop: true }), 'downloadFile', 'tg_unreachable'],
  ] as [Answer[], Answer[], string, string][]) {
    reset(look, load);
    assert.deepEqual(await files.fetch('id'), NOTHING, code);
    assert.deepEqual(rows, [
      { event: 'telegram_retry', fields: { method, code, attempt: 1, wait_ms: 3000 } }, { event: 'telegram_error', fields: { method, code, attempts: 2 } },
    ]);
    assert.deepEqual(waits, [3000]);
  }
  reset([], [], 'http://127.0.0.1:1');
  assert.deepEqual(await files.fetch('id'), NOTHING);
});

test('Leer und zu groß: eigene Sätze, kein zweiter Versuch', async () => {
  reset([found('a/b.pdf')], [{ body: '' }]);
  assert.deepEqual(await files.fetch('id'), { ok: false, error: 'empty file' });
  assert.equal(calls.length, 2);
  reset([found('a/b.pdf', 10 * MB + 1)]);
  assert.deepEqual(await files.fetch('id'), TOO_LARGE);
  assert.equal(calls.length, 1, 'die Angabe von Telegram genügt');
  // file_size ist nur eine Kann-Angabe.
  for (const unsized of [undefined, true] as const) {
    reset([found('a/b.pdf')], [{ body: Buffer.alloc(10 * MB + 1), unsized }]);
    assert.deepEqual(await files.fetch('id'), TOO_LARGE);
    assert.deepEqual([calls.length, waits], [2, []]);
    reset([found('a/b.pdf', 10 * MB)], [{ body: Buffer.alloc(10 * MB), unsized }]);
    const full = await files.fetch('id');
    assert.ok(full.ok && full.bytes.length === 10 * MB);
  }
  const started = performance.now();
  reset([found('a/b.pdf')], [{ body: Buffer.alloc(11 * MB), unsized: true, open: true }]);
  assert.deepEqual(await files.fetch('id'), TOO_LARGE);
  assert.ok(performance.now() - started < 5000, 'wartet das Ende der Übertragung nicht ab');
});

test('Der Bot-Schlüssel steht nie in Protokoll oder Rückgabe, auch nicht nach einer Umleitung', async () => {
  const seen: unknown[] = [];
  const good = found('a/b.png');
  const echo = `kaputt: /bot${TOKEN}/x`;
  for (const [look, load, baseUrl] of [
    [[{ status: 401, body: echo }, { status: 200, body: echo }], [], undefined], [[good, good], [{ status: 500, body: echo }, { drop: true }], undefined],
    [[good, good], [{ status: 302, location: `${base}/anderswo` }, { status: 307, location: `/anderswo/${TOKEN}` }], undefined],
    [[], [], 'http://127.0.0.1:1'], [[], [], 'gar keine Adresse'],
  ] as [Answer[], Answer[], string | undefined][]) {
    reset(look, load, baseUrl);
    seen.push(await files.fetch('id'), rows);
    assert.ok(!paths().some((p) => p.includes('anderswo')), 'keiner Umleitung wird gefolgt');
  }
  assert.ok(seen.length === 10 && !inspect(seen, { depth: 9 }).includes(TOKEN), inspect(seen, { depth: 9 }));
});

test('Gegen die Telegram-Attrappe des Repos', async (t) => {
  const mock = await startMock('tests/mock_telegram/server.js', (port, logFile) => ({ N8NTEST_MOCK_TG_PORT: String(port), N8NTEST_MOCK_TG_LOG: logFile }));
  t.after(() => { mock.child.kill('SIGKILL'); });
  reset([], [], mock.url);
  const pdf = await files.fetch('mock_noext_pdf');
  assert.ok(pdf.ok && pdf.mime === null && pdf.bytes.toString('latin1', 0, 5) === '%PDF-');
  const book = await files.fetch('mock_xlsname_book');
  assert.ok(book.ok && book.mime === 'application/vnd.ms-excel' && book.bytes.toString('latin1', 0, 2) === 'PK');
  const photo = await files.fetch('mock_photo_x');
  assert.ok(photo.ok && photo.mime === 'image/png' && photo.bytes.toString('latin1', 1, 4) === 'PNG');
  assert.deepEqual(await files.fetch('mock_bad_file'), NOTHING);
});
