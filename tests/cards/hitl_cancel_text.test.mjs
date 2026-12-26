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
  for (const other of [run(plan, { repeat_blocked: true }), run(handoff, { repeat_blocked: true }, { handoff_task_id: '7' })]) {
    assert.ok(!/did not get through|\?/.test(other.message));
  }
});

test('Monats-Check: erkannte Zahlungen und Kontostand auch beim zweiten Versuch', () => {
  for (const name of ['agent.finance.tool_reconcile_bank_statement', 'agent.finance.tool_import_bank_export']) {
    const fields = load('finance', name);
    const P = { r: { matched: [{ kind: 'recurring', name: 'Fitness', amount: -80, line_date: '2026-11-03' }] } };
    const ev = (field, gate) => {
      const $ = (n) => ({ item: { json: n === 'Start' ? {} : P }, first: () => ({ json: {} }) });
      return new Function('$', '$json', 'return (' + fields[field].replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')($, gate);
    };
    assert.equal(ev('recognised_payments', { outcome: 'adjust' }).length, 1);
    assert.equal(ev('recognised_payments', { unchanged: true }).length, 1);
    assert.equal(ev('recognised_payments', { outcome: 'declined' }).length, 0);
    if (name.endsWith('export')) assert.match(ev('message', { unchanged: true }), /current balance/);
  }
});

test('Bank-Export: nur der Monats-Check abgelehnt, die Einzelkaeufe von Karte 1 bleiben und werden genannt', () => {
  const dir = path.join(ROOT, 'packages', 'finance', 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-agent.finance.tool_import_bank_export.json'))), 'utf8'));
  for (const node of ['Statement not ready', 'Return cancelled', 'Not booked']) {
    const fields = Object.fromEntries(wf.nodes.find((n) => n.name === node).parameters.assignments.assignments.map((a) => [a.name, String(a.value)]));
    const ev = (field, r) => {
      const $ = () => ({ isExecuted: !!r, first: () => ({ json: { r } }), item: { json: { r } } });
      return new Function('$', '$json', 'return (' + fields[field].replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')($, { outcome: 'declined' });
    };
    const done = { replaced: [{ name: 'Ulmen ETF' }], settlement_change: -100 };
    assert.equal(ev('positions_replaced_by_purchases', done).length, 1, node);
    assert.equal(ev('purchases_cash_effect', done), -100, node);
    assert.match(ev('already_saved', done), /purchases .* stay/, node);
    assert.equal(ev('already_saved', null), '', node);
  }
});

test('Monats-Check: adjust_key haengt nur an der Lage, nicht am neu gelesenen Text', () => {
  const dir = path.join(ROOT, 'packages', 'finance', 'workflows');
  for (const name of ['agent.finance.tool_reconcile_bank_statement', 'agent.finance.tool_import_bank_export']) {
    const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-' + name + '.json'))), 'utf8'));
    const v = wf.nodes.find((n) => n.name === 'Build Approval Summary').parameters.assignments.assignments[0].value;
    const key = (r) => new Function('$', 'return (' + v.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');')(() => ({ item: { json: { r } } })).adjust_key;
    const m = (amount, extra) => Object.assign({ kind: 'recurring', recurring_payment_id: 4, due_date: '2026-11-03', amount }, extra);
    const P = (matched, extra) => Object.assign({ account_id: 1, cut: '2026-11-30', period_end: '2026-11-30', drift: 0, closing_balance: 3510, matched, fingerprint: 'a', card_lines: [] }, extra);
    const base = key(P([m(-40)]));
    assert.ok(base);
    assert.equal(key(P([m(-40, { name: 'anders gelesen', line_idx: 7 })], { fingerprint: 'b', learn: [{ mandate: 'x' }] })), base);
    for (const other of [P([m(-80)]), P([]), P([m(-40), m(-80, { recurring_payment_id: 5 })]), P([m(-40)], { closing_balance: 3500 }), P([m(-40, { other_account_id: 3 })]),
      P([m(-40, { line_date: '2026-11-05' })])]) assert.notEqual(key(other), base);   // gleicher Betrag, andere Zahlung des Auszugs
    // erkannt, aber nicht gebucht (Rate nicht aufteilbar, Kurs fehlt): Der Nutzer kann auch das aendern
    for (const list of ['blocked', 'savings_plan_pending']) {
      assert.notEqual(key(P([], { [list]: [m(-40)] })), key(P([])), list);
      assert.notEqual(key(P([], { [list]: [m(-40)] })), base, list);
    }
  }
});
