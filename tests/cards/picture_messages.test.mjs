// Nachrichten der Bild-Folge (pictureMessages in packages/core/build/cards/list_picture.js): eine Unterschrift-Zeile,
// Nachfrage statt Kopfzeile bei Luecken, Knopf nur am letzten Bild, Ankuendigung nur bei mehreren Bildern, rohe Texte und
// Mal-Budget. Der Maler ist hier eine Attrappe (paint); den echten Maler pruefen painter/list_picture.test.mjs.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
assert.ok(process.env.UI_RENDER_JS, 'UI_RENDER_JS fehlt (scripts/dev/card_render_test.ps1 legt die Datei an)');
const lib = fs.readFileSync(process.env.UI_RENDER_JS, 'utf8') + '\n' + fs.readFileSync(path.join(CARDS, 'list_picture.js'), 'utf8');
const { uiRender, pictureMessages } = new Function(lib + '\nreturn { uiRender, pictureMessages };')();
const T = Object.assign({}, ...['core', 'finance'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', 'de.json'), 'utf8'))));
const U = uiRender({ lang: 'de', locale: 'de-DE', t: T });

const tpl = (value, params) => ({ kind: 'tpl', value, params: params || {} });
const money = (value) => ({ kind: 'money', value, currency: 'EUR' });
const num = (value) => ({ kind: 'number', value, digits: 0 });
const row = (name) => ({ symbol: '💸', name, value: money(12.5), note: null, detail: null, flag: null, kid: false });
const rows = (n, prefix) => Array.from({ length: n }, (_, i) => row(prefix + ' ' + (i + 1)));
const group = (label, r, extra) => Object.assign({ key: 'g', label: label ? tpl(label) : null, sum: null, sum_note: null, count: r.length, kid: false, rows: r }, extra || {});
const res = (groups, card) => ({ ok: true, v: 1, count: groups.reduce((n, g) => n + g.rows.length, 0), gaps: { total: 0 },
  card: Object.assign({ title: tpl('finance.list.title.accounts'), headline: tpl('finance.list.count.account_other', { n: num(6) }),
                        headline_note: 'zusammen 26.544,13 €', sum: money(26544.13), sum_note: null, groups, more: null,
                        stamp: { kind: 'date', value: '2026-11-28' } }, card || {}) });
const opts = { maxImages: 4, budgetMs: 20000, stepMs: 8500, pkg: 'finance', list: 'accounts' };
const okPaint = async () => ({ ok: true, png: 'UE5H' });

test('ein Bild: eine Zeile Kopf + Notiz, Knopf Als Text zeigen, keine Ankuendigung', async () => {
  const m = await pictureMessages(res([group(null, rows(6, 'Konto'))]), U, opts, okPaint);
  assert.equal(m.announce, null);
  assert.equal(m.photos.length, 1);
  assert.equal(m.photos[0].png, 'UE5H');
  assert.equal(m.photos[0].text, T['finance.list.count.account_other'].replace('{n}', '6') + ', zusammen 26.544,13 €');
  assert.ok(!m.photos[0].text.includes('\n'), 'genau eine Zeile');
  assert.deepEqual(m.photos[0].button, { text: 'Als Text zeigen', data: 'list:finance:accounts' });
});

test('Luecken: die Nachfrage ersetzt die Kopfzeile, bleibt eine Zeile', async () => {
  const r = res([group(null, rows(6, 'Konto'))], { question: tpl('core.list.gaps_question_other', { n: num(2) }),
                                                   picture_question: tpl('core.list.picture_gaps_other', { n: num(2), title: tpl('finance.list.title.accounts') }) });
  const m = await pictureMessages(r, U, opts, okPaint);
  assert.equal(m.photos[0].text, T['core.list.picture_gaps_other'].replace('{n}', '2').replace('{title}', T['finance.list.title.accounts']));
  assert.ok(!m.photos[0].text.includes('⚠'), 'im Bild steht kein Warnzeichen, die Zeile verweist auf die gelbe Marke');
});

test('mehrere Bilder: Ankuendigung mit Alles als Text-Liste, Bild i von n, Knopf und Nachfrage nur am letzten', async () => {
  const r = res([group('finance.list.group.goals', rows(6, 'A'), { sum: money(100) }), group('finance.list.group.goals', rows(4, 'B'))],
                { picture_question: tpl('core.list.picture_gaps_one', { n: num(1), title: tpl('finance.list.title.accounts') }) });
  const m = await pictureMessages(r, U, opts, okPaint);
  assert.equal(m.photos.length, 2);
  assert.match(m.announce.text, /^.+, zusammen 26\.544,13 €\. Die 2 Bilder kommen nacheinander\.$/);
  assert.deepEqual(m.announce.button, { text: 'Alles als Text-Liste', data: 'list:finance:accounts' });
  assert.match(m.photos[0].text, new RegExp('^' + T['finance.list.group.goals'] + ' · zusammen 100,00\\s€$'));
  assert.ok(!m.photos[0].text.includes('Bild 1'), 'der Zaehler steht schon im Bild');
  assert.equal(m.photos[0].button, null);
  assert.equal(m.photos[1].text, T['core.list.picture_gaps_one'].replace('{title}', T['finance.list.title.accounts']));
  assert.deepEqual(m.photos[1].button, { text: 'Alles als Text-Liste', data: 'list:finance:accounts' });
});

test('eine Gruppe auf zwei Bildern: Bild i von n in der Zeile (gleiches Wort wie die Marke), damit die Bilder unterscheidbar sind', async () => {
  const m = await pictureMessages(res([group('finance.list.group.goals', rows(14, 'A'))]), U, opts, okPaint);
  assert.equal(m.photos.length, 2);
  assert.match(m.photos[0].text, new RegExp('^' + T['finance.list.group.goals'] + ' · Bild 1 von 2 · alle 14 zusammen 26\\.544,13\\s€$'));
  assert.match(m.photos[1].text, /· Bild 2 von 2 · alle 14 zusammen/);
});

test('Summe der Karte unter einem Gruppen-Bild: „zusammen“ nur einmal', async () => {
  const kids = (r) => r.map((x) => Object.assign({}, x, { kid: true }));
  const r = res([group('finance.list.group.goals', rows(7, 'A')), group('core.list.group_kids', kids(rows(1, 'K')), { kid: true })],
                { sum: money(54900), sum_note: tpl('finance.list.sum_note.balance') });
  const m = await pictureMessages(r, U, opts, okPaint);
  assert.equal(m.photos.length, 2);
  assert.equal((m.photos[0].text.match(/zusammen/g) || []).length, 1, m.photos[0].text);
  assert.match(m.photos[1].text, /zählt nicht zur Summe$/);
});

test('Namen mit & und < kommen roh (escapt wird erst im Sende-Knoten, nie doppelt)', async () => {
  const m = await pictureMessages(res([group(null, rows(3, 'K'))], { headline: 'Haus & <Hof>', headline_note: null }), U, opts, okPaint);
  assert.equal(m.photos[0].text, 'Haus & <Hof>');
});

test('Malfehler beim zweiten Bild -> Text-Liste, keine halbe Folge', async () => {
  let n = 0;
  const paint = async () => (++n === 2 ? { ok: false, reason: 'missing_glyph' } : { ok: true, png: 'x' });
  const m = await pictureMessages(res([group('finance.list.group.goals', rows(6, 'A')), group('finance.list.group.goals', rows(4, 'B'))]), U, opts, paint);
  assert.deepEqual(m, { text: 'missing_glyph' });
});

test('0/1 Eintrag -> Text, ohne den Maler zu fragen', async () => {
  let called = false;
  const m = await pictureMessages(res([group(null, rows(1, 'A'))]), U, opts, async () => { called = true; return { ok: true }; });
  assert.deepEqual(m, { text: 'single' });
  assert.equal(called, false);
});

test('Mal-Budget: erster Aufruf darf das ganze Budget nutzen, danach hoechstens stepMs; aufgebraucht -> Text', async () => {
  let t = 0; const seen = [];
  const paint = async (spec, ms) => { seen.push(ms); t += 6000; return { ok: true, png: 'x' }; };
  const r = res([group('finance.list.group.goals', rows(6, 'A')), group('finance.list.group.goals', rows(4, 'B'))]);
  const m = await pictureMessages(r, U, opts, paint, () => t);
  assert.equal(m.photos.length, 2);
  assert.deepEqual(seen, [20000, 8500]);
  t = 0;
  const slow = async () => { t += 21000; return { ok: true, png: 'x' }; };
  assert.deepEqual(await pictureMessages(r, U, opts, slow, () => t), { text: 'budget' });
});
