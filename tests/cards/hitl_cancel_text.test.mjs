// Ergebnis eines Write-Werkzeugs ohne Bestaetigung (Build-ToolCancelled, Knoten 'Return cancelled' der gebauten Workflows): der Text ans
// Modell je Ausgang der Karte. Ausgewertet wird der ausgelieferte Ausdruck mit einer erfundenen Gate-Ausgabe.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const load = (pkg, name) => {
  const dir = path.join(ROOT, 'packages', pkg, 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-' + name + '.json'))), 'utf8'));
  const set = wf.nodes.find((n) => n.name === 'Return cancelled').parameters.assignments.assignments;
  return Object.fromEntries(set.map((a) => [a.name, String(a.value)]));
};
const run = (fields, gate, start) => {
  const S = Object.assign({ chat_id: '900301', name: 'Streaming', amount: '15.99' }, start || {});
  const $ = (name) => ({ item: { json: name === 'Start' ? S : gate }, first: () => ({ json: name === 'Start' ? S : gate }) });
  const ev = (v) => (v.startsWith('={{') ? new Function('$', '$json', 'return (' + v.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')($, gate) : v);
  return Object.fromEntries(Object.entries(fields).map(([k, v]) => [k, ev(v)]));
};
const plain = load('finance', 'agent.finance.tool_create_account');
const handoff = load('finance', 'agent.finance.tool_create_recurring_payment');
const plan = load('core', 'agent.tool_publish_plan');
const del = load('finance', 'agent.finance.tool_delete_account');
const adjust = { approved: false, outcome: 'adjust', card_kind: 'create', note: '' };

test('Anpassen: keine Absage, eine Frage, Vorschlag reist mit (ohne chat_id)', () => {
  const r = run(plain, adjust);
  assert.equal(r.outcome, 'adjust');
  assert.match(r.message, /Nothing was saved/);
  assert.match(r.message, /not a refusal/);
  assert.match(r.message, /one short question/);
  assert.match(r.message, /only the named change/);
  const p = JSON.parse(r.proposal);
  assert.equal(p.amount, '15.99');
  assert.ok(!('chat_id' in p));
  assert.ok(!/cancelled and ask what to change/.test(r.message));
});

test('Anpassen mit Notiz: ohne Rueckfrage umsetzen; beim Plan erst fragen (Wiederhol-Sperre je Domain)', () => {
  const n = Object.assign({}, adjust, { note: 'lieber am 15.' });
  assert.match(run(plain, n).message, /lieber am 15\.".*do not ask.*call this tool again now/s);
  assert.match(run(plan, n).message, /ask whether to show the new card/);
  assert.ok(!/call this tool again now/.test(run(plan, n).message));
});

test('Anpassen im Eintrage-Modus: genau ein Satz ohne Frage', () => {
  const m = run(handoff, adjust, { handoff_task_id: '7' }).message;
  assert.match(m, /exactly one short sentence/);
  assert.match(m, /No question/);
  assert.ok(!/one short question/.test(m));
  assert.match(run(handoff, adjust, { handoff_task_id: '' }).message, /one short question/);
});

test('Behalten: ein Satz, keine Nachfrage; Abbrechen beim Anlegen fragt wie bisher', () => {
  for (const kind of ['delete', 'end']) {
    const m = run(del, { approved: false, outcome: 'declined', card_kind: kind, note: '' }).message;
    assert.match(m, /tapped the keep button/);
    assert.match(m, /No question/);
    assert.ok(!/ask what to change/.test(m));
  }
  assert.match(run(plain, { outcome: 'declined', card_kind: 'create' }).message, /ask what to change/);
});

test('Ablauf, Owner, Zustellfehler, Wiederholung bleiben unterscheidbar; kein Vorschlag ohne Anpassen', () => {
  assert.match(run(plain, { outcome: 'expired' }).message, /expired/);
  assert.match(run(plain, { outcome: 'owner_declined' }).message, /household owner declined/);
  assert.match(run(plain, { error: 'x' }).message, /could not be delivered/);
  assert.match(run(plain, { repeat_blocked: true }).message, /no new card was sent/);
  assert.equal(run(plain, { outcome: 'expired' }).proposal, '');
});

test('Gleiche Karte nach Anpassen: zweiter Versuch mit der Aenderung, sonst eine Frage', () => {
  const m = run(plain, { approved: false, unchanged: true }).message;
  assert.match(m, /no new card was sent/i);
  assert.match(m, /change .* is missing/);
  assert.match(m, /call this tool again now with that change/);
  assert.match(m, /one short question/);
  assert.ok(!/in this turn|cancel/.test(m));
  // Notiz bei offener Karte, dann Anpassen, dann derselbe Aufruf: die Wiederhol-Sperre nennt die fehlende Aenderung.
  assert.match(run(plain, { repeat_blocked: true }).message, /change .* is missing.*one short question/s);
});

test('Monats-Check: erkannte Zahlungen auch beim zweiten Versuch', () => {
  for (const name of ['agent.finance.tool_reconcile_bank_statement', 'agent.finance.tool_import_bank_export']) {
    const extra = load('finance', name).recognised_payments;
    const $ = () => ({ item: { json: { r: { matched: [{ kind: 'recurring', name: 'Fitness', amount: -80, line_date: '2026-11-03' }] } } } });
    const ev = (gate) => new Function('$', '$json', 'return (' + extra.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')($, gate);
    assert.equal(ev({ outcome: 'adjust' }).length, 1);
    assert.equal(ev({ unchanged: true }).length, 1);
    assert.equal(ev({ outcome: 'declined' }).length, 0);
  }
});
