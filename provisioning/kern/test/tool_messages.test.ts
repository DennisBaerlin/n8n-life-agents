// Zwillings-Test: dieselben Felder wie der Knoten 'Return cancelled' in jedem gebauten Werkzeug, für jeden Ausgang mit und ohne Notiz. Die
// Knoten liegen auch in fixtures/shipped; für jedes Werkzeug stehen die Angaben, aus denen die Sätze entstehen, unten fest.
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { loadRegistry } from '../src/loader.ts';
import { cancelledResult, ownerOnlyResult, repeatBlockedResult, unchangedResult } from '../src/tool_messages.ts';
import type { CardKind, CardSummary, JsonObject } from '../src/types.ts';
import { coreValues } from './tool_bench.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..', '..');
const summary = (card_kind: CardKind): CardSummary => ({ title: 'x', card_kind, lines: [] });

// askMore = Zusatz zur Rückfrage nach „Anpassen“ (-AdjustAskMore), extra = Namen weiterer Rückgabe-Felder (-Extra); beide aus dem gebauten Ablauf.
interface Shipped { file: string; action: string; handoff: boolean; more: boolean; adjustAsks: boolean; askMore: string; extra: string[]; run(gate: JsonObject, start: JsonObject): JsonObject }
const FIELDS = ['ok', 'cancelled', 'message', 'outcome', 'proposal'];
// Antwort des Knotens, aus dem recognised_payments liest: eine Dauer-Zahlung, die gemeldet wird, und eine andere, die wegfällt.
const STATEMENT: JsonObject = { r: { matched: [{ kind: 'recurring', name: 'Streaming', amount: 15.99, line_date: '2026-11-03' }, { kind: 'planned', name: 'Sofa', amount: 400, line_date: '2026-11-04' }] } };
const tools: Shipped[] = [];
type Field = { name: string; value: unknown };
function add(file: string, fields: Field[]): void {
  const message = String(fields.find((f) => f.name === 'message')!.value);
  const action = /The same confirmation card for (.+?) was already not confirmed/.exec(message)?.[1];
  if (!action) return;
  tools.push({ file, action, handoff: message.includes('changed in the plan conversation'), more: message.includes('Nothing was saved for this entry.'),
    adjustAsks: !message.includes('If it says what to change, do not ask: call this tool again now'),
    askMore: /reply that nothing was saved\.([^']*)'/.exec(message)![1]!, extra: fields.map((f) => f.name).filter((n) => !FIELDS.includes(n)),
    run(gate, start) {
      const $ = (name: string) => { const json = name === 'Start' ? start : name === 'Prepare statement' ? STATEMENT : gate; return { item: { json }, first: () => ({ json }) }; };
      const out = Object.fromEntries(fields.map((f) => {
        const v = String(f.value);
        return [f.name, v.startsWith('={{') ? new Function('$', '$json', `return (${v.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '')});`)($, gate) : v];
      }));
      return { ...out, ok: String(out.ok) === 'true', cancelled: String(out.cancelled) === 'true' };
    } });
}
// Die 56 Finanz-Werkzeuge kannten in ihrem letzten gebauten Ablauf genau vier Antworten, die sich mehr als im Namen der Aktion unterschieden.
const LAST = JSON.parse(fs.readFileSync(path.join(import.meta.dirname, 'fixtures', 'shipped', 'tool_messages.json'), 'utf8')) as Record<string, Field[]>;
for (const [name, fields] of Object.entries(LAST)) add(name, fields);
const core = coreValues('tool_messages_core');
after(() => { core.check(); });
for (const [name, fields] of await core.recorded('Return cancelled', () => {
  const dir = path.join(ROOT, 'packages', 'core', 'workflows');
  return fs.readdirSync(dir).filter((f) => f.endsWith('.json')).flatMap((file): [string, Field[]][] => {
    const wf = JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8')) as { nodes?: { name: string; parameters: { assignments?: { assignments: Field[] } } }[] };
    return (wf.nodes ?? []).filter((n) => n.name.startsWith('Return cancelled')).map((n) => [/-agent\.(.+?)\.json$/.exec(file)?.[1] ?? file, n.parameters.assignments!.assignments]);
  });
})) add(name, fields);

test('Vorbilder gefunden: einfache, mit Eintrage-Modus, mit weiteren Karten, mit Rückfrage beim Anpassen', () => {
  assert.ok(tools.length > Object.keys(LAST).length, 'auch die von core');
  for (const kind of ['handoff', 'more', 'adjustAsks'] as const) assert.ok(tools.some((t) => t[kind]), kind);
  assert.ok(tools.some((t) => !t.handoff && !t.adjustAsks));
  // Weitere Nutzer der Zusätze wären ein Fund: Kein Werkzeug des Kerns gibt sie bisher an.
  assert.deepEqual(tools.filter((t) => t.askMore).map((t) => [t.file, t.askMore.slice(0, 13)]), [['finance.tool_import_bank_export', ' If proposal ']]);
  assert.deepEqual(tools.filter((t) => t.extra.length).map((t) => [t.file, ...t.extra]).sort().filter((v, i, all) => String(v) !== String(all[i - 1])),
    [['finance.tool_import_bank_export', 'recognised_payments', 'positions_replaced_by_purchases', 'purchases_cash_effect', 'already_saved'], ['finance.tool_reconcile_bank_statement', 'recognised_payments']]);
});

// Name der Aktion im letzten gebauten Ablauf, dazu die Abweichungen vom Üblichen (Eintrage-Modus, Rückfrage beim Anpassen, Zusatz-Felder).
const ESTATE = [
  'create_case', 'create_contact', 'create_digital_account', 'create_provider_contract', 'create_special_asset', 'create_storage_place',
  'delete_contact', 'delete_digital_account', 'delete_provider_contract', 'delete_special_asset', 'export_emergency_binder', 'record_directive',
  'set_case', 'set_contact', 'set_digital_account', 'set_funeral_preferences', 'set_person_record', 'set_provider_contract', 'set_storage_place',
  'set_system_profile',
];
const FINANCE = [
  'book_corporate_action', 'book_dividend', 'book_interest', 'book_loan_payment', 'book_recurring_occurrence', 'book_savings_goal_transfer',
  'book_savings_plan_execution', 'book_savings_reservation', 'book_stock_buy', 'book_stock_sell', 'book_transaction', 'book_transfer',
  'close_account', 'close_insurance', 'close_pension', 'close_savings_goal', 'close_savings_plan', 'create_account', 'create_insurance',
  'create_loan', 'create_real_estate', 'delete_account', 'delete_holding', 'delete_loan', 'delete_real_estate', 'delete_recurring_payment',
  'reconcile_account', 'reconcile_accounts_batch', 'replace_holding_lots', 'sell_real_estate', 'set_account', 'set_account_interest',
  'set_asset_classes', 'set_holding', 'set_insurance', 'set_loan', 'set_real_estate', 'settle_loan', 'void_transaction',
];
const FINANCE_HANDOFF = [
  'cancel_handoff_task', 'create_pension', 'create_recurring_payment', 'create_recurring_transfer', 'create_savings_goal', 'create_savings_plan',
  'defer_handoff_task', 'set_pension', 'set_recurring_payment', 'set_savings_goal', 'set_savings_plan',
];
const CARDS: Record<string, [string, string[]]> = {
  ...Object.fromEntries(['create_monitor_trigger', 'delete_monitor_trigger', 'invite_household_member', 'record_plan_wish', 'set_context_facts', 'set_monitor_trigger'].map((name) => [`core:${name}`, [`the ${name} action`, []]])),
  // Heißt für das Modell wie das Werkzeug des Owners.
  'core:set_own_context_facts': ['the set_context_facts action', []],
  'core:publish_plan': ['the publish_plan action', ['adjustAsks']],
  'core:sync_plan': ['the sync_plan action', ['adjustAsks']],
  'core:record_handoff_correction': ['the record_handoff_correction action', ['handoff', 'handoffMore', 'release']],
  ...Object.fromEntries(FINANCE.map((name) => [`finance:${name}`, [`the ${name} action`, []]])),
  ...Object.fromEntries(FINANCE_HANDOFF.map((name) => [`finance:${name}`, [`the ${name} action`, ['handoff', 'release']]])),
  'finance:commit_import': ['the commit_import action (the staged import stays; it can be corrected and committed again)', []],
  // Für ein Dokument mit mehreren Einträgen; beim Steuerbescheid heißt sie anders (finance_import.test.ts).
  'finance:extract_finance_document': ['the commit_import action (the staged import stays; it can be corrected and committed again)', ['extra']],
  'finance:import_bank_export': ['the monthly check from the bank export (no statement was booked)', ['adjustAskMore', 'extra']],
  'finance:import_setup': ['moving the account start (nothing changed)', []],
  'finance:reconcile_bank_statement': ['the monthly statement import (nothing was booked)', ['extra']],
  'finance:void_bank_statement': ['taking back the last reconciliation (nothing changed)', []],
  'career:record_job_match': ['the record_job_match action', []],
  ...Object.fromEntries(ESTATE.map((name) => [`estate:${name}`, [`the ${name} action`, []]])),
  'estate:cancel_case': ['the cancel_case action (the case stays open)', []],
  'estate:set_case_task': ['the set_case_task action (the task status stays unchanged)', []],
};
test('Jedes Werkzeug mit Karte nennt seine Aktion wie im letzten gebauten Ablauf', async () => {
  const loaded = await loadRegistry({ packagesDir: path.join(ROOT, 'packages'), log: () => {} });
  const cards = [...loaded.tools.values()].flatMap(({ key, def }) => ('action' in def ? [[key, [def.action, Object.keys(def.cancel ?? {})]] as const] : []));
  assert.deepEqual(Object.fromEntries(cards), CARDS);
});

test('Zusatz-Felder: nach „Anpassen“ die erkannten Zahlungen, sonst eine leere Liste', () => {
  for (const t of tools.filter((x) => x.extra.length)) {
    assert.deepEqual(t.run({ outcome: 'adjust' }, {}).recognised_payments, [{ name: 'Streaming', amount: 15.99, payment_date: '2026-11-03' }], t.file);
    assert.deepEqual(t.run({ outcome: 'declined' }, {}).recognised_payments, [], t.file);
  }
});

test('jeder Ausgang gleicht jedem gebauten Werkzeug', () => {
  let compared = 0;
  for (const t of tools) {
    // Ohne Zusätze fehlt die Angabe ganz, wie bei jedem Werkzeug des Kerns.
    const more = (want: JsonObject): { extra?: JsonObject } => (t.extra.length ? { extra: Object.fromEntries(t.extra.map((name) => [name, want[name]])) } : {});
    // Einzelne Werkzeuge gelten auch ohne handoff_task_id als Eintrage-Modus.
    const always = String(t.run({ outcome: 'expired', card_kind: 'create' }, { handoff_task_id: '' }).message).includes('the entry stays as it was');
    for (const outcome of ['declined', 'adjust', 'expired', 'owner_declined', 'owner_expired', 'etwas_neues']) {
      for (const card_kind of ['create', 'delete', 'end'] as CardKind[]) {
        for (const note of ['', 'lieber "am 15."\nund mehr']) {
          for (const entry of t.handoff ? ['', '7'] : ['']) {
            const input: JsonObject = { name: 'Streaming', amount: '15.99', handoff_task_id: entry, chat_id: '900501' };
            const want = t.run({ approved: false, outcome, card_kind, note }, input);
            const got = cancelledResult({ action: t.action, outcome, summary: summary(card_kind), input, note, handoff: always || entry !== '', handoffMore: t.more, adjustAsks: t.adjustAsks,
              ...(t.askMore ? { adjustAskMore: t.askMore } : {}), ...more(want) });
            assert.deepEqual(got, want, `${t.file} ${outcome} ${card_kind} Notiz ${JSON.stringify(note)} Eintrag ${entry}`);
            compared++;
          }
        }
      }
    }
    for (const entry of t.handoff ? ['', '7'] : ['']) {
      const input: JsonObject = { name: 'Streaming', handoff_task_id: entry, chat_id: '900501' };
      const blocked = t.run({ approved: false, repeat_blocked: true }, input);
      assert.deepEqual(repeatBlockedResult({ action: t.action, handoff: always || entry !== '', adjustAsks: t.adjustAsks, ...more(blocked) }), blocked, `${t.file} Eintrag ${entry}`);
      const unchanged = t.run({ approved: false, unchanged: true }, input);
      assert.deepEqual(unchangedResult({ action: t.action, input, ...(t.askMore ? { adjustAskMore: t.askMore } : {}), ...more(unchanged) }), unchanged, `${t.file} Eintrag ${entry}`);
      assert.equal(unchanged.cancelled, false, 'sonst behandeln die Agenten es als Abbruch ohne neuen Versuch');
    }
    const ownerOnly = t.run({ approved: false, reason: 'owner_only' }, {});
    assert.deepEqual(ownerOnlyResult({ action: t.action, ...more(ownerOnly) }), ownerOnly, t.file);
    // outcome weicht ab: Der gebaute Ablauf lässt es hier leer.
    const undelivered = t.run({ error: 'x', note: 'egal' }, {});
    const failed = cancelledResult({ action: t.action, outcome: 'card_failed', summary: summary('create'), input: {}, note: 'egal', ...more(undelivered) });
    assert.deepEqual(failed, { ...undelivered, outcome: 'card_failed' }, t.file);
  }
  assert.equal(compared, tools.reduce((n, t) => n + 36 * (t.handoff ? 2 : 1), 0));
});
