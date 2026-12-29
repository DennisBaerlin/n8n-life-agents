// Auswahl und Malen der Bild-Karte: pickPictures und checkPictureSequence gegen den n8n-Knoten 'Paint card' von core.sub_hitl_send
// (fixtures/shipped/card_picture.json).
// Die Daten der Vorlage object vergleicht card_text.test.ts mit dem Gate.
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import { checkPictureSequence, drawnEmoji, makePainter, pickPictures } from '../src/card_picture.ts';
import type { PaintResult } from '../src/card_picture.ts';
import { KernError } from '../src/types.ts';
import type { HttpClient, HttpReply, HttpRequest, PictureSpec } from '../src/types.ts';
import { builtNodes, coreValues, nodeOf, once } from './tool_bench.ts';

const values = coreValues('card_picture');
after(() => { values.check(); });
const shipped = once(() => {
  const paintNode = nodeOf(builtNodes('core', 'core.sub_hitl_send'), 'Paint card').parameters.jsCode!;
  return new Function(`${paintNode.slice(0, paintNode.indexOf("const C = $('Read card')"))}\nreturn { pickPictures, checkPictureSequence };`)() as {
    pickPictures(c: PictureSpec[][], p: (s: PictureSpec) => Promise<unknown>): Promise<{ images?: unknown[]; candidate?: number; text?: string }>;
    checkPictureSequence(s: PictureSpec[], t: string[]): string;
  };
});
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
    const painting = (calls: string[]) => async (s: PictureSpec) => { calls.push(String(s.data.id)); return c[String(s.data.id)]!; };
    const calls: string[] = [];
    const mine = await pickPictures(cands, painting(calls));
    const reasons = Object.entries(c).map(([id, r]) => `${id} ${r.ok ? 'gemalt' : r.reason}`).join(', ');
    assert.deepEqual({ calls, text: 'text' in mine ? mine.text : null, candidate: 'images' in mine ? mine.candidate : null }, await values.recorded(`Auswahl: ${reasons}`, async () => {
      const asked: string[] = [];
      const theirs = await shipped().pickPictures(cands, painting(asked));
      return { calls: asked, text: theirs.images ? null : theirs.text, candidate: theirs.images ? theirs.candidate : null };
    }), reasons);
  }
});

test('Bild-Folge: gleiche Urteile wie der ausgelieferte Knoten', () => {
  for (const [parts, texts, want] of [
    [[''], ['x'], ''], [['Bild 1 von 1'], ['x'], 'part_single'], [['Bild 1 von 2', 'Bild 2 von 2'], ['weiter', ''], ''], [['Bild 1 von 2', ''], ['w', 'x'], 'part_missing'],
    [['Bild 1 von 2', 'Bild 1 von 2'], ['w', 'x'], 'part_missing'], [['Bild 1 von 2', 'Bild 2 von 2'], ['', 'x'], 'caption_missing'], [['Bild 1 von 2', 'Bild 2 von 2'], ['w'], 'caption_missing'],
  ] as [string[], string[], string][]) {
    const specs = parts.map((p, i) => spec(String(i), p));
    assert.equal(checkPictureSequence(specs, texts), want);
    if (!values.moved) assert.equal(shipped().checkPictureSequence(specs, texts), want);
  }
});

test('gezeichnete Emoji = Liste im ausgelieferten Gate', async () => {
  assert.deepEqual(drawnEmoji(), await values.recorded('Emoji', () => JSON.parse(/emoji: (\[[^\]]+\])/.exec(nodeOf(builtNodes('core', 'agent.tool_human_approval'), 'Compose messages').parameters.jsCode!)![1]!) as string[]));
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
