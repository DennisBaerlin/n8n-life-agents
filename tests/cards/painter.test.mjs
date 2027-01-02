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
import { noticePictures, pickPictures } from '../../provisioning/kern/src/card_picture.ts';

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
// Karte nach den Karten-Regeln (docs/reference/ui.md): Gelesen wird der Baum der Vorlage, im SVG stehen Buchstaben nur als Pfade.
const { template: noticeTemplate } = await import('../../packages/core/build/cards/notice.mjs').catch(() => ({}));
const { TOKENS } = await import('../../packages/core/build/cards/tokens.mjs');
const notice = (id) => structuredClone(examples.find((e) => e.id === id).data);
const paintNotice = (data, theme = 'light') => painter.render({ template: 'notice', theme, lang: 'de', data });
const nodes = (n) => (n && n.props ? [n, ...[].concat(n.props.children ?? []).flatMap(nodes)] : []);
const noticeNodes = (data) => nodes(noticeTemplate.render(TOKENS.light, data, { lang: 'de' }));
const textNodes = (data) => noticeNodes(data).filter((n) => typeof n.props.children === 'string');
// der leere Hinweis links im Fuss gehoert zu parts.mjs foot
const words = (data) => textNodes(data).map((n) => n.props.children).filter((s, i, all) => s !== '' || i !== all.length - 2);

test('jede Vorlage von core ist im Manifest gemeldet und umgekehrt', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', 'core', 'manifest.json'), 'utf8'));
  assert.deepEqual(manifest.provides.pictures.map((p) => p.key).sort(), [...painter.templates].sort());
});

test('notice: Texte stehen in der Reihenfolge Titel, Konto, Angaben, Stand', () => {
  assert.deepEqual(words(notice('abbuchungstag')),
    ['Abbuchungstag', '🏦', 'Haushaltskonto', 'Musterbank', '💸', 'Sportverein', '39,90 €', 'Vorher', 'am 13.', 'Nachher', 'am 1.', 'Stand 03.03.2027']);
  assert.deepEqual(words(notice('konto-wechsel')),
    ['Sparziel ändern', '💶', 'von Girokonto', 'Lindenbank', '🎯', 'Neues Auto', '150,00 €', 'Vorher', '🐷', 'auf Tagesgeld', 'Lindenbank',
      'Nachher', '🏦', 'auf Extrakonto', 'Birkenbank', 'Gilt ab', '1. Februar', 'Stand 12.01.2027']);
  const month = words(notice('zahlungen-monat'));
  assert.deepEqual(month.slice(0, 9), ['Regelmäßige Zahlungen', '🏦', 'Haushaltskonto', 'Musterbank', '1.465,98 €', 'insgesamt im Monat', '💸', 'Miete', '1.180,00 €']);
  const flagged = notice('dauerauftrag-fehlt');
  Object.assign(flagged.body[1].fact, { flag: { text: 'ins Minus', tone: 'alert' } });
  flagged.body.push({ section: { label: 'DARIN', note: '2 Posten' } });
  assert.deepEqual(words(flagged).slice(7), ['Betrag', '1.550,00 €', 'Gilt ab', '1. Februar', 'ins Minus', 'Wann', 'am 1. jedes Monats', 'DARIN', '2 Posten', 'Richte den Dauerauftrag bei Lindenbank selbst ein.', 'Stand 12.01.2027']);
});

test('notice: die Vorlage selbst enthaelt kein Wort', () => {
  const code = fs.readFileSync(path.join(CARDS, 'notice.mjs'), 'utf8').replace(/\/\/.*$/gm, '');
  const found = [...code.matchAll(/(['"`])((?:(?!\1).)*)\1/g)].map((m) => m[2]).filter((x) => /[A-ZÄÖÜ][a-zäöüß]{2,}|[äöüß€]/.test(x));
  assert.deepEqual(found, []);
});

test('notice: fehlende Bank laesst keine leere Zeile', async () => {
  const data = { title: 'Konto ändern', accounts: [{ symbol: '🐷', name: 'Tagesgeld' }], stamp: 'Stand 12.01.2027',
    body: [{ change: { before: { label: 'Vorher', value: 'Lindenbank' }, after: { label: 'Nachher', value: 'Birkenbank' } } }] };
  assert.deepEqual(words(data), ['Konto ändern', '🐷', 'Tagesgeld', 'Vorher', 'Lindenbank', 'Nachher', 'Birkenbank', 'Stand 12.01.2027']);
  const named = structuredClone(data);
  named.accounts[0].detail = 'Lindenbank';
  const [without, withBank] = [await paintNotice(data), await paintNotice(named)];
  assert.ok(without.height <= withBank.height, without.height + ' hoeher als ' + withBank.height);
  for (const empty of ['', null]) assert.deepEqual(words({ ...data, accounts: [{ ...data.accounts[0], detail: empty }] }), words(data));
});

test('notice: lange Namen brechen um, kein Betrag wird gekuerzt', async () => {
  const LONG = 'Gemeinsames Haushaltskonto der Familie Beispiel für alle laufenden Kosten';
  const short = await paintNotice(notice('konto-wechsel'));
  const data = notice('konto-wechsel');
  data.accounts[0].name = LONG;
  data.body[0].row = { ...data.body[0].row, name: LONG, value: '−1.234.567,89 €' };
  data.body[1].change.after.account.name = 'Gemeinschaftstagesgeldkonto';
  data.body[2].fact = { name: LONG, value: '−1.234.567,89 €' };
  for (const theme of ['light', 'dark']) assert.ok((await paintNotice(data, theme)).height > short.height + 80);
  const pair = notice('dauerauftrag-reicht-nicht');
  pair.body[0].change.before.value = pair.body[0].change.after.value = '−1.234.567,89 €';
  pair.total = { value: '−1.234.567,89 €', note: LONG };
  await paintNotice(pair);
  const clipped = (d) => noticeNodes(d).filter((n) => n.props.style?.lineClamp || n.props.style?.textOverflow).map((n) => n.props.children);
  assert.deepEqual([...clipped(data), ...clipped(pair)].filter((s) => /€/.test(s)), []);
  for (const d of [data, pair]) assert.ok(words(d).includes('−1.234.567,89 €'));
  // ein Betrag, der in einer Zeile bleiben muss, steht neben einem langen Namen ganz da
  const fixed = textNodes(data).filter((n) => n.props.children === '−1.234.567,89 €');
  assert.ok(fixed.length === 2 && fixed.every((n) => n.props.style.flexShrink === 0), JSON.stringify(fixed.map((n) => n.props.style)));
});

test('notice: mehr als ein Bild fasst -> too_tall', async () => {
  const data = notice('zahlungen-monat');
  data.body = [...data.body, ...data.body];
  await assert.rejects(paintNotice(data), (e) => e.reason === 'too_tall');
});

test('notice: unbekannter, doppelter oder unvollstaendiger Eintrag -> bad_data statt leerem Bild', async () => {
  const fact = { name: 'Gilt ab', value: '1. Februar' };
  const broken = [[{ rows: [] }], [{}], [null], ['Text'], [{ fact, single: { label: 'Betrag', value: '1,00 €' } }], [{ fact, flag: { text: 'x', tone: 'warn' } }], [],
    [{ fact: { name: 'Gilt ab' } }], [{ row: { symbol: '💸' } }], [{ section: {} }], [{ single: { label: 'Betrag' } }],
    [{ change: { before: { label: 'Vorher', value: '1' } } }], [{ change: { before: { value: '1' }, after: { label: 'Nachher', value: '2' } } }],
    [{ fact: { name: 'Betrag', value: { kind: 'money', value: 5 } } }]];
  for (const body of broken) await assert.rejects(paintNotice({ ...notice('abbuchungstag'), body }), (e) => e.reason === 'bad_data', JSON.stringify(body));
  for (const gone of ['title', 'body']) await assert.rejects(paintNotice({ ...notice('abbuchungstag'), [gone]: undefined }), (e) => e.reason === 'bad_data', gone);
});

test('notice: Streifen stehen blau, gelb, rot unter den Angaben, jeder mit eigenem Punkt und eigener Flaeche', () => {
  const data = { ...notice('dauerauftrag-kontowahl'), alert: 'Rot.', warn: 'Gelb.', hint: 'Blau.' };
  assert.deepEqual(words(data).slice(-4), ['Blau.', 'Gelb.', 'Rot.', 'Stand 12.01.2027']);
  for (const theme of ['light', 'dark']) {
    const T = TOKENS[theme];
    const strips = nodes(noticeTemplate.render(T, data, { lang: 'de' })).filter((n) => [].concat(n.props.children ?? []).some((c) => /^(Blau|Gelb|Rot)\.$/.test(c?.props?.children)));
    assert.deepEqual(strips.map((n) => [n.props.children[0].props.style.backgroundColor, n.props.style.backgroundColor]), [[T.accent, T['bg-soft']], [T.warn, T['warn-wash']], [T.alert, T['alert-wash']]]);
  }
  assert.ok(!words(notice('dauerauftrag-kontowahl')).includes(''), 'ohne Feld kein leerer Streifen');
});

test('notice: leerer oder falscher Text in Streifen und Marke -> bad_data, nie eine Karte, der etwas fehlt', async () => {
  for (const field of ['hint', 'warn', 'alert', 'part']) for (const bad of ['', null, 5, { kind: 'tpl' }]) {
    await assert.rejects(paintNotice({ ...notice('dauerauftrag-kontowahl'), [field]: bad }), (e) => e.reason === 'bad_data', field + ' ' + JSON.stringify(bad));
  }
});

test('notice: die Marke steht rechts neben dem Titel, ein langer Streifen bricht um', async () => {
  assert.deepEqual(words(notice('dauerauftrag-rechnung-1')).slice(0, 3), ['Regelmäßige Zahlungen', 'Bild 1 von 2', '🏦']);
  const long = { ...notice('dauerauftrag-kontowahl'), warn: 'Vom Gemeinschaftstagesgeldkonto gehen dann jeden Monat 1.234.567,89 € mehr ab, als regelmäßig ankommen, und das gilt bis auf Weiteres.' };
  assert.ok((await paintNotice(long)).height > (await paintNotice({ ...long, warn: 'Kurz.' })).height + 60);
});

// Was der Dienst beim Senden teilt, muss der Maler auch fassen (provisioning/kern/src/card_picture.ts noticePictures).
test('notice: So gerechnet teilt sich wie freigegeben, sieben Zahlungen bleiben ein Bild, sechzig werden Text', async () => {
  const T = { tag: 'Bild {i} von {n}', caption: 'Geht weiter.' };
  const split = async (data) => {
    const begun = Date.now();
    const all = noticePictures({ template: 'notice', data, caption: 'Frage?' }, T).filter((c) => c.length <= 4);
    const got = await pickPictures(all, async (s) => { try { return { ok: true, png: (await paintNotice(s.data)).png }; } catch (e) { return { ok: false, reason: e.reason }; } });
    console.log('Malzeit ' + data.body.length + ' Eintraege: ' + (Date.now() - begun) + ' ms');
    return got.images ? got.images.length : got.text;
  };
  const [first, last] = [notice('dauerauftrag-rechnung-1'), notice('dauerauftrag-rechnung-2')];
  const { part, ...whole } = { ...last, body: [...first.body, ...last.body] };
  assert.equal(await split(whole), 2);
  assert.deepEqual(noticePictures({ template: 'notice', data: whole, caption: 'Frage?' }, T)[1].map((s) => s.data), [first, last]);
  // zwei Zeilen je Name sind das Hoechste, laengere kuerzt die Zeile
  const many = (count, name) => ({ ...notice('zahlungen-monat'), body: Array.from({ length: count }, (_, i) => ({ row: { symbol: '💸', name: name + ' ' + (i + 1), value: '1.180,00 €', note: '14.160,00 € im Jahr' } })) });
  assert.deepEqual([await split(many(7, 'Gemeinsame Hausratversicherung der Familie Beispiel')), await split(many(20, 'Zahlung')), await split(many(60, 'Zahlung'))], [1, 3, 'too_tall']);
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
