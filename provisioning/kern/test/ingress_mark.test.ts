// Getippte Nachricht markieren: dieselbe Fassung wie der gebaute Ablauf core.sub_mark_tapped, aus derselben Nachricht gerechnet.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { markTapped } from '../src/ingress/callbacks/mark.ts';
import type { MarkMode } from '../src/ingress/callbacks/mark.ts';
import type { TgEntity, TgMessage } from '../src/ingress/types.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, TelegramOut } from '../src/types.ts';
import { collectLog } from './helpers.ts';
import { runCode } from './cron_bench.ts';
import { builtNodes, evaluate, nodeOf } from './tool_bench.ts';

const nodes = builtNodes('core', 'core.sub_mark_tapped');
const TAPPED = 'rem:off:1';
const KEYS = { inline_keyboard: [[{ text: 'Andere', callback_data: 'rem:on:1' }], [{ text: 'Ausschalten', callback_data: TAPPED }]] };
const CHAT = { id: 900501, type: 'private' };

type Edit = { kind: string; chat_id: string; message_id: string; html: string };
// tapLine: was core.fn_tap_line lieferte; Error = Datenbank weg.
async function both(m: Partial<TgMessage>, mode: MarkMode = 'choice', append = '', tapLine: string | null | Error = 'Ausgeschaltet') {
  const message = { message_id: 7, chat: CHAT, reply_markup: KEYS, ...m } as TgMessage;
  const Start = { message_json: JSON.stringify(message), data: TAPPED, append, mode, chat_id: '900501' };
  const { due, kind, chat_id, message_id, html } = runCode(nodes, 'Build mark', [{}], { Start: [Start], 'Tap line': [{ r: tapLine instanceof Error ? {} : { line: tapLine } }] })[0]!;
  const asked: JsonObject[] = [];
  const edits: Edit[] = [];
  const db = { as: () => ({ async fn(name: string, p: JsonObject) { asked.push({ name, ...p }); if (tapLine instanceof Error) throw tapLine; return { line: tapLine }; } }) } as unknown as Db;
  const edit = (as: string) => async (chat: string, id: number, text: string) => { edits.push({ kind: as, chat_id: chat, message_id: String(id), html: text }); return true; };
  const { log, rows } = collectLog();
  await markTapped({ message, data: TAPPED, chatId: '900501', mode, append }, { db, tg: { editText: edit('text'), editCaption: edit('caption') } as unknown as TelegramOut, log });
  return { edits, shipped: due ? [{ kind, chat_id, message_id, html }] : [], asked, log: rows, Start };
}
async function same(name: string, ...args: Parameters<typeof both>): Promise<string> {
  const r = await both(...args);
  assert.deepEqual(r.edits, r.shipped, name);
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
    assert.deepEqual([edits, shipped], [[], []], name);
  }
});

test('Vergangenheitsform des gedrückten Knopfs; ein Fehler dabei hält das Markieren nicht auf', async () => {
  const r = await both({ text: 'x' });
  const { queryReplacement } = nodeOf(nodes, 'Tap line').parameters.options!;
  assert.deepEqual(r.asked, [{ name: 'core.fn_tap_line', ...JSON.parse(String(evaluate(queryReplacement!, { Start: r.Start }))) }]);
  assert.equal(r.edits[0]!.html, 'x\n\nAusgeschaltet');
  const down = await both({ text: 'x' }, 'choice', '', new KernError('db', 'db_unreachable'));
  assert.deepEqual([down.edits, down.log.map((l) => l.fields)], [down.shipped, [{ where: 'tap_line', code: 'db_unreachable' }]]);
  assert.deepEqual((await both({ text: 'x' }, 'choice', 'eigene')).asked, [], 'eigene Zeile: keine Abfrage');
});
