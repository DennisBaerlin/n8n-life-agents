// Zuordnung Listen-Karte v1 -> Bild-Daten (packages/core/build/cards/list_picture.js) samt Teilung langer Listen
// (docs/reference/ui.md *Bild-Karten*) und Kandidaten-Wahl ueber den echten Maler. uiRender (Get-UiRenderLibJs aus der Bau-Engine) legt
// scripts/dev/card_render_test.ps1 als Datei UI_RENDER_JS bereit; Texte aus dem echten Katalog (core + finance, de).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
assert.ok(process.env.UI_RENDER_JS, 'UI_RENDER_JS fehlt (scripts/dev/card_render_test.ps1 legt die Datei an)');
const lib = fs.readFileSync(process.env.UI_RENDER_JS, 'utf8') + '\n' + fs.readFileSync(path.join(CARDS, 'list_picture.js'), 'utf8');
const { uiRender, listPicture, pickPictures } = new Function(lib + '\nreturn { uiRender, listPicture, pickPictures };')();
const T = Object.assign({}, ...['core', 'finance'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', 'de.json'), 'utf8'))));
const U = uiRender({ lang: 'de', locale: 'de-DE', t: T });

const tpl = (value, params) => ({ kind: 'tpl', value, params: params || {} });
const money = (value) => ({ kind: 'money', value, currency: 'EUR' });
const row = (name, extra) => Object.assign({ symbol: '💸', name, value: money(12.5), note: null, detail: null, flag: null, kid: false }, extra || {});
const rows = (n, prefix, extra) => Array.from({ length: n }, (_, i) => row(prefix + ' ' + (i + 1), extra));
const res = (groups, extra) => Object.assign({ ok: true, v: 1, count: groups.reduce((n, g) => n + g.rows.length, 0), gaps: { total: 0 },
  card: { title: tpl('finance.list.title.recurring'), headline: tpl('finance.list.count.recurring_other', { n: { kind: 'number', value: 14, digits: 0 } }),
          headline_note: null, sum: money(2216.63), sum_note: tpl('finance.list.sum_note.spending'), groups, more: null, stamp: { kind: 'date', value: '2026-11-28' } } }, extra || {});
// wie die Listen-fns: nur Dauerauftraege tragen eine Gruppen-Summe (hier ausdruecklich per extra.sum)
const group = (key, label, r, extra) => Object.assign({ key, label: label ? tpl(label) : null, sum: null, sum_note: null, count: r.length, kid: false, rows: r }, extra || {});
const sizes = (cand) => cand.map((img) => img.data.groups.reduce((n, g) => n + g.rows.length, 0));

test('0 und 1 Eintrag -> Text-Liste', () => {
  assert.deepEqual(listPicture(res([]), U, { maxImages: 4 }), { text: 'empty' });
  assert.deepEqual(listPicture(res([group('a', null, rows(1, 'A'))]), U, { maxImages: 4 }), { text: 'single' });
  // Schwelle aus core.config cards.list_min_rows: mit 3 bleiben zwei Eintraege Text, drei werden ein Bild
  assert.deepEqual(listPicture(res([group('a', null, rows(2, 'A'))]), U, { maxImages: 4, minRows: 3 }), { text: 'few' });
  assert.equal(listPicture(res([group('a', null, rows(3, 'A'))]), U, { maxImages: 4, minRows: 3 }).candidates[0].length, 1);
});

test('Kopf-Band: Zaehl-Satz, grosse Zahl, Notiz, Stand; Band mit Grossbuchstaben und zusammen', () => {
  const r = listPicture(res([group('a', 'finance.list.group.goals', rows(3, 'A'), { sum: money(100) }), group('k', 'core.list.group_kids', rows(1, 'K', { kid: true }), { kid: true })]), U, { maxImages: 4 });
  const d = r.candidates[0][0].data;
  assert.equal(d.title, '14 Daueraufträge');
  assert.match(d.headline, /^2\.216,63\s€$/);
  assert.equal(d.headline_note, T['finance.list.sum_note.spending']);
  assert.equal(d.stamp, 'Stand 28.11.2026');
  assert.equal(d.groups[0].label, T['finance.list.group.goals'].toLocaleUpperCase('de-DE'));
  assert.match(d.groups[0].sum, /^zusammen 100,00\s€$/);
  assert.equal(d.groups[1].sum, 'zählt nicht zur Summe');
  assert.equal(d.groups[1].rows[0].kid, true);
});

test('Sparziel-Balken und Marke werden durchgereicht', () => {
  const r = listPicture(res([group('a', null, [row('Z', { progress: { pct: 33.3 } }), row('Y', { flag: { text: tpl('finance.list.flag.premium_missing'), tone: 'warn' } })])]), U, { maxImages: 4 });
  const [a, b] = r.candidates[0][0].data.groups[0].rows;
  assert.deepEqual(a.progress, { pct: 33.3 });
  assert.deepEqual(b.flag, { text: T['finance.list.flag.premium_missing'] || 'finance.list.flag.premium_missing', tone: 'warn' });
});

test('10 in 2 Gruppen -> je Gruppe ein Bild (6 + 4), Marke Bild i von n im Kopf; eine Gruppe ueber 7 in gleiche Teile', () => {
  const r = listPicture(res([group('a', 'finance.list.group.goals', rows(6, 'A')), group('b', 'finance.list.group.goals', rows(4, 'B'))], { count: 10 }), U, { maxImages: 4 });
  assert.deepEqual(r.candidates.map(sizes), [[6, 4], [3, 3, 4]]);
  const r14 = listPicture(res([group('a', 'finance.list.group.goals', rows(10, 'A')), group('b', 'finance.list.group.goals', rows(4, 'B'))]), U, { maxImages: 4 });
  assert.deepEqual(r14.candidates.map(sizes), [[5, 5, 4]]);
  assert.equal(r.candidates[0][0].data.title, T['finance.list.group.goals']);
  assert.equal(r.candidates[0][0].data.subline, '14 Daueraufträge');   // Zaehl-Satz aus der Karte, nicht gezaehlt; der Zaehler steht in der Marke
  assert.deepEqual(r.candidates[0].map((s) => s.data.part), ['Bild 1 von 2', 'Bild 2 von 2']);
  // geteilte Gruppe neben einer zweiten: Teil zaehlt die Gruppe (Unterzeile), Bild die Folge (Marke)
  assert.deepEqual(r14.candidates[0].map((s) => s.data.subline), ['14 Daueraufträge · Teil 1 von 2', '14 Daueraufträge · Teil 2 von 2', '14 Daueraufträge']);
  assert.deepEqual(r14.candidates[0].map((s) => s.data.part), ['Bild 1 von 3', 'Bild 2 von 3', 'Bild 3 von 3']);
});

test('ein Bild traegt keine Marke', () => {
  const r = listPicture(res([group('a', null, rows(5, 'A'))]), U, { maxImages: 4 });
  assert.equal(r.candidates[0].length, 1);
  assert.equal(r.candidates[0][0].data.part || '', '');
});

test('14 ohne Gruppen -> zwei Teile zu 7, Kopf traegt die Summe der Karte und nennt alle 14 zusammen', () => {
  const r = listPicture(res([group('a', null, rows(14, 'A'))]), U, { maxImages: 4 });
  assert.match(r.candidates[0][0].data.headline, /^2\.216,63\s€$/);
  assert.deepEqual(sizes(r.candidates[0]), [7, 7]);
  assert.equal(r.candidates[0][0].data.headline_note, 'alle 14 zusammen');
  assert.equal(r.candidates[0][0].data.title, '14 Daueraufträge');
  // eine einzige Gruppe auf zwei Bildern: Teil und Bild waeren dieselbe Zahl, darum nur die Marke
  assert.deepEqual(r.candidates[0].map((s) => s.data.subline), ['', '']);
  assert.deepEqual(r.candidates[0].map((s) => s.data.part), ['Bild 1 von 2', 'Bild 2 von 2']);
});

test('Teil einer Gruppe nennt den Zeitraum; Kinder-Bild sagt, dass es nicht zaehlt', () => {
  const r = listPicture(res([group('a', 'finance.list.group.goals', rows(14, 'A'), { sum: money(100), sum_note: tpl('finance.list.sum_note.spending') }),
                             group('k', 'core.list.group_kids', rows(2, 'K', { kid: true }), { kid: true })]), U, { maxImages: 4 });
  const c = r.candidates[0];
  assert.equal(c[0].data.headline_note, 'alle 14 zusammen ' + T['finance.list.sum_note.spending']);
  assert.match(c[2].data.subline, /zählt nicht zur Summe$/);
});

test('23 in einer Gruppe -> vier Teile (6, 6, 6, 5), hoechstens 7 je Bild', () => {
  assert.deepEqual(sizes(listPicture(res([group('a', null, rows(23, 'A'))]), U, { maxImages: 4 }).candidates[0]), [6, 6, 6, 5]);
});

test('45 Eintraege -> Text-Liste; mehr Bilder als erlaubt -> Text-Liste', () => {
  assert.deepEqual(listPicture(res([group('a', null, rows(40, 'A'))], { count: 45 }), U, { maxImages: 4 }), { text: 'too_long' });
  // 15 Eintraege in 5 Gruppen: ein Bild ginge nur bis 10, je Gruppe waeren es 5 Bilder
  const five = [1, 2, 3, 4, 5].map((i) => group('g' + i, 'finance.list.group.goals', rows(3, 'G' + i), { sum: money(100) }));
  assert.deepEqual(listPicture(res(five), U, { maxImages: 4 }), { text: 'too_many_images' });
  assert.equal(listPicture(res(five), U, { maxImages: 5 }).candidates[0].length, 5);
});

test('ueber den echten Maler: 8 Sparziele mit Balken -> zu hoch als ein Bild, dann zwei Teile', async () => {
  const painter = await createPainter({ templatesDir: CARDS });
  const paint = async (spec) => { try { await painter.render(Object.assign({ theme: 'light', lang: 'de' }, spec)); return { ok: true }; } catch (e) { return { ok: false, reason: e.reason }; } };
  const goals = rows(8, 'Ziel', { note: tpl('finance.list.value.goal_target', { target: money(18000) }), detail: ['Ziel 09.2027'], progress: { pct: 40 } });
  const r = listPicture(res([group('g', null, goals)]), U, { maxImages: 4 });
  const pick = await pickPictures(r.candidates, paint);
  assert.equal(pick.candidate, 0, 'ueber 7 Eintraege gibt es kein Einzelbild, gleich zwei Teile');
  assert.equal(pick.images.length, 2);
  // 7 Vertraege mit Unterzeile in 3 Gruppen: als ein Bild zu hoch -> je Gruppe ein Bild, nie eine gestauchte Form
  const seven = [1, 2, 3].map((i) => group('g' + i, 'finance.list.group.goals', rows(i === 3 ? 1 : 3, 'V' + i, { detail: ['Lindenversicherung'], note: tpl('finance.list.group.goals') })));
  const c2 = listPicture(res(seven), U, { maxImages: 4 }).candidates;
  assert.ok(c2.every((c) => c.every((img) => !('compact' in img.data))), 'keine kompakte Form');
  const p2 = await pickPictures(c2, paint);
  assert.ok(p2.images && p2.images.length === 3, '7 Eintraege in 3 Gruppen ergeben je Gruppe ein Bild');
});
