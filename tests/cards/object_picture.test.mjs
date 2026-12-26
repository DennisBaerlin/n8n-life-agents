// Zuordnung Bestaetigungs-Karte (Summary aus New-HitlSummary) -> Daten der Vorlage object (packages/core/build/cards/object_picture.js)
// samt Stufen fuer zu hohe Karten ueber den echten Maler. UI_RENDER_JS legt scripts/dev/card_render_test.ps1 bereit; Texte aus
// dem echten Katalog (core + finance, de), der Titel steht hier als eigener Schluessel.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
assert.ok(process.env.UI_RENDER_JS, 'UI_RENDER_JS fehlt (scripts/dev/card_render_test.ps1 legt die Datei an)');
const lib = [fs.readFileSync(process.env.UI_RENDER_JS, 'utf8'), ...['list_picture.js', 'object_picture.js'].map((f) => fs.readFileSync(path.join(CARDS, f), 'utf8'))].join('\n');
const { uiRender, objectPicture, pickPictures } = new Function(lib + '\nreturn { uiRender, objectPicture, pickPictures };')();
const T = Object.assign({}, ...['core', 'finance'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', 'de.json'), 'utf8'))),
  { 'zz.hitl.title': 'Zahlung {what} ändern', 'zz.label.a': 'Betrag', 'zz.label.b': 'Konto', 'zz.label.group': 'Bleibt', 'zz.note.gone': '⚠️ Wird endgültig gelöscht.', 'zz.note.self': '👉 Das machst du selbst.', 'zz.note.tip': 'Anderes Zeichen? Sag es mir.' });
const U = uiRender({ lang: 'de', locale: 'de-DE', t: T });
const OPT = { maxImages: 4, stamp: '02.12.2026' };
// Der Maler laesst sich je Prozess nur einmal starten (initWasm)
let painterOnce;
const sharedPainter = () => (painterOnce ??= createPainter({ templatesDir: CARDS }));
const line = (label, value, extra) => Object.assign({ label, kind: 'text', value }, extra || {});
const sum = (lines, extra) => Object.assign({ title: 'zz.hitl.title', title_params: { what: 'X' }, lines }, extra || {});
const first = (s, o) => objectPicture(s, U, Object.assign({}, OPT, o || {})).candidates[0][0].data;

test('Kopf: Aktion, Name aus der Namens-Zeile (nicht noch einmal als Feld), Zeichen, Stand', () => {
  const d = first(sum([line('core.label.name', 'Beispiel-Streaming'), line('zz.label.b', 'Girokonto')], { symbol: '💸' }));
  assert.equal(d.action, 'Zahlung X ändern');
  assert.equal(d.name, 'Beispiel-Streaming');
  assert.equal(d.symbol, '💸');
  assert.equal(d.stamp, 'Stand 02.12.2026');
  assert.deepEqual(d.sections, [{ label: '', fields: [{ label: 'Konto', value: 'Girokonto' }] }]);
});

test('markierte Zeile geht vor der Namens-Zeile, headline wird grosse Zahl', () => {
  const d = first(sum([line('core.label.name', 'A'), line('zz.label.b', 'B', { object: true }), { label: 'zz.label.a', kind: 'money', value: 150, currency: 'EUR', headline: true }]));
  assert.equal(d.name, 'B');
  assert.match(d.headline, /^150,00\s€$/);
  assert.equal(d.headline_note, 'Betrag');
  assert.deepEqual(d.sections[0].fields, [{ label: T['core.label.name'], value: 'A' }]);
});

test('ohne Namens-Zeile steht die Aktion gross, keine leere kleine Zeile, alle Zeilen sind Felder', () => {
  const d = first(sum([line('zz.label.a', 'x'), line('zz.label.b', 'y')]));
  assert.equal(d.name, 'Zahlung X ändern');
  assert.equal(d.action, '');
  assert.equal(d.sections[0].fields.length, 2);
});

test('Ueberschrift = Band, bisheriger Wert formatiert, Standard-Zusatz, Antrag', () => {
  const d = first(sum([{ label: 'zz.label.a', kind: 'money', value: 15.99, currency: 'EUR', before: { kind: 'money', value: 12.99, currency: 'EUR' } },
    { label: 'zz.label.group', kind: 'heading', value: null }, line('zz.label.b', 'Girokonto', { is_default: true })]), { requester: 'Antrag von Mira' });
  assert.match(d.sections[0].fields[0].before, /12,99\s€/);
  assert.equal(d.sections[1].label, 'BLEIBT');
  assert.equal(d.sections[1].fields[0].value, 'Girokonto ' + T['core.fmt.default_suffix']);
  assert.equal(d.requester, 'Antrag von Mira');
});

test('label_params fuellt das Etikett von Ueberschrift und grosser Zahl', () => {
  const eur = (v, digits) => Object.assign({ kind: 'money', value: v, currency: 'EUR' }, digits === 0 ? { digits } : {});
  const d = first(sum([line('zz.label.a', 'Werkstatt', { object: true }),
    Object.assign(eur(180), { label: 'finance.label.expense_on', headline: true, label_params: { date: { kind: 'date', value: '2026-10-12' }, account: 'Girokonto' } }),
    { label: 'finance.label.statement_expenses', kind: 'heading', label_params: { amount: eur(100, 0) } }, line('zz.label.b', 'x')]));
  assert.equal(d.headline_note, '12.10.2026, Girokonto');
  assert.match(d.sections[0].label, /^DARIN AB 100\s€$/);
});

test('Hinweise: Warnzeichen wird Ton (Loeschen/Beenden rot, sonst gelb), ohne Zeichen ruhig', () => {
  const notes = (kind) => first(sum([line('zz.label.a', 'x'), { kind: 'note', value: 'zz.note.gone' }, { kind: 'note', value: 'zz.note.tip' }], { card_kind: kind })).notes;
  assert.deepEqual(notes('delete'), [{ text: 'Wird endgültig gelöscht.', tone: 'alert' }, { text: 'Anderes Zeichen? Sag es mir.', tone: 'info' }]);
  assert.equal(notes('create')[0].tone, 'warn');
});

test('Sammel-Karte: Name unter einer Ueberschrift bleibt Feld, gross steht die Aktion', () => {
  const d = first(sum([{ label: 'zz.label.group', kind: 'heading', value: 'A' }, line('core.label.name', 'Konto A'), { label: 'zz.label.group', kind: 'heading', value: 'B' }, line('core.label.name', 'Konto B')]));
  assert.equal(d.name, 'Zahlung X ändern');
  assert.deepEqual(d.sections.map((s) => s.fields.map((f) => f.value)), [['Konto A'], ['Konto B']]);
});

test('Ueberschrift ohne Zeilen darunter geht nicht verloren (am Ende, vor der naechsten)', () => {
  const d = first(sum([{ label: 'zz.label.group', kind: 'heading', value: 'Mira' }, { label: 'zz.label.group', kind: 'heading', value: 'Jonas' }, line('zz.label.a', 'x'), { label: 'zz.label.group', kind: 'heading', value: 'Lea' }]));
  const all = JSON.stringify(d.sections);
  for (const n of ['Mira', 'JONAS', 'Lea']) assert.ok(all.includes(n), n + ' fehlt: ' + all);
});

test('👉 und 🔔 am Anfang eines Hinweises faellt weg (nicht gezeichnet), Emoji ausserhalb der Auswahl -> Text', () => {
  const o = { emoji: ['🏠', '❤️'] };
  const n = first(Object.assign(sum([line('zz.label.a', 'x'), { kind: 'note', value: 'zz.note.self' }])), o).notes;
  assert.deepEqual(n, [{ text: 'Das machst du selbst.', tone: 'info' }]);
  assert.deepEqual(objectPicture(sum([line('zz.label.a', 'Pizza 🍕')]), U, Object.assign({}, OPT, o)), { text: 'emoji' });
  for (const v of ['Haus 🏠', 'Herz ❤️', 'Marke™ → ok ✓']) assert.ok(objectPicture(sum([line('zz.label.a', v)]), U, Object.assign({}, OPT, o)).candidates, v);
});

test('leerer Wert bleibt sichtbar als Strich, fertige Zeile ohne Feld-Namen geht mit', () => {
  const d = first(sum([line('zz.label.a', null), { kind: 'raw', value: 'Fertige Zeile' }]));
  assert.deepEqual(d.sections[0].fields, [{ label: 'Betrag', value: T['core.fmt.empty'] }, { label: '', value: 'Fertige Zeile' }]);
});

test('kein Bild: Text-Summary, Fliesstext, keine Zeile, zu langer Wert', () => {
  assert.deepEqual(objectPicture('nur Text', U, OPT), { text: 'no_summary' });
  assert.deepEqual(objectPicture(sum([{ kind: 'body', value: 'ganzer Plan-Text' }]), U, OPT), { text: 'body' });
  assert.deepEqual(objectPicture(sum([]), U, OPT), { text: 'empty' });
  assert.deepEqual(objectPicture(sum([line('zz.label.a', 'x'.repeat(201))]), U, OPT), { text: 'long_value' });
});

test('zu viele Felder: Stufen normal, kompakt, 2 bis 4 Bilder; nichts geht verloren, Hinweise am letzten Bild', () => {
  const lines = Array.from({ length: 16 }, (_, i) => line('zz.label.a', 'Wert ' + (i + 1))).concat([{ kind: 'note', value: 'zz.note.gone' }]);
  const c = objectPicture(sum(lines), U, OPT).candidates;
  assert.deepEqual(c.map((x) => x.length), [1, 1, 2, 3, 4]);
  assert.equal(c[1][0].data.compact, true);
  for (const imgs of c) {
    assert.deepEqual(imgs.flatMap((x) => x.data.sections.flatMap((s) => s.fields.map((f) => f.value))), Array.from({ length: 16 }, (_, i) => 'Wert ' + (i + 1)));
    assert.deepEqual(imgs.map((x) => x.data.notes.length), imgs.map((_, i) => (i === imgs.length - 1 ? 1 : 0)));
  }
  assert.equal(objectPicture(sum(lines), U, { maxImages: 1, stamp: 'x' }).candidates.length, 2);
});

test('mehrere Bilder: Marke „Bild i von n“ im Kopf, Fuss ohne Zaehler, Zeile „geht im naechsten Bild weiter“ an jedem Bild vor dem letzten', () => {
  const lines = Array.from({ length: 16 }, (_, i) => line('zz.label.a', 'Wert ' + (i + 1)));
  const c = objectPicture(sum(lines), U, OPT).candidates;
  for (const one of [c[0][0], c[1][0]]) {
    assert.equal(one.data.part, '', 'ein Bild traegt keine Marke');
    assert.equal(one.caption, '', 'ein Bild: die Zeile setzt das Gate (Satz zum ersten Knopf)');
  }
  for (const imgs of c) for (const x of imgs) assert.equal(x.data.more, '', 'kein Zaehler im Fuss');
  assert.deepEqual(c[3].map((x) => x.data.part), ['Bild 1 von 3', 'Bild 2 von 3', 'Bild 3 von 3']);
  assert.deepEqual(c[3].map((x) => x.caption), ['Die Karte geht im nächsten Bild weiter.', 'Die Karte geht im nächsten Bild weiter.', '']);
});

test('Teilung mitten in einem Abschnitt: das Band steht auf beiden Bildern', () => {
  const lines = [{ label: 'zz.label.group', kind: 'heading', value: null }].concat(Array.from({ length: 6 }, (_, i) => line('zz.label.b', String(i))));
  const two = objectPicture(sum(lines), U, OPT).candidates[2];
  assert.deepEqual(two.map((x) => x.data.sections.map((s) => s.label)), [['BLEIBT'], ['BLEIBT']]);
});

test('echter Maler: kurze Karte normal, 16 kurze Felder kompakt, 24 mehrere Bilder, jedes hoechstens 1280 hoch', async () => {
  const painter = await sharedPainter();
  const heights = [];
  const paint = async (spec) => {
    try { const o = await painter.render({ template: spec.template, theme: 'light', lang: 'de', data: spec.data }); heights.push(o.height); return { ok: true, png: 'x' }; } catch (e) { return { ok: false, reason: e.reason }; }
  };
  const short = objectPicture(sum([line('core.label.name', 'A'), line('zz.label.a', 'x')]), U, OPT);
  assert.equal((await pickPictures(short.candidates, paint)).candidate, 0);
  const many = (n) => objectPicture(sum(Array.from({ length: n }, (_, i) => line('zz.label.a', 'Wert ' + (i + 1)))), U, OPT).candidates;
  assert.equal((await pickPictures(many(16), paint)).candidate, 1);
  const pick = await pickPictures(many(24), paint);
  assert.ok(pick.images && pick.images.length >= 2, JSON.stringify(pick));
  assert.ok(Math.max(...heights) <= 1280);
});

// Kontostand-Karte wie aus finance.fn_statement_card_focus: vorn das Wesentliche, dahinter die volle Karte mit detail:true
const eurL = (label, v, extra) => Object.assign({ label, kind: 'money', value: v, currency: 'EUR' }, extra || {});
const row = (name, detail) => ({ kind: 'raw', value: { kind: 'tpl', value: 'finance.tpl.statement_matched_row', params: { name, amount: eurL('', 500), date: { kind: 'date', value: '2026-12-05' } } }, ...(detail ? { detail: true } : {}) });
const statementCard = () => sum([
  eurL('finance.label.statement_new_balance', 1240), eurL('Kindergeld', 500, { label_fallback: 'Kindergeld' }), eurL('finance.label.statement_everything_else', 600, { sign: true }),
  eurL('finance.label.statement_open_part', 38.5, { sign: true }), { kind: 'note', value: 'finance.note.statement_open_in', params: { amount: eurL('', 38.5) } },
  { kind: 'heading', label: 'finance.label.statement_details', detail: true },
  { kind: 'heading', label: 'finance.label.statement_matched' }, row('Kindergeld', true),
  { kind: 'heading', label: 'finance.label.statement_other_heading' },
  ...Array.from({ length: 20 }, () => eurL('finance.label.statement_rest_out', -550, { detail: true })),
  { kind: 'note', value: 'finance.note.statement_lump', detail: true },
], { title: 'finance.hitl.import_bank_export', title_params: { account: 'Girokonto' }, card_kind: 'book' });

test('Einzelheiten (detail) stehen nicht auf dem Bild, ihre leeren Ueberschriften auch nicht', () => {
  const d = first(statementCard());
  assert.equal(d.name, 'Girokonto auf den neuesten Stand bringen?');
  assert.deepEqual(d.sections.map((s) => [s.label, s.fields.map((f) => f.label)]), [['', ['Neuer Kontostand', 'Kindergeld', 'Alles andere', 'davon ungeklärt']]]);
  assert.equal(d.notes.length, 1);
  assert.match(d.notes[0].text, /38,50\s€ mehr/);
});

test('echter Maler: die Kontostand-Karte ist ein Bild, egal wie viele Einzelheiten es gibt', async () => {
  const painter = await sharedPainter();
  const paint = async (spec) => {
    try {
      const o = await painter.render({ template: spec.template, theme: 'light', lang: 'de', data: spec.data });
      if (process.env.CARDS_OUT) fs.writeFileSync(path.join(process.env.CARDS_OUT, 'statement_card.png'), o.png);
      return { ok: true, png: 'x' };
    } catch (e) { return { ok: false, reason: e.reason }; }
  };
  const pick = await pickPictures(objectPicture(statementCard(), U, OPT).candidates, paint);
  assert.equal(pick.images.length, 1);
  assert.equal(pick.candidate, 0);
});
