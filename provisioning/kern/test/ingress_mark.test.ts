// Getippte Nachricht markieren: dieselbe Fassung wie der n8n-Ablauf core.sub_mark_tapped (fixtures/shipped/ingress_mark.json), aus derselben Nachricht gerechnet.
import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { markTapped } from '../src/ingress/callbacks/mark.ts';
import type { MarkMode } from '../src/ingress/callbacks/mark.ts';
import type { TgEntity, TgMessage } from '../src/ingress/types.ts';
import { KernError } from '../src/types.ts';
import type { Db, InlineButton, JsonObject, TelegramOut } from '../src/types.ts';
import { collectLog } from './helpers.ts';
import { runCode } from './cron_bench.ts';
import { builtNodes, coreValues, evaluate, nodeOf, once } from './tool_bench.ts';

const nodes = once(() => builtNodes('core', 'core.sub_mark_tapped'));
const values = coreValues('ingress_mark');
after(() => { values.check(); });
const TAPPED = 'rem:off:1';
const KEYS = { inline_keyboard: [[{ text: 'Andere', callback_data: 'rem:on:1' }], [{ text: 'Ausschalten', callback_data: TAPPED }]] };
const CHAT = { id: 900501, type: 'private' };

type Edit = { kind: string; chat_id: string; message_id: string; html: string };
// tapLine: was core.fn_tap_line lieferte; Error = Datenbank weg.
async function both(m: Partial<TgMessage>, mode: MarkMode = 'choice', append = '', tapLine: string | null | Error = 'Ausgeschaltet', rows?: InlineButton[][]) {
  const message = { message_id: 7, chat: CHAT, reply_markup: KEYS, ...m } as TgMessage;
  const Start = { message_json: JSON.stringify(message), data: TAPPED, append, mode, rows: rows ? JSON.stringify(rows) : '', chat_id: '900501' };
  const shipped = (): JsonObject[] => {
    const { due, kind, chat_id, message_id, html, rows: left } = runCode(nodes(), 'Build mark', [{}], { Start: [Start], 'Tap line': [{ r: tapLine instanceof Error ? {} : { line: tapLine } }] })[0]!;
    return due ? [{ kind, chat_id, message_id, ...(kind === 'rows' ? { rows: left } : { html }) } as JsonObject] : [];
  };
  const asked: JsonObject[] = [];
  const edits: Edit[] = [];
  const keys: unknown[][] = [];
  const db = { as: () => ({ async fn(name: string, p: JsonObject) { asked.push({ name, ...p }); if (tapLine instanceof Error) throw tapLine; return { line: tapLine }; } }) } as unknown as Db;
  const edit = (as: string) => async (chat: string, id: number, text: string) => { edits.push({ kind: as, chat_id: chat, message_id: String(id), html: text }); return true; };
  const { log, rows: said } = collectLog();
  await markTapped({ message, data: TAPPED, chatId: '900501', mode, append, ...(rows ? { rows } : {}) }, { db, tg: { editText: edit('text'), editCaption: edit('caption'), editButtons: async (...a: unknown[]) => { keys.push(a); return true; } } as unknown as TelegramOut, log });
  return { edits, keys, shipped, asked, log: said, Start };
}
async function same(name: string, ...args: Parameters<typeof both>): Promise<string> {
  const r = await both(...args);
  const compared = values.group(name);
  await compared.same(r.edits, r.shipped, name);
  compared.end();
  assert.equal(r.edits.length, 1, `${name}: nichts bearbeitet`);
  return r.edits[0]!.html;
}

const mark = (body: string, words: [string, TgEntity['type']][]): TgEntity[] => words.map(([w, type]) => ({ type, offset: body.indexOf(w), length: w.length }));

test('Formatierung und Arten wie im gebauten Ablauf, als Text und als Bildunterschrift', async () => {
  const body = '👨‍👩‍👧 Übersicht & <Plan> 🏦\nfett kursiv unter weg code geheim\nZitat 💶 eins\nLang zwei';
  const all = mark(body, [['Übersicht', 'underline'], ['🏦', 'strikethrough'], ['Übersicht & <Plan> 🏦', 'bold'], ['<Plan>', 'italic'], ['fett', 'bold'], ['kursiv', 'italic'], ['unter', 'underline'], ['weg', 'strikethrough'],
    ['code', 'code'], ['geheim', 'spoiler'], ['Zitat 💶 eins', 'blockquote'], ['💶', 'bold'], ['Lang zwei', 'expandable_blockquote'], ['Plan', 'url']]);
  for (const mode of ['choice', 'plain', 'replace'] as const) for (const append of ['', ' ✅ Erledigt <b> ']) {
    const text = await same(`Text ${mode}`, { text: body, entities: all }, mode, append);
    await same(`Bild ${mode}`, { caption: body, caption_entities: all }, mode, append);
    assert.match(text, /^👨‍👩‍👧 <b><u>Übersicht<\/u> &amp; <i>&lt;Plan&gt;<\/i> <s>🏦<\/s><\/b>\n/);
    assert.match(text, /<blockquote>Zitat <b>💶<\/b> eins<\/blockquote>/);
  }
  assert.equal(await same('ersetzt', { caption: body, caption_entities: all }, 'replace', ' ✅ Weg '), '✅ Weg');
  assert.ok((await same('ohne Zeile', { text: body }, 'plain', 'nie')).endsWith('Lang zwei'));
});

test('Links bleiben, nur mit Web-Adresse; andere Schemata werden Text', async () => {
  const body = 'Stelle eins & zwei drei';
  const link = (word: string, url?: string): TgEntity => ({ type: 'text_link', offset: body.indexOf(word), length: word.length, ...(url ? { url } : {}) });
  const html = await same('Links', { text: body, entities: [link('eins', 'https://example.com/a?b=1&c="x"'), { type: 'bold', offset: 0, length: 11 }, link('zwei', 'javascript:alert(1)'), link('drei')] }, 'choice', '✅');
  assert.match(html, /^<b>Stelle <a href="https:\/\/example\.com[^>]*>eins<\/a><\/b> &amp; zwei drei/);
});

test('Liste mit Knöpfen je Nummer: Der Text bleibt, nur die Knöpfe wechseln; ist keiner übrig, steht die Wahl da', async () => {
  const rows = [[{ text: '2', data: 'x:2' }]];
  const left = await both({ text: 'Liste' }, 'rows', 'alles gesagt', 'Ausgeschaltet', rows);
  assert.deepEqual([left.edits, await values.recorded('Liste', left.shipped)], [[], [{ kind: 'rows', chat_id: '900501', message_id: '7', rows }]]);
  assert.deepEqual(left.keys, [['900501', 7, rows]]);
  for (const none of [[], undefined]) {
    const last = await both({ text: 'Liste' }, 'rows', 'alles gesagt', 'Ausgeschaltet', none);
    assert.deepEqual([last.edits, last.keys, last.edits[0]!.html], [await values.recorded('Liste ohne Rest', last.shipped), [], 'Liste\n\nalles gesagt']);
  }
});

test('Grenzen: 4096 Zeichen Text, 1024 sichtbare Zeichen Bildunterschrift, 1000 Zeichen Zeile', async () => {
  const words = 'Wort & <mehr> 🏦 '.repeat(300);
  const bold = [{ type: 'bold', offset: 0, length: 4 }];
  for (const len of [900, 1022, 1024, 3000, 4096]) for (const line of ['✅ Gebucht', 'x < y '.repeat(300)]) {
    await same(`Text ${len}`, { text: words.slice(0, len), entities: bold }, 'choice', line);
    if (len > 1024) continue;
    await same(`Bild ${len}`, { caption: words.slice(0, len), caption_entities: bold }, 'choice', line);
    await same(`Bild ersetzt ${len}`, { caption: words.slice(0, len), caption_entities: bold }, 'replace', line);
  }
});

test('gleich lange Formatierungen schließen in umgekehrter Reihenfolge, sonst lehnt Telegram die Änderung ab', async () => {
  const { edits } = await both({ text: 'Neu!', entities: [{ type: 'bold', offset: 0, length: 4 }, { type: 'italic', offset: 0, length: 4 }] }, 'plain');
  assert.equal(edits[0]!.html, '<b><i>Neu!</i></b>');
});

test('nur eigene Nachrichten, an denen noch Knöpfe hängen', async () => {
  for (const [name, m] of Object.entries<Partial<TgMessage>>({
    'schon markiert': { text: 'x', reply_markup: undefined }, 'leere Tastatur': { text: 'x', reply_markup: { inline_keyboard: [] } }, 'nicht zugänglich': {}, 'leerer Text': { text: '' } })) {
    const { edits, shipped } = await both(m, 'plain');
    assert.deepEqual([edits, await values.recorded(name, shipped)], [[], []], name);
  }
});

test('Vergangenheitsform des gedrückten Knopfs; ein Fehler dabei hält das Markieren nicht auf', async () => {
  const r = await both({ text: 'x' });
  const want = await values.recorded('Frage nach der Zeile', () => JSON.parse(String(evaluate(nodeOf(nodes(), 'Tap line').parameters.options!.queryReplacement!, { Start: r.Start }))) as JsonObject);
  assert.deepEqual(r.asked, [{ name: 'core.fn_tap_line', ...want }]);
  assert.equal(r.edits[0]!.html, 'x\n\nAusgeschaltet');
  const down = await both({ text: 'x' }, 'choice', '', new KernError('db', 'db_unreachable'));
  assert.deepEqual([down.edits, down.log.map((l) => l.fields)], [await values.recorded('ohne Zeile der Datenbank', down.shipped), [{ where: 'tap_line', code: 'db_unreachable' }]]);
  assert.deepEqual((await both({ text: 'x' }, 'choice', 'eigene')).asked, [], 'eigene Zeile: keine Abfrage');
});
