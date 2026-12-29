// Zwillings-Test: dieselben Felder wie der Knoten 'Return cancelled' in jedem gebauten Werkzeug, für jeden Ausgang mit und ohne Notiz. Ein
// umgezogenes Paket hat keine mehr; für seine Werkzeuge stehen die Angaben, aus denen die Sätze entstehen, unten fest.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { loadRegistry } from '../src/loader.ts';
import { cancelledResult, ownerOnlyResult, repeatBlockedResult, unchangedResult } from '../src/tool_messages.ts';
import type { CardKind, CardSummary, JsonObject } from '../src/types.ts';
import { packagesIn } from './tool_bench.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..', '..');
const summary = (card_kind: CardKind): CardSummary => ({ title: 'x', card_kind, lines: [] });

// askMore = Zusatz zur Rückfrage nach „Anpassen“ (-AdjustAskMore), extra = Namen weiterer Rückgabe-Felder (-Extra); beide aus dem gebauten Ablauf.
interface Shipped { file: string; action: string; handoff: boolean; more: boolean; adjustAsks: boolean; askMore: string; extra: string[]; run(gate: JsonObject, start: JsonObject): JsonObject }
const FIELDS = ['ok', 'cancelled', 'message', 'outcome', 'proposal'];
// Antwort des Knotens, aus dem recognised_payments liest: eine Dauer-Zahlung, die gemeldet wird, und eine andere, die wegfällt.
const STATEMENT: JsonObject = { r: { matched: [{ kind: 'recurring', name: 'Streaming', amount: 15.99, line_date: '2026-11-03' }, { kind: 'planned', name: 'Sofa', amount: 400, line_date: '2026-11-04' }] } };
const tools: Shipped[] = [];
for (const pkg of packagesIn('n8n')) {
  const dir = path.join(ROOT, 'packages', pkg, 'workflows');
  for (const file of fs.readdirSync(dir).filter((f) => f.endsWith('.json'))) {
    const wf = JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8')) as { nodes?: { name: string; parameters: { assignments?: { assignments: { name: string; value: unknown }[] } } }[] };
    for (const node of (wf.nodes ?? []).filter((n) => n.name.startsWith('Return cancelled'))) {
      const fields = node.parameters.assignments!.assignments;
      const message = String(fields.find((f) => f.name === 'message')!.value);
      const action = /The same confirmation card for (.+?) was already not confirmed/.exec(message)?.[1];
      if (!action) continue;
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
  }
}

test('Vorbilder gefunden: einfache, mit Eintrage-Modus, mit weiteren Karten, mit Rückfrage beim Anpassen', () => {
  assert.ok(tools.length > 40, `nur ${tools.length} Werkzeuge`);
  for (const kind of ['handoff', 'more', 'adjustAsks'] as const) assert.ok(tools.some((t) => t[kind]), kind);
  assert.ok(tools.some((t) => !t.handoff && !t.adjustAsks));
  // Weitere Nutzer der Zusätze wären ein Fund: Kein Werkzeug des Kerns gibt sie bisher an.
  const short = (t: Shipped): string => /-agent\.(.+?)\.json$/.exec(t.file)![1]!;
  assert.deepEqual(tools.filter((t) => t.askMore).map((t) => [short(t), t.askMore.slice(0, 13)]), [['finance.tool_import_bank_export', ' If proposal ']]);
  assert.deepEqual(tools.filter((t) => t.extra.length).map((t) => [short(t).replace('.test_harness', ''), ...t.extra]).sort().filter((v, i, all) => String(v) !== String(all[i - 1])),
    [['finance.tool_import_bank_export', 'recognised_payments', 'positions_replaced_by_purchases', 'purchases_cash_effect', 'already_saved'], ['finance.tool_reconcile_bank_statement', 'recognised_payments']]);
});

// Name der Aktion im letzten gebauten Ablauf, dazu die Abweichungen vom Üblichen (Eintrage-Modus, Rückfrage beim Anpassen, Zusatz-Felder).
const ESTATE = [
  'create_case', 'create_contact', 'create_digital_account', 'create_provider_contract', 'create_special_asset', 'create_storage_place',
  'delete_contact', 'delete_digital_account', 'delete_provider_contract', 'delete_special_asset', 'export_emergency_binder', 'record_directive',
  'set_case', 'set_contact', 'set_digital_account', 'set_funeral_preferences', 'set_person_record', 'set_provider_contract', 'set_storage_place',
  'set_system_profile',
];
const MOVED: Record<string, [string, string[]]> = {
  'career:record_job_match': ['the record_job_match action', []],
  ...Object.fromEntries(ESTATE.map((name) => [`estate:${name}`, [`the ${name} action`, []]])),
  'estate:cancel_case': ['the cancel_case action (the case stays open)', []],
  'estate:set_case_task': ['the set_case_task action (the task status stays unchanged)', []],
};
test('Umgezogene Pakete: jedes Werkzeug mit Karte nennt seine Aktion wie vorher', async () => {
  const loaded = await loadRegistry({ packagesDir: path.join(ROOT, 'packages'), log: () => {} });
  const cards = [...loaded.tools.values()].filter((t) => packagesIn('kern').includes(t.package))
    .flatMap(({ key, def }) => ('action' in def ? [[key, [def.action, Object.keys(def.cancel ?? {})]] as const] : []));
  assert.deepEqual(Object.fromEntries(cards), MOVED);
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
  assert.ok(compared > 1000, String(compared));
});
