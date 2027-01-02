// Telegram-Ausgang gegen einen eigenen kleinen Server: genaue Status-Codes, Abrisse und Kopfzeilen kann die Attrappe des Repos nicht.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { makeTelegram, makeUpdateSource, splitText, unaskedOnly } from '../src/telegram.ts';
import { KernError } from '../src/types.ts';
import type { TelegramOut } from '../src/types.ts';
import { coreValues } from './tool_bench.ts';

const TOKEN = 'test-fake-bot';
interface Call { method: string; type: string; body: Buffer; fields: Record<string, unknown> }
type Reply = { status?: number; body?: unknown; drop?: true };
let calls: Call[] = [];
let answers: Reply[] = [];
let logs: { event: string; [k: string]: unknown }[] = [];
let waits: number[] = [];
let nextId = 0;
let tg: TelegramOut;

const server = http.createServer((req, res) => {
  const chunks: Buffer[] = [];
  req.on('data', (c: Buffer) => chunks.push(c));
  req.on('end', () => {
    const body = Buffer.concat(chunks);
    const type = String(req.headers['content-type'] ?? '');
    const fields: Record<string, unknown> = type.startsWith('application/json') ? JSON.parse(body.toString('utf8'))
      : Object.fromEntries([...body.toString('latin1').matchAll(/name="(\w+)"\r\n\r\n([^\r]*)\r\n/g)].map((m) => [m[1]!, Buffer.from(m[2]!, 'latin1').toString('utf8')]));
    calls.push({ method: String(req.url).replace(`/bot${TOKEN}/`, ''), type, body, fields });
    const a = answers.shift() ?? {};
    if (a.drop) { req.socket.destroy(); return; }
    res.writeHead(a.status ?? 200, { 'content-type': 'application/json' });
    res.end(typeof a.body === 'string' ? a.body : JSON.stringify(a.body ?? { ok: true, result: { message_id: ++nextId } }));
  });
});
before(async () => { await new Promise<void>((r) => { server.listen(0, '127.0.0.1', r); }); });
after(() => { server.closeAllConnections(); server.close(); });

let quiet = false;
function reset(...next: Reply[]): void {
  calls = []; logs = []; waits = []; answers = next; nextId = 0;
  tg = makeTelegram({ baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}/`, token: TOKEN },
    { log: (event, fields) => { logs.push({ event, ...fields }); }, quiet: async () => quiet, wait: async (ms) => { waits.push(ms); } });
}
const texts = (): string[] => calls.map((c) => String(c.fields.text));

test('Text: reiner Text ohne parse_mode und ohne Vorschau der Links, Knöpfe als Tastatur, Kennung zurück', async () => {
  reset();
  assert.deepEqual(await tg.sendText('900501', 'A < B & C', { buttons: [[{ text: 'Ja', data: 'hitl:x:a' }, { text: 'Seite', url: 'https://example.org' }]], silent: true }), [1]);
  assert.deepEqual(calls[0]!.fields, { chat_id: '900501', text: 'A < B & C', disable_web_page_preview: true, disable_notification: true,
    reply_markup: { inline_keyboard: [[{ text: 'Ja', callback_data: 'hitl:x:a' }, { text: 'Seite', url: 'https://example.org' }]] } });
});

test('Ungefragtes ist außerhalb des Fensters still, eine Antwort nie; silent geht vor', async () => {
  reset();
  const tone = async (send: () => Promise<unknown>): Promise<unknown> => { calls = []; await send(); return calls[0]!.fields.disable_notification; };
  const own = unaskedOnly(tg);
  for (quiet of [true, false]) {
    const expected = quiet ? true : undefined;
    assert.equal(await tone(() => tg.sendText('900501', 'x', { unasked: true })), expected);
    assert.equal(await tone(() => own.sendText('900501', 'x')), expected);
    assert.equal(await tone(() => own.sendText('900501', 'x', { silent: true })), true);
    assert.equal(await tone(() => tg.sendText('900501', 'x')), undefined);
    calls = [];
    await own.sendPhoto('900501', Buffer.from('png'));
    assert.equal(/disable_notification/.test(calls[0]!.body.toString('latin1')), quiet);
  }
  quiet = false;
});

test('Teilen wie New-TelegramRelayChain; Knöpfe nur am letzten Teil', async () => {
  const values = coreValues('split_text');
  const long = Array.from({ length: 30 }, (_, i) => `Absatz ${i} ${'wort '.repeat(60 + i)}`.trim()).join('\n\n');
  for (const s of [long, 'x'.repeat(9000), `${'zeile\n'.repeat(1500)}ende`, 'wort '.repeat(3000).trim(), `kurz\n\n${'y '.repeat(2500)}\n\nEnde`, 'eins', long.slice(0, 3500), long.slice(0, 3501)]) {
    const compared = values.group(`${s.length} Zeichen, ${JSON.stringify(s.slice(0, 20))}`);
    await compared.same(splitText(s));
    compared.end();
  }
  values.check();
  reset();
  const ids = await tg.sendText('900501', long, { buttons: [[{ text: 'Ja', data: 'x' }]] });
  assert.ok(ids.length >= 3);
  assert.deepEqual(texts(), splitText(long));
  assert.ok(calls.every((c) => String(c.fields.text).length <= 3500));
  assert.deepEqual(calls.map((c) => 'reply_markup' in c.fields), calls.map((_, i) => i === calls.length - 1));
});

test('Teilen zerreißt kein Emoji', () => {
  const s = `a${'🎄'.repeat(4000)}`;
  const parts = splitText(s);
  assert.equal(parts.join(''), s);
  for (const p of parts) assert.ok(p.isWellFormed());
});

test('HTML bleibt bis 4096 sichtbare Zeichen ganz, darüber kommt der reine Text', async () => {
  reset();
  await tg.sendText('1', `<b>${'&amp;'.repeat(4000)}</b>`, { html: true });
  assert.equal(calls.length, 1);
  assert.equal(calls[0]!.fields.parse_mode, 'HTML');
  await tg.sendText('1', `<b>${'&lt; '.repeat(2500)}</b>`, { html: true });
  assert.ok(calls.length > 2);
  assert.ok(calls.every((c) => c.fields.disable_web_page_preview === true));
  assert.ok(calls.slice(1).every((c) => c.fields.parse_mode === undefined && /^(< )*<?$/.test(String(c.fields.text))));
});

test('429 wartet retry_after, 5xx und Abriss wiederholen, höchstens drei Versuche', async () => {
  reset({ status: 429, body: { ok: false, error_code: 429, parameters: { retry_after: 7 } } }, { status: 502, body: '<html>' });
  assert.deepEqual(await tg.sendText('1', 'x'), [1]);
  assert.equal(calls.length, 3);
  assert.ok(waits.includes(7000) && waits.includes(2000), String(waits));
  reset({ drop: true }, { status: 500 }, { status: 503 }, {});
  await assert.rejects(tg.sendText('1', 'x'), { kind: 'telegram', code: 'tg_503', status: 503 });
  assert.equal(calls.length, 3);
  reset({ status: 429, body: { ok: false, parameters: { retry_after: 3000 } } });
  await assert.rejects(tg.sendText('1', 'x'), { code: 'tg_429', retryAfterS: 3000 });
  assert.equal(calls.length, 1, 'eine lange Sperre wartet niemand ab');
});

test('once: genau ein Versuch, auch bei 429, 5xx und Abriss; das Feld geht nicht mit hinaus', async () => {
  const png = Buffer.from('png');
  const each: [string, () => Promise<unknown>][] = [
    ['sendMessage', () => tg.sendText('1', 'x', { once: true })],
    ['sendPhoto', () => tg.sendPhoto('1', png, { once: true })],
    ['sendDocument', () => tg.sendDocument('1', { name: 'a.md', mime: 'text/markdown', bytes: png }, { once: true })],
  ];
  for (const [method, send] of each) {
    for (const [bad, code] of [[{ status: 502 }, 'tg_502'], [{ drop: true }, 'tg_unreachable'], [{ status: 429, body: { ok: false, parameters: { retry_after: 1 } } }, 'tg_429']] as const) {
      reset(bad);
      await assert.rejects(send(), { kind: 'telegram', code });
      assert.deepEqual([calls.length, waits, logs], [1, [], [{ event: 'telegram_error', method, code, attempts: 1 }]], `${method} ${code}`);
    }
    reset();
    await send();
    assert.equal(calls.length, 1);
    assert.ok(!('once' in calls[0]!.fields));
  }
  // Mehrere Teile: jeder genau einmal, nach einem Fehler kommt keiner mehr.
  const long = `${'a '.repeat(1500)}\n\n${'b '.repeat(1500)}\n\n${'c '.repeat(1500)}`;
  reset({}, { status: 500 });
  await assert.rejects(tg.sendText('1', long, { once: true }), { code: 'tg_500' });
  assert.deepEqual(texts().map((s) => s[0]), ['a', 'b']);
});

test('kein zweiter Versuch nach 400; 200 mit ok:false ist kein Erfolg', async () => {
  reset({ status: 400, body: { ok: false, error_code: 400, description: 'geheim' } });
  await assert.rejects(tg.sendText('1', 'x'), (err: Error) => !String(err.message).includes('geheim') && !JSON.stringify(err).includes(TOKEN));
  assert.equal(calls.length, 1);
  assert.ok(!JSON.stringify(logs).includes(TOKEN) && !JSON.stringify(logs).includes('geheim'));
  reset({ body: { ok: false, error_code: 403 } });
  await assert.rejects(tg.sendText('1', 'x'), { code: 'tg_403' });
});

test('je Chat eine Nachricht je Sekunde, andere Chats warten nicht', async () => {
  reset();
  await tg.sendText('1', 'a'); await tg.sendText('2', 'b');
  assert.deepEqual(waits, []);
  await tg.sendText('1', 'c');
  assert.equal(waits.length, 1);
  assert.ok(waits[0]! > 500 && waits[0]! <= 1000, String(waits));
});

test('Foto: Datei als multipart, geschützt, Knöpfe; ein zweiter Versuch nach 1,5 s, keiner nach 4xx', async () => {
  const png = Buffer.from([0x89, 0x50, 0x4E, 0x47, 0, 255, 13, 10]);
  reset({ status: 504 });
  assert.equal(await tg.sendPhoto('900501', png, { caption: 'Zeile <x>', buttons: [[{ text: 'Ja', data: 'hitl:x:a' }]] }), 2);
  assert.equal(calls.length, 2);
  assert.ok(waits.includes(1500));
  const c = calls[1]!;
  assert.match(c.type, /^multipart\/form-data/);
  assert.ok(c.body.includes(png), 'Bytes unverändert');
  assert.equal(c.fields.protect_content, 'true');
  assert.equal(c.fields.caption, 'Zeile <x>');
  assert.deepEqual(JSON.parse(String(c.fields.reply_markup)), { inline_keyboard: [[{ text: 'Ja', callback_data: 'hitl:x:a' }]] });
  reset({ status: 500 }, { drop: true }, {});
  await assert.rejects(tg.sendPhoto('1', png), { code: 'tg_unreachable' });
  assert.equal(calls.length, 2);
  reset({ status: 413 });
  await assert.rejects(tg.sendPhoto('1', png), { code: 'tg_413' });
  assert.equal(calls.length, 1);
});

test('Dokument bleibt weiterleitbar; Sticker', async () => {
  reset();
  await tg.sendDocument('1', { name: 'liste.md', mime: 'text/markdown', bytes: Buffer.from('# x') }, { caption: 'Hier' });
  assert.equal(calls[0]!.fields.protect_content, undefined);
  assert.match(calls[0]!.body.toString('utf8'), /name="document"; filename="liste\.md"/);
  await tg.sendSticker('2', Buffer.from('webp'));
  assert.equal(calls[1]!.method, 'sendSticker');
});

test('Eingabefeld: force_reply am letzten Teil', async () => {
  reset();
  await tg.sendText('1', `${'x'.repeat(3500)}\n\nWas soll anders sein?`, { forceReply: true });
  assert.deepEqual(calls.map((c) => c.fields.reply_markup), [undefined, { force_reply: true, selective: true }]);
});

test('Abholen: genau die vereinbarte Anfrage, bis zum ersten Erfolg ohne Warten, Fehler mit Code, Abbruch von außen sofort', async () => {
  const update = { update_id: 7, message: { message_id: 1 } };
  reset({ body: { ok: true, result: [update] } }, { body: { ok: true, result: [] } }, { body: { ok: true, result: { url: 'https://example.org/hook' } } }, { body: { ok: true, result: { url: '' } } },
    { status: 409, body: { ok: false } }, { status: 429, body: { ok: false, parameters: { retry_after: 9 } } }, { body: { ok: true, result: 'x' } });
  const source = makeUpdateSource({ baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}`, token: TOKEN });
  const signal = new AbortController().signal;
  assert.deepEqual([await source.next(undefined, signal), await source.next(8, signal), await source.webhookUrl(), await source.webhookUrl()], [[update], [], 'https://example.org/hook', '']);
  const want = { limit: 100, allowed_updates: ['message', 'callback_query'] };
  assert.deepEqual(calls.map((c) => [c.method, c.fields]), [['getUpdates', { timeout: 0, ...want }], ['getUpdates', { offset: 8, timeout: 50, ...want }], ['getWebhookInfo', {}], ['getWebhookInfo', {}]]);
  for (const [code, after] of [['tg_409', null], ['tg_429', 9], ['tg_bad_answer', null]] as const) await assert.rejects(source.next(8, signal), (e: KernError) => e.code === code && e.retryAfterS === after, code);
  reset({ status: 409, body: { ok: false } }, { body: { ok: true, result: 'x' } }, { body: { ok: true, result: [] } }, { body: { ok: true, result: [] } });
  const late = makeUpdateSource({ baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}`, token: TOKEN });
  for (let i = 0; i < 4; i++) await late.next(undefined, signal).catch(() => {});
  assert.deepEqual(calls.map((c) => c.fields.timeout), [0, 0, 0, 50], 'ein gescheiterter Abruf zählt nicht');
  const silent = http.createServer(() => {});
  await new Promise<void>((r) => { silent.listen(0, '127.0.0.1', r); });
  try {
    const stop = new AbortController();
    const waiting = makeUpdateSource({ baseUrl: `http://127.0.0.1:${(silent.address() as AddressInfo).port}`, token: TOKEN }).next(8, stop.signal);
    silent.once('request', () => { stop.abort(new KernError('run', 'stopped')); });
    await assert.rejects(waiting, (e: KernError) => e.code === 'stopped');
  } finally { silent.closeAllConnections(); silent.close(); }
});

test('Anzeige-Aufrufe werfen nie; nur nach einem Abriss folgt sofort ein zweiter Versuch', async () => {
  const each: [string, () => Promise<unknown>, Record<string, unknown>][] = [
    ['setMessageReaction', () => tg.react('1', 5, '❤'), { chat_id: '1', message_id: 5, reaction: [{ type: 'emoji', emoji: '❤' }] }],
    ['editMessageText', () => tg.editText('1', 5, '<b>x</b>'), { chat_id: '1', message_id: 5, text: '<b>x</b>', parse_mode: 'HTML', disable_web_page_preview: true }],
    ['editMessageCaption', () => tg.editCaption('1', 5, 'x'), { chat_id: '1', message_id: 5, caption: 'x', parse_mode: 'HTML' }],
    ['editMessageText', () => tg.editText('1', 5, 'x', [[{ text: 'a', data: 'x:1' }]]), { chat_id: '1', message_id: 5, text: 'x', parse_mode: 'HTML', disable_web_page_preview: true, reply_markup: { inline_keyboard: [[{ text: 'a', callback_data: 'x:1' }]] } }],
    ['editMessageCaption', () => tg.editCaption('1', 5, 'x', [[{ text: 'a', data: 'x:1' }]]), { chat_id: '1', message_id: 5, caption: 'x', parse_mode: 'HTML', reply_markup: { inline_keyboard: [[{ text: 'a', callback_data: 'x:1' }]] } }],
    ['editMessageReplyMarkup', () => tg.editButtons('1', 5, [[{ text: 'a', data: 'x:1' }]]), { chat_id: '1', message_id: 5, reply_markup: { inline_keyboard: [[{ text: 'a', callback_data: 'x:1' }]] } }],
    ['answerCallbackQuery', () => tg.answerCallback('77', 'Hallo'), { callback_query_id: '77', text: 'Hallo' }],
    ['sendMessageDraft', () => tg.showThinking('1'), { chat_id: '1', draft_id: 1, text: '' }],
  ];
  for (const [method, call, fields] of each) {
    for (const bad of [{ status: 400 }, { status: 502 }, { status: 429, body: { ok: false, parameters: { retry_after: 9 } } }]) {
      reset(bad);
      await call();
      assert.equal(calls.length, 1, method);
      assert.equal(calls[0]!.method, method);
      assert.deepEqual(calls[0]!.fields, fields);
      assert.equal(logs[0]!.event, 'telegram_error');
      assert.equal(waits.length, 0);
    }
    reset({ drop: true });
    await call();
    assert.deepEqual([calls.map((c) => c.fields), logs, waits], [[fields, fields], [], []], method);
    reset({ drop: true }, { drop: true }, {});
    await call();
    assert.deepEqual([calls.length, logs], [2, [{ event: 'telegram_error', method, code: 'tg_unreachable', attempts: 2 }]], method);
  }
  for (const call of [() => tg.react('1', 5, '❤'), () => tg.showThinking('1')]) {
    reset({ status: 400 });
    assert.deepEqual([await call(), await call()], [false, true], 'der Aufrufer erfährt, ob es angezeigt wird');
  }
});
