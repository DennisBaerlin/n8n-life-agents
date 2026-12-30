// Abschrift: Google ist immer eine Attrappe, die Einstellung kommt aus der Datenbank. Die Kennungen ic35 bis ic40b sind die Fälle des n8n-Bausteins.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { inspect } from 'node:util';
import { makeHttp } from '../src/http.ts';
import { makeVoice } from '../src/media/voice.ts';
import { makeTelegramFiles } from '../src/telegram_file.ts';
import { KernError } from '../src/types.ts';
import type { FileReply, HttpClient, HttpRequest, Json, TelegramFiles } from '../src/types.ts';
import { collectLog, freshDb, startMock } from './helpers.ts';

const KEY = 'test-fake-google';
const HOST = 'generativelanguage.googleapis.com';
const AUDIO = Buffer.from([0x4f, 0x67, 0x67, 0x53, 0, 255, 13, 10]);
const unavailable = (reason: string, more = {}) => ({ ok: false, error: 'voice_unavailable', reason, ...more });
const EMPTY = { ok: false, error: 'voice_empty' };
const never = new AbortController().signal;

let t: Awaited<ReturnType<typeof freshDb>>;
const provider = (value: string) => t.admin.many(`INSERT INTO core.config (category, key, value) VALUES ('transcription', 'provider', $1)
  ON CONFLICT (category, key) DO UPDATE SET value = EXCLUDED.value`, [value]);
before(async () => { t = await freshDb(); await provider('google'); });
after(async () => { await t?.drop(); });

type Answer = { status?: number; body: Json } | Error | (() => Promise<never>);
const says = (text: string): Answer => ({ body: { candidates: [{ content: { parts: [{ text }] } }] } });
function setup(o: { file?: FileReply | TelegramFiles; answer?: Answer; key?: string | null } = {}) {
  const calls: HttpRequest[] = [];
  const loaded: string[] = [];
  const file = o.file ?? { ok: true, bytes: AUDIO, mime: 'audio/ogg' };
  const files: TelegramFiles = { fetch: async (id) => { loaded.push(id); return 'fetch' in file ? file.fetch(id) : file; } };
  const http: HttpClient = { async request(req) {
    calls.push(req);
    const a = o.answer ?? says('Hallo');
    if (a instanceof Error) throw a;
    if (typeof a === 'function') return a();
    const body = Buffer.from(JSON.stringify(a.body));
    return { status: a.status ?? 200, contentType: 'application/json', body, json: <T>() => a.body as T };
  } };
  return { calls, loaded, voice: makeVoice({ db: t.db, http, files, googleApiKey: o.key === null ? undefined : o.key ?? KEY }) };
}

test('Anfrage: ein Aufruf mit Anweisung und Datei, Schlüssel nur in der Kopfzeile, Art aus der Nachricht oder der Datei', async () => {
  for (const [mime, fromFile, sent] of [
    ['audio/mp4', 'audio/ogg', 'audio/mp4'], [undefined, 'audio/mpeg', 'audio/mpeg'], ['video/mp4', 'audio/mpeg', 'audio/mpeg'],
    [undefined, 'application/octet-stream', 'audio/ogg'], ['', null, 'audio/ogg'],
  ] as const) {
    const s = setup({ file: { ok: true, bytes: AUDIO, mime: fromFile } });
    assert.deepEqual(await s.voice.transcribe({ fileId: 'v1', mime }, never), { ok: true, text: 'Hallo' });
    assert.deepEqual(s.loaded, ['v1']);
    assert.deepEqual(s.calls, [{
      url: `https://${HOST}/v1beta/models/gemini-3.5-flash-lite:generateContent`, headers: { 'x-goog-api-key': KEY }, timeoutMs: 60_000, signal: never,
      json: { contents: [{ role: 'user', parts: [{ text: 'Generate a transcript of the speech, in the language spoken. If the recording contains no intelligible speech, answer with exactly <noise> and nothing else. Never invent words.' }, { inlineData: { mimeType: sent, data: AUDIO.toString('base64') } }] }] },
    }]);
  }
});

test('Antwort: Text zusammengesetzt, ohne Gedanken und gekürzt; leer ist kein Ausfall, ein Ausfall kein leerer Text', async () => {
  const parts = (...p: Json[]): Answer => ({ body: { candidates: [{ content: { parts: p } }] } });
  for (const [answer, want] of [
    [parts({ text: ' Wie hoch ist ' }, { text: 'Überlegung', thought: true }, { text: 'mein Kontostand?\n' }), { ok: true, text: 'Wie hoch ist mein Kontostand?' }],
    // ic40 und ic40b: ohne Text, ohne content
    [says(' \n'), EMPTY], [parts({ text: 'nur gedacht', thought: true }), EMPTY], [parts(), EMPTY], [{ body: { candidates: [{ content: { role: 'model' } }] } }, EMPTY],
    [{ body: { candidates: [{ finishReason: 'STOP' }] } }, EMPTY], [{ body: { candidates: [] } }, EMPTY], [{ body: {} }, EMPTY],
    [{ body: { promptFeedback: { blockReason: 'SAFETY' }, candidates: [{ content: { parts: [{ text: 'halb' }] } }] } }, EMPTY],
    // Aufnahmen ohne Sprache gibt Google nur als Kennzeichen zurück (gemessen); neben Worten bleibt es stehen.
    [says('<noise>'), EMPTY], [says('<noise>\n[noise]'), EMPTY], [says('<noise> Hallo'), { ok: true, text: '<noise> Hallo' }],
    // ic36
    [{ status: 404, body: { error: { message: 'geheim' } } }, unavailable('provider_error')], [{ ...says('x'), status: 500 } as Answer, unavailable('provider_error')],
    [new KernError('http', 'http_timeout'), unavailable('provider_error')], [new KernError('http', 'http_invalid_json'), unavailable('provider_error')],
  ] as [Answer, object][]) assert.deepEqual(await setup({ answer }).voice.transcribe({ fileId: 'v1' }, never), want, inspect(answer, { depth: 9 }));
  await assert.rejects(setup({ answer: new TypeError('Programmfehler') }).voice.transcribe({ fileId: 'v1' }, never), TypeError);
});

test('Ohne Anbieter, Schlüssel oder Datei geht nichts an Google; die Einstellung wirkt ohne Neustart', async () => {
  const s = setup();
  for (const value of ['other', '']) {
    await provider(value);
    assert.deepEqual(await s.voice.transcribe({ fileId: 'v1' }, never), unavailable('provider_missing', { provider: value }));
  }
  await provider('google');
  const noKey = setup({ key: null });
  assert.deepEqual(await noKey.voice.transcribe({ fileId: 'v1' }, never), unavailable('key_missing'));
  assert.deepEqual([s.loaded, noKey.loaded], [[], []], 'auch die Datei wird nicht geladen');
  const noFile = setup({ file: { ok: false, error: 'file too large (max 10 MB)' } });
  assert.deepEqual(await noFile.voice.transcribe({ fileId: 'v1' }, never), unavailable('file'));
  assert.deepEqual([s.calls, noKey.calls, noFile.calls], [[], [], []]);
  assert.equal((await s.voice.transcribe({ fileId: 'v1' }, never)).ok, true);
});

test('Abbruch: wirft den Grund, auch während die Datei lädt, und wird nie ein Ausfall', async () => {
  const reason = new Error('Stopp');
  const stuck: TelegramFiles = { fetch: () => new Promise(() => {}) };
  for (const at of ['before', 'file', 'google'] as const) {
    const stop = new AbortController();
    const s = setup({ ...(at === 'file' ? { file: stuck } : {}), answer: async () => { stop.abort(reason); throw new KernError('http', 'http_unreachable'); } });
    if (at === 'before') stop.abort(reason);
    const run = s.voice.transcribe({ fileId: 'v1' }, stop.signal);
    if (at === 'file') setTimeout(() => { stop.abort(reason); }, 100);
    await assert.rejects(run, at === 'google' ? { code: 'http_unreachable' } : reason);
    assert.deepEqual([s.loaded.length, s.calls.length], { before: [0, 0], file: [1, 0], google: [1, 1] }[at]);
  }
});

test('Mit echtem Datei- und Netz-Zugang: Dateityp aus .oga, Ladefehler, und der Schlüssel steht nie im Protokoll', async (c) => {
  const mock = await startMock('tests/mock_telegram/server.js', (port, logFile) => ({ N8NTEST_MOCK_TG_PORT: String(port), N8NTEST_MOCK_TG_LOG: logFile }));
  c.after(() => { mock.child.kill('SIGKILL'); });
  const { log, rows } = collectLog();
  const files = makeTelegramFiles({ baseUrl: mock.url, token: 'test-fake-bot' }, { log, wait: async () => {} });
  // ic39
  const s = setup({ file: files });
  assert.equal((await s.voice.transcribe({ fileId: 'mock_voice_speech' }, never)).ok, true);
  const sent = JSON.stringify(s.calls[0]!.json);
  assert.ok(sent.includes('"mimeType":"audio/ogg"') && sent.includes(Buffer.from('mock-audio:mock_voice_speech').toString('base64').slice(0, 24)), sent);
  // ic35
  assert.deepEqual(await s.voice.transcribe({ fileId: 'mock_bad_file' }, never), unavailable('file'));
  // Der Name zeigt auf den eigenen Rechner, dort lauscht nichts: Nach draußen geht keine Anfrage.
  const names: string[] = [];
  const http = makeHttp({ allow: [`https://${HOST}`] }, { log, resolve: async (host) => { names.push(host); return [{ address: '127.0.0.1', family: 4 }]; } });
  const got = await makeVoice({ db: t.db, http, files, googleApiKey: KEY }).transcribe({ fileId: 'mock_voice_speech' }, never);
  assert.deepEqual([got, names], [unavailable('provider_error'), [HOST]]);
  const last = rows.at(-1)!;
  assert.deepEqual([last.event, last.fields.host, last.fields.code], ['http_request', HOST, 'http_unreachable']);
  assert.ok(!inspect([got, rows], { depth: 9 }).includes(KEY));
});
