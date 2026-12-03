// Bild-Maler, Mal-Prozess (provisioning/card_renderer/painter.mjs) mit den Vorlagen aus packages/core/build/cards:
// jedes Beispiel hell und dunkel -> PNG 800 breit, <= 1.280 hoch; das Aussehen ist per sha256 des SVG festgehalten
// (golden.json; aendert sich ein Bild, wird der Test rot und legt das neue PNG nach CARDS_OUT zum Ansehen).
// Gruende statt Bild: missing_glyph, too_tall, bad_template, bad_data. Laeuft ohne Netz (scripts/dev/card_render_test.ps1).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
const EXAMPLES = path.join(CARDS, 'examples');
const GOLDEN = path.join(import.meta.dirname, 'golden.json');
const OUT = process.env.CARDS_OUT || '';
const UPDATE = process.env.CARDS_GOLDEN_UPDATE === '1';

const painter = await createPainter({ templatesDir: CARDS });
const examples = fs.readdirSync(EXAMPLES).filter((f) => f.endsWith('.json')).sort()
  .map((f) => Object.assign({ id: f.replace(/\.json$/, '') }, JSON.parse(fs.readFileSync(path.join(EXAMPLES, f), 'utf8'))));
const golden = fs.existsSync(GOLDEN) ? JSON.parse(fs.readFileSync(GOLDEN, 'utf8')) : {};
const seen = {};

test('jede gemeldete Vorlage hat Beispiel-Daten', () => {
  const used = new Set(examples.map((e) => e.template));
  for (const t of painter.templates) assert.ok(used.has(t), 'Vorlage ohne Beispiel: ' + t);
});

for (const ex of examples) {
  for (const theme of ['light', 'dark']) {
    test(`${ex.id} ${theme}: PNG 800 breit, hoechstens 1280 hoch, Aussehen unveraendert`, async () => {
      const out = await painter.render({ template: ex.template, theme, lang: ex.lang, data: ex.data });
      assert.equal(out.width, 800);
      assert.ok(out.height <= 1280, 'zu hoch: ' + out.height);
      assert.equal(out.png.subarray(1, 4).toString('latin1'), 'PNG');
      const key = ex.id + '-' + theme;
      const sha = crypto.createHash('sha256').update(out.svg).digest('hex');
      seen[key] = sha;
      if (OUT) fs.writeFileSync(path.join(OUT, key + '.png'), out.png);
      if (!UPDATE) assert.equal(sha, golden[key], `Aussehen von ${key} hat sich geaendert (Bild in CARDS_OUT ansehen, dann -UpdateGolden)`);
    });
  }
}

test('Zeichen ohne Schrift -> missing_glyph, nie Kaestchen', async () => {
  const data = structuredClone(examples.find((e) => e.id === 'konten').data);
  data.groups[0].rows[0].name = '你好世界';
  await assert.rejects(painter.render({ template: 'list', theme: 'light', lang: 'de', data }), (e) => e.reason === 'missing_glyph');
});

test('8 Sparziele mit Balken in einer Gruppe -> too_tall', async () => {
  const base = examples.find((e) => e.id === 'sparziele-6').data.groups[0].rows.filter((r) => r.progress);
  const rows = Array.from({ length: 8 }, (_, i) => Object.assign({}, base[i % base.length], { name: 'Ziel ' + (i + 1) }));
  const data = { title: '8 Sparziele', headline: '1,00 €', headline_note: 'zusammen gespart', groups: [{ rows }], stamp: 'Stand 28.11.2026' };
  await assert.rejects(painter.render({ template: 'list', theme: 'light', lang: 'de', data }), (e) => e.reason === 'too_tall');
});

// Bestaetigungs-Karte: nie kuerzen (nichts ungesehen mitbestaetigen); was nicht passt, meldet der Maler dem Gate als Grund.
const objekt = (id) => structuredClone(examples.find((e) => e.id === id).data);
const paintObject = (data) => painter.render({ template: 'object', theme: 'light', lang: 'de', data });

test('object: langer Wert und langer Name brechen um, das Bild waechst, nichts wird gekuerzt', async () => {
  const short = await paintObject(objekt('objekt-anlegen'));
  const long = objekt('objekt-anlegen');
  long.name = 'Gemeinsames Haushaltskonto der Familie Beispiel bei der Lindenbank';
  long.sections[0].fields[0].value = 'Ein sehr langer Freitext, der mehrere Zeilen braucht und bis zum letzten Wort auf dem Bild stehen muss, weil er bestaetigt wird.';
  const out = await paintObject(long);
  assert.ok(out.height > short.height + 60, 'nicht gewachsen: ' + short.height + ' -> ' + out.height);
  const src = fs.readFileSync(path.join(CARDS, 'object.mjs'), 'utf8');
  assert.ok(!/lineClamp|ellipsis|overflow/.test(src), 'object.mjs kuerzt Text');
});

test('object: 16 Felder passen nicht -> too_tall, kompakt ist niedriger als normal', async () => {
  const many = objekt('objekt-anlegen');
  many.sections[0].fields = Array.from({ length: 16 }, (_, i) => ({ label: 'Feld ' + (i + 1), value: 'Wert ' + (i + 1) }));
  await assert.rejects(paintObject(many), (e) => e.reason === 'too_tall');
  const compact = objekt('objekt-kompakt');
  const tight = await paintObject(compact);
  let loose = 0;
  try { loose = (await paintObject(Object.assign(compact, { compact: false }))).height; } catch (e) { assert.equal(e.reason, 'too_tall'); loose = 1281; }
  assert.ok(tight.height < loose, tight.height + ' nicht niedriger als ' + loose);
});

test('object: die Vorlage selbst enthaelt kein Wort', () => {
  const code = fs.readFileSync(path.join(CARDS, 'object.mjs'), 'utf8').replace(/\/\/.*$/gm, '');
  const words = [...code.matchAll(/'([^']*)'/g)].map((m) => m[1]).filter((x) => /[A-ZÄÖÜ][a-zäöüß]{2,}|[äöüß€]/.test(x));
  assert.deepEqual(words, []);
});
test('unbekannte Vorlage -> bad_template, kaputte Daten -> bad_data', async () => {
  await assert.rejects(painter.render({ template: 'nope', theme: 'light', lang: 'de', data: {} }), (e) => e.reason === 'bad_template');
  await assert.rejects(painter.render({ template: 'list', theme: 'light', lang: 'de', data: { title: 'x' } }), (e) => e.reason === 'bad_data');
});

test('unbekanntes Emoji im Namen faellt weg, das Bild entsteht', async () => {
  const data = structuredClone(examples.find((e) => e.id === 'konten').data);
  data.groups[0].rows[0].name = 'Girokonto 🦄';
  const out = await painter.render({ template: 'list', theme: 'light', lang: 'de', data });
  assert.equal(out.width, 800);
});

test('golden.json enthaelt genau die gemalten Bilder', { skip: UPDATE }, () => {
  assert.deepEqual(Object.keys(golden).sort(), examples.flatMap((e) => [e.id + '-dark', e.id + '-light']).sort());
});

process.on('exit', () => {
  if (UPDATE) fs.writeFileSync(GOLDEN, JSON.stringify(Object.fromEntries(Object.keys(seen).sort().map((k) => [k, seen[k]])), null, 1) + '\n');
});
