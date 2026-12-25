// Auswahl und Malen der Bild-Karte: pickPictures und checkPictureSequence gegen den ausgelieferten Knoten 'Paint card' von core.sub_hitl_send.
// Die Daten der Vorlage object vergleicht card_text.test.ts mit dem Gate.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { checkPictureSequence, drawnEmoji, makePainter, pickPictures } from '../src/card_picture.ts';
import type { PaintResult } from '../src/card_picture.ts';
import { KernError } from '../src/types.ts';
import type { HttpClient, HttpReply, HttpRequest, PictureSpec } from '../src/types.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const send = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-core.sub_hitl_send.json'))!), 'utf8'));
const paintNode = send.nodes.find((n: { name: string }) => n.name === 'Paint card').parameters.jsCode as string;
const helpersOnly = paintNode.slice(0, paintNode.indexOf("const C = $('Read card')"));
const shipped = new Function(`${helpersOnly}\nreturn { pickPictures, checkPictureSequence };`)() as {
  pickPictures(c: PictureSpec[][], p: (s: PictureSpec) => Promise<unknown>): Promise<{ images?: unknown[]; candidate?: number; text?: string }>;
  checkPictureSequence(s: PictureSpec[], t: string[]): string;
};
const spec = (id: string, part = ''): PictureSpec => ({ template: 'object', data: { id, part }, caption: '' });
const png = (s: string): PaintResult => ({ ok: true, png: Buffer.from(s) });

test('Auswahl wie im ausgelieferten Knoten: zu hoch -> nächste Stufe, jeder andere Grund -> Text', async () => {
  const cands = [[spec('1')], [spec('2')], [spec('3a'), spec('3b')]];
  const cases: Record<string, PaintResult>[] = [
    { 1: png('1') },
    { 1: { ok: false, reason: 'too_tall' }, 2: png('2') },
    { 1: { ok: false, reason: 'too_tall' }, 2: { ok: false, reason: 'too_tall' }, '3a': png('a'), '3b': png('b') },
    { 1: { ok: false, reason: 'too_tall' }, 2: { ok: false, reason: 'too_tall' }, '3a': png('a'), '3b': { ok: false, reason: 'budget' } },
    { 1: { ok: false, reason: 'unreachable' } },
    { 1: { ok: false, reason: 'too_tall' }, 2: { ok: false, reason: 'too_tall' }, '3a': { ok: false, reason: 'too_tall' } },
  ];
  for (const c of cases) {
    const calls: string[][] = [[], []];
    const paint = (i: number) => async (s: PictureSpec) => { calls[i]!.push(String(s.data.id)); return c[String(s.data.id)]!; };
    const mine = await pickPictures(cands, paint(0));
    const theirs = await shipped.pickPictures(cands, paint(1));
    assert.deepEqual(calls[0], calls[1], 'dieselben Mal-Aufträge');
    assert.equal('text' in mine ? mine.text : null, theirs.images ? null : theirs.text);
    assert.equal('images' in mine ? mine.candidate : null, theirs.images ? theirs.candidate : null);
  }
});

test('Bild-Folge: gleiche Urteile wie der ausgelieferte Knoten', () => {
  for (const [parts, texts, want] of [
    [[''], ['x'], ''], [['Bild 1 von 1'], ['x'], 'part_single'], [['Bild 1 von 2', 'Bild 2 von 2'], ['weiter', ''], ''], [['Bild 1 von 2', ''], ['w', 'x'], 'part_missing'],
    [['Bild 1 von 2', 'Bild 1 von 2'], ['w', 'x'], 'part_missing'], [['Bild 1 von 2', 'Bild 2 von 2'], ['', 'x'], 'caption_missing'], [['Bild 1 von 2', 'Bild 2 von 2'], ['w'], 'caption_missing'],
  ] as [string[], string[], string][]) {
    const specs = parts.map((p, i) => spec(String(i), p));
    assert.equal(checkPictureSequence(specs, texts), want);
    assert.equal(shipped.checkPictureSequence(specs, texts), want);
  }
});

test('gezeichnete Emoji = Liste im ausgelieferten Gate', () => {
  const gate = fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-agent.tool_human_approval.json'))!), 'utf8');
  const code = JSON.parse(gate).nodes.find((n: { name: string }) => n.name === 'Compose messages').parameters.jsCode as string;
  const list = /emoji: (\[[^\]]+\])/.exec(code);
  assert.deepEqual(drawnEmoji(), JSON.parse(list![1]!));
});

const http = (answer: (r: HttpRequest) => Partial<HttpReply> & { status: number }): { client: HttpClient; calls: HttpRequest[] } => {
  const calls: HttpRequest[] = [];
  return { calls, client: { request: async (r) => {
    calls.push(r);
    const a = answer(r);
    const body = a.body ?? Buffer.alloc(0);
    return { contentType: '', ...a, body, json: <T,>() => JSON.parse(body.toString('utf8')) as T };
  } } };
};
const opts = { theme: 'light', lang: 'de', budgetMs: 900 } as const;

test('Maler: Auftrag, Bild, Ablehnung, kein JSON, nicht erreichbar, Budget verbraucht', async () => {
  const good = http(() => ({ status: 200, body: Buffer.from('PNG') }));
  const r = await makePainter({ url: 'http://127.0.0.1:9/' }, good.client)(spec('1'), opts);
  assert.deepEqual(r, { ok: true, png: Buffer.from('PNG') });
  assert.equal(good.calls[0]!.url, 'http://127.0.0.1:9/render');
  assert.deepEqual(good.calls[0]!.json, { template: 'object', theme: 'light', lang: 'de', data: { id: '1', part: '' } });
  assert.equal(good.calls[0]!.timeoutMs, 900);
  const reason = async (h: HttpClient, o: { theme: 'light' | 'dark'; lang: string; budgetMs: number } = opts): Promise<string> => {
    const x = await makePainter({ url: 'http://127.0.0.1:9' }, h)(spec('1'), o);
    return x.ok ? 'ok' : x.reason;
  };
  assert.equal(await reason(http(() => ({ status: 422, body: Buffer.from('{"reason":"too_tall"}') })).client), 'too_tall');
  assert.equal(await reason(http(() => ({ status: 500, body: Buffer.from('<html>') })).client), 'paint_failed');
  assert.equal(await reason({ request: async () => { throw new KernError('http', 'http_timeout'); } }), 'unreachable');
  assert.equal(await reason(good.client, { ...opts, budgetMs: 0 }), 'budget');
  assert.equal(good.calls.length, 1, 'ohne Budget kein Auftrag');
});
