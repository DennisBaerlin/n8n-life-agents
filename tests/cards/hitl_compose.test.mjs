// Renderer des HITL-Gates ('Compose messages' im gebauten agent.tool_human_approval): je Empfaenger Text-Fassung, Knoepfe, Bildzeile und
// Bilddaten aus Summary und Art der Karte. Geprueft wird der ausgelieferte Code mit dem echten Katalog, nicht die Build-Quelle.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const gate = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-agent.tool_human_approval.json'))), 'utf8'));
const code = gate.nodes.find((n) => n.name === 'Compose messages').parameters.jsCode;
const texts = (lang) => Object.assign({}, ...['core', 'finance', 'estate', 'career'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', lang + '.json'), 'utf8'))),
  { 'zz.hitl.title': 'Konto anlegen', 'zz.hitl.ask': 'Schon da – abhaken?', 'zz.label.a': 'Betrag' });
const bundle = (lang, locale, extra) => Object.assign({ lang, locale, t: texts(lang) }, extra || {});
const compose = (summary, member) => {
  const nodes = { Start: { summary }, 'Render texts': { r: { owner: bundle('de', 'de-DE'), member: member || null, languages: { de: 'Deutsch' }, today: '2026-12-02' } } };
  return new Function('$', code)((name) => ({ first: () => ({ json: nodes[name] }) })).json;
};
const sum = (kind, extra) => Object.assign({ title: 'zz.hitl.title', card_kind: kind, lines: [{ label: 'core.label.name', kind: 'text', value: 'Girokonto Lindenbank' }, { label: 'zz.label.a', kind: 'text', value: 'x' }] }, extra || {});
const choices = (card) => card.buttons.map((r) => r.map((b) => b.choice).join('')).join('|');
const labels = (card) => card.buttons.flat().map((b) => b.text);
const lena = bundle('en', 'en-GB', { name: 'Lena' });

test('Anlegen, Aendern, Buchen: Verb, Anpassen, Abbrechen, Als Text zeigen', () => {
  for (const [kind, verb] of [['create', '✅ Anlegen'], ['change', '✅ Ändern'], ['book', '✅ Buchen']]) {
    const c = compose(sum(kind)).owner;
    assert.equal(choices(c), 'ae|dt');
    assert.deepEqual(c.choices, ['a', 'e', 'd', 't']);
    assert.deepEqual(labels(c), [verb, '✏️ Anpassen', '❌ Abbrechen', 'Als Text zeigen']);
  }
});

test('Loeschen und Beenden ohne Anpassen, Behalten statt Abbrechen', () => {
  for (const [kind, verb] of [['delete', '🗑️ Löschen'], ['end', '⏹️ Beenden']]) {
    const c = compose(sum(kind)).owner;
    assert.equal(choices(c), 'ad|t');
    assert.deepEqual(c.choices, ['a', 'd', 't']);
    assert.deepEqual(labels(c), [verb, '↩️ Behalten', 'Als Text zeigen']);
  }
});

test('Antrag an den Owner: Ablehnen, kein Anpassen, Name des Mitglieds, Sprache des Owners', () => {
  const r = compose(sum('create'), lena);
  assert.equal(choices(r.co), 'ad|t');
  assert.deepEqual(labels(r.co), ['✅ Anlegen', '❌ Antrag ablehnen', 'Als Text zeigen']);
  assert.match(r.co.parts[0], /^Antrag von Lena/);
  assert.equal(r.co.picture[0][0].data.requester, 'Antrag von Lena');
  assert.match(r.co.outcome.d, /Lena/);
  assert.equal(r.member.lang, 'en');
  assert.equal(labels(r.member)[0], '✅ Create');
  assert.equal(r.member.picture[0][0].data.requester, '');
});

test('Mitglied vor der Owner-Freigabe: Zeile und Ausgang behaupten nichts Fertiges', () => {
  for (const kind of ['create', 'change', 'book', 'delete', 'end']) {
    const r = compose(sum(kind), bundle('de', 'de-DE', { name: 'Lena' }));
    assert.equal(r.member_co.outcome.a, texts('de')['core.hitl.out_member_sent']);
    assert.notEqual(r.member.outcome.a, r.member_co.outcome.a);
    assert.match(r.member_co.caption, /Haushalts-Owner/);
    assert.deepEqual(r.member_co.choices, r.member.choices);
    assert.equal(r.member_co.outcome.d, r.member.outcome.d);
  }
});

test('Info an den Owner: nur Als Text zeigen', () => {
  const r = compose(sum('create'), lena);
  assert.equal(choices(r.info), 't');
  assert.deepEqual(r.info.choices, ['t']);
  assert.match(r.info.caption, /Lena.*: Konto anlegen\. Du musst nichts tun\./);
  assert.match(r.co.caption, /Lena.*: Konto anlegen\. Ich speichere das/);
  assert.match(compose(sum('end', { title: 'zz.hitl.ask' }), lena).info.caption, /abhaken\? Du musst/);
});

test('Text-Fassung: Titel mit Zusatz, kein Schluss-Satz; eine Frage als Titel bleibt, wie sie ist', () => {
  const p = compose(sum('create')).owner.parts;
  assert.equal(p.length, 1);
  assert.equal(p[0], 'Konto anlegen – bitte prüfen:\n\n• ' + texts('de')['core.label.name'] + ': Girokonto Lindenbank\n• Betrag: x');
  assert.match(compose(sum('end', { title: 'zz.hitl.ask' })).owner.parts[0], /^Schon da – abhaken\?\n/);
});

test('Bild: Kopf ohne Zusatz, Name gross, Stand; Zeile nennt den Knopf ohne Zeichen', () => {
  const c = compose(sum('create')).owner;
  assert.equal(c.picture[0][0].data.action, 'Konto anlegen');
  assert.equal(c.picture[0][0].data.name, 'Girokonto Lindenbank');
  assert.equal(c.picture[0][0].data.stamp, 'Stand 02.12.2026');
  assert.equal(c.caption, 'Ich speichere das, sobald du auf „Anlegen“ tippst.');
});

test('eigener Knopf-Text geht vor und steht auch in der Zeile', () => {
  const c = compose(sum('create', { approve_key: 'finance.hitl.accept_depot_risk' })).owner;
  assert.equal(labels(c)[0], '⚠️ Risiko eingehen');
  assert.match(c.caption, /„Risiko eingehen“/);
});

test('Ausgangs-Zeilen je Art', () => {
  const o = (kind) => compose(sum(kind)).owner.outcome;
  assert.deepEqual(o('book'), { a: '✅ Gebucht', e: '✏️ Wird angepasst – noch nichts gebucht.', d: '❌ Abgebrochen – nichts gebucht.' });
  assert.equal(o('delete').a, '🗑️ Gelöscht');
  assert.equal(o('delete').d, '↩️ Behalten – nichts gelöscht.');
});

test('kein Bild -> picture null, Text und Knoepfe bleiben', () => {
  const c = compose(sum('change', { lines: [{ kind: 'body', value: 'ganzer Text' }] })).owner;
  assert.equal(c.picture, null);
  assert.equal(choices(c), 'ae|dt');
});

test('Text-Summary der Test-Eingaenge geht unveraendert durch', () => {
  const c = compose('nur Text').owner;
  assert.deepEqual(c.parts, ['nur Text']);
  assert.equal(c.picture, null);
});

test('Karte ohne gueltige Art bricht ab (nie geratene Knoepfe)', () => {
  assert.throws(() => compose(sum(undefined)), /card_kind/);
  assert.throws(() => compose(sum('weg')), /card_kind/);
});

test('lange Karte: alle Teile in Reihenfolge, jeder unter dem Telegram-Limit', () => {
  const lines = Array.from({ length: 120 }, (_, i) => ({ label: 'zz.label.a', kind: 'text', value: 'Wert ' + i + ' ' + 'y'.repeat(80) }));
  const p = compose(sum('book', { lines })).owner.parts;
  assert.ok(p.length >= 3);
  assert.ok(p.every((x) => x.length <= 4096));
  assert.match(p[0], /^Teil 1\//);
  for (const i of [0, 60, 119]) assert.equal(p.filter((x) => x.includes('Wert ' + i + ' ')).length, 1);
});
