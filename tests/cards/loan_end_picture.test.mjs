// Kredit bald abbezahlt als Bild (agent.finance.cron_remind_loan_end): der GEBAUTE Code-Knoten Build picture (samt eingebettetem
// uiRender) mit echten Katalog-Texten -> Bild-Daten der Vorlage progress und eine Zeile Unterschrift; die Bild-Daten laufen
// durch den echten Maler. Den langen Text (Ersatz) prueft tests/db/finance/test_fn_loan_runoff_message.sql. Werte erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'finance', 'workflows');
const file = fs.readdirSync(WF).find((f) => f.endsWith('-agent.finance.cron_remind_loan_end.json'));
const wf = JSON.parse(fs.readFileSync(path.join(WF, file), 'utf8'));
const js = wf.nodes.find((n) => n.name === 'Build picture').parameters.jsCode;
const T = Object.assign({}, ...['core', 'finance'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', 'de.json'), 'utf8'))));
const now = { toFormat: () => '2026-11-30' };
// runOnceForEachItem: ui aus Load picture texts (.first()), runoff per Paarung aus Split messages (.item)
const node = (ui, runoff) => new Function('$', '$now', js)((name) => (name === 'Load picture texts' ? { first: () => ({ json: ui === undefined ? {} : { ui } }) }
  : { item: { json: runoff === undefined ? {} : { runoff } } }), now).json;
const UI = { lang: 'de', locale: 'de-DE', t: T };
const run = (runoff) => node(UI, runoff);

const DATES = ['2026-06-01', '2026-07-01', '2026-08-01', '2026-09-01', '2026-10-01', '2026-11-01', '2026-12-01', '2027-01-01'];
const base = { remaining: 2, fields: 8, filled: 6, last_due: '2027-01-01', last_amount: 348.27, last_differs: false, rate: 348.27,
  monthly_freed: 348.27, free_from: '2027-02', currency: 'EUR', borrower_person_id: null, name: 'Autokredit', lender: 'Beispielbank', end_kind: 'full' };
const final = (free, missing) => Object.assign({}, base, { end_kind: 'final', last_amount: 8200, name: 'Modernisierung', lender: 'Musterbank',
  free_eur: free, final_missing_eur: missing, field_dates: DATES });

test('normale Raten: Zeile bald abbezahlt ab Monat, Monatsnamen aus field_dates, keine Zeile, Knopf Als Text zeigen', () => {
  const o = run(Object.assign({}, base, { field_dates: DATES }));
  assert.equal(o.caption, 'Autokredit bald abbezahlt: ab Februar 2027 hast du jeden Monat 348,27 € mehr.');
  assert.equal(o.pic.title, 'Autokredit bei Beispielbank ist bald abbezahlt');
  assert.equal(o.pic.headline, '348,27 €');
  assert.equal(o.pic.headline_note, 'mehr im Monat ab Februar 2027');
  assert.deepEqual([o.pic.cells, o.pic.filled], [8, 6]);
  assert.equal(o.pic.cell_labels.length, 8);
  assert.ok(o.pic.cell_labels.every((l) => l && !l.endsWith('.') && !/\d{4}/.test(l)), o.pic.cell_labels.join(' '));
  assert.equal(o.pic.bar_note, 'Noch 2 Raten, die letzte am 01.01.2027');
  assert.deepEqual(o.pic.rows, []);
  assert.equal(o.pic.stamp, 'Stand 30.11.2026');
  assert.equal(o.btn_text, 'Als Text zeigen');
  assert.equal(o.lang, 'de');
});

test('Kreditkonto mit Zeichen (account_label aus fn_loan_runoff) in Titel und Zeile unter dem Bild; ohne Feld der Name', () => {
  const o = run(Object.assign({}, base, { account_label: '🧾 Autokredit' }));
  assert.equal(o.pic.title, '🧾 Autokredit bei Beispielbank ist bald abbezahlt');
  assert.ok(o.caption.startsWith('🧾 Autokredit bald abbezahlt'), o.caption);
  assert.equal(run(base).pic.title, 'Autokredit bei Beispielbank ist bald abbezahlt');
});

test('ohne field_dates keine Beschriftung, ohne fields keine Feld-Reihe; eine Rate', () => {
  assert.equal(run(base).pic.cell_labels, null);
  const many = run(Object.assign({}, base, { fields: null, filled: null, remaining: 11 }));
  assert.equal(many.pic.cells, 0);
  assert.equal(many.pic.cell_labels, null);
  assert.equal(run(Object.assign({}, base, { remaining: 1, filled: 7 })).pic.bar_note, 'Nur noch eine Rate, am 01.01.2027');
});

test('letzte Rate groesser: Zeile <Name> bald abbezahlt (Owner L1/L3, ohne Wort Kredit davor), Marke fehlt Geld nur bei fehlendem Geld, ohne Kurs Zusatz groesser (L4)', () => {
  const ok = run(final(9400, 0));
  assert.equal(ok.caption, 'Modernisierung bald abbezahlt: letzte Rate 8.200,00 € am 01.01.2027, das Geld reicht.');
  assert.equal(ok.pic.bar_note, 'Noch 2 Raten');
  assert.deepEqual(ok.pic.rows.map((r) => [r.name, r.detail, r.value, r.flag]), [['Letzte Rate am 01.01.2027', 'das Geld reicht', '8.200,00 €', null]]);
  const miss = run(final(3100, 5100));
  assert.equal(miss.caption, 'Modernisierung bald abbezahlt: letzte Rate 8.200,00 € am 01.01.2027, es fehlen noch 5.100,00 €.');
  assert.equal(miss.pic.rows[0].detail, 'es fehlen noch 5.100,00 €');
  assert.deepEqual(miss.pic.rows[0].flag, { text: 'fehlt Geld', tone: 'alert' });
  assert.equal(run(final(0, 8200)).pic.rows[0].flag.text, 'fehlt Geld');
  const unknown = run(final(null, null));
  assert.equal(unknown.caption, 'Modernisierung bald abbezahlt: letzte Rate 8.200,00 € am 01.01.2027, größer als die übrigen Raten.');
  assert.equal(unknown.pic.rows[0].detail, '');
  assert.equal(unknown.pic.rows[0].flag, null);
});

test('ohne Texte oder runoff kein Bild (pic null -> Text-Fassung)', () => {
  assert.equal(node(undefined, base).pic, null);
  assert.equal(node(UI, undefined).pic, null);
});

test('alle Faelle malen ohne fehlende Zeichen', async () => {
  const painter = await createPainter({ templatesDir: path.join(ROOT, 'packages', 'core', 'build', 'cards') });
  for (const r of [Object.assign({}, base, { field_dates: DATES }), Object.assign({}, base, { fields: null, filled: null }), final(3100, 5100), final(null, null)]) {
    const out = await painter.render({ template: 'progress', theme: 'light', lang: 'de', data: run(r).pic });
    assert.ok(out.png.length > 1000);
  }
});
