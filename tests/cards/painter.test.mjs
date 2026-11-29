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
