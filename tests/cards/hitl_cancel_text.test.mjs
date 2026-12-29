// Ergebnis eines Write-Werkzeugs ohne Bestaetigung (Build-ToolCancelled, Knoten 'Return cancelled' der gebauten Workflows): der Text ans
// Modell je Ausgang der Karte. Ausgewertet wird der ausgelieferte Ausdruck mit einer erfundenen Gate-Ausgabe.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const load = (name) => {
  const dir = path.join(ROOT, 'packages', 'core', 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-' + name + '.json'))), 'utf8'));
  const set = wf.nodes.find((n) => n.name === 'Return cancelled').parameters.assignments.assignments;
  return Object.fromEntries(set.map((a) => [a.name, String(a.value)]));
};
const run = (fields, gate) => {
  const S = { chat_id: '900301', name: 'Streaming', amount: '15.99' };
  const $ = (name) => ({ item: { json: name === 'Start' ? S : gate }, first: () => ({ json: name === 'Start' ? S : gate }) });
  const ev = (v) => (v.startsWith('={{') ? new Function('$', '$json', 'return (' + v.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')($, gate) : v);
  return Object.fromEntries(Object.entries(fields).map(([k, v]) => [k, ev(v)]));
};
const plain = load('agent.tool_create_monitor_trigger');
const plan = load('agent.tool_publish_plan');
const del = load('agent.tool_delete_monitor_trigger');
// Immer im Eintrage-Modus. Mit und ohne ihn je Angabe handoff_task_id: provisioning/kern/test/tool_messages.test.ts.
const handoff = load('agent.tool_record_handoff_correction');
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
  const m = run(handoff, adjust).message;
  assert.match(m, /exactly one short sentence/);
  assert.match(m, /No question/);
  assert.ok(!/one short question/.test(m));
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
  const r = run(plain, { approved: false, unchanged: true });
  assert.match(r.message, /no new card was sent/i);
  assert.match(r.message, /change .* is missing/);
  assert.match(r.message, /call this tool again now with that change/);
  assert.match(r.message, /one short question/);
  assert.match(r.message, /right after all.*same values/);   // "passt doch so": derselbe Aufruf bringt die Karte
  assert.ok(!/in this turn|cancel/.test(r.message));
  // kein Abbruch: die Regel "cancelled = plain abort, not a retry" der Agenten hielte den zweiten Versuch auf
  assert.equal(r.cancelled, false);
  assert.equal(JSON.parse(r.proposal).amount, '15.99');
  assert.equal(run(plain, { outcome: 'declined' }).cancelled, true);
});

test('Wiederhol-Sperre nach Anpassen: Aenderung kam nicht an, aber nie nach Abbrechen, beim Plan oder im Eintrage-Modus', () => {
  const m = run(plain, { repeat_blocked: true }).message;
  assert.match(m, /If the earlier result says the user tapped the adjust button.*did not get through/s);
  for (const other of [run(plan, { repeat_blocked: true }), run(handoff, { repeat_blocked: true })]) {
    assert.ok(!/did not get through|\?/.test(other.message));
  }
});
