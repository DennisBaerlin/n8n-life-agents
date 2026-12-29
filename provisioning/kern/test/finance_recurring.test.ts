// Daueraufträge: anlegen, ändern, löschen, mit anderem Betrag buchen und Vorschläge senden. Karten und Ablehnungen sind mit dem letzten
// n8n-Ablauf (fixtures/shipped/finance_recurring.json) verglichen, Beschreibung und Felder in finance_lib.test.ts.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { JsonObject, TelegramOut } from '../src/types.ts';
import { shippedSend } from './cron_bench.ts';
import { CHILD, OWNER, PARTNER } from './helpers.ts';
import { builtNodes, evaluate, manifestOf, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
const tasks: Record<string, number> = {};
const day = async (offset: number) => (await b.admin.one<{ d: string }>('SELECT (core.fn_today() + $1::int)::text AS d', [offset]))!.d;

before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_recurring' });
  await b.admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, on_reply, package) VALUES ('recurring_group', 'finance.fn_prompt_answer_recurring_group', 'supersede', 'finance')");
  await b.admin.many("INSERT INTO finance.currencies (code) VALUES ('USD') ON CONFLICT DO NOTHING");
  await b.admin.many(`INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Giro', 'cash', 'EUR'), ('Dollarkonto', 'cash', 'USD'), ('Doppelt', 'cash', 'EUR'), ('Doppelt', 'p2p', 'EUR'),
    ('Rücklage', 'p2p', 'EUR'), ('Puffer', 'p2p', 'EUR'), ('Polster', 'p2p', 'EUR'), ('Reserve', 'cash', 'EUR'), ('Topf', 'cash', 'EUR'), ('Zweitkonto', 'cash', 'EUR')`);
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('Reise', 5000, current_date + 365, 'active')");
  // Im Topf liegt Geld für die Reise: Ein Übertrag dorthin füllt ein Sparziel.
  await b.admin.many(`INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
    SELECT a.id, x.amount, current_date - 120, 'other', g.id FROM (VALUES ('Rücklage', 3000), ('Puffer', 3500), ('Polster', 3500), ('Reserve', 3000), ('Topf', 500)) x(name, amount)
      JOIN finance.accounts a USING (name) LEFT JOIN finance.savings_goals g ON a.name = 'Topf'`);
  const add = (name: string, account: string, amount: number, first: string, o: { every?: number; unit?: string; dom?: number; target?: string; status?: string; until?: string; from?: string; after?: string } = {}) => b.admin.many(
    `INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to, status, target_account_id, predecessor_id)
     VALUES ($1, (SELECT id FROM finance.accounts WHERE name = $2), $3, $4, $5::finance.schedule_unit, $6, $7, $8, $9, $10::finance.payment_status, (SELECT id FROM finance.accounts WHERE name = $11), (SELECT max(id) FROM finance.recurring_payments WHERE name = $12))`,
    [name, account, amount, o.every ?? 1, o.unit ?? 'month', o.dom ?? null, first, o.from ?? first, o.until ?? null, o.status ?? 'active', o.target ?? null, o.after ?? null]);

  // Jährlich heißt: im Rückblick von 90 Tagen genau ein Termin. Kein Termin liegt mehr als 60 Tage zurück: So weit rechnet ein Sollwert ab heute.
  const [ago, soon] = [await day(-20), await day(-10)];
  await add('Strom', 'Giro', -80, ago, { unit: 'year' });
  await add('Übertrag', 'Giro', -50, ago, { unit: 'year', target: 'Zweitkonto' });
  await add('Turnen', 'Giro', -30, await day(-58), { every: 4, unit: 'week' });
  await add('Zeitung', 'Giro', -12, ago, { unit: 'year' });
  await b.admin.many("INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, paused) SELECT id, first_payment_date, true FROM finance.recurring_payments WHERE name = 'Zeitung'");
  // Der offene Termin gehört noch dem alten Betrag.
  await add('Pension', 'Dollarkonto', 100, ago, { unit: 'year', until: soon });
  await add('Pension', 'Dollarkonto', 120, ago, { unit: 'year', from: soon, after: 'Pension' });

  await add('Lohn', 'Giro', 2500, '2035-01-15');
  await add('Verein', 'Dollarkonto', -20, await day(-58), { every: 4, unit: 'week', status: 'paused' });
  await add('Umschichtung', 'Puffer', -1000, '2035-01-15', { target: 'Giro' });
  await add('Zuwachs', 'Giro', -25, '2035-01-15', { target: 'Topf' });
  await add('Versehen', 'Giro', -9, '2035-01-15');
  await add('Kita', 'Giro', -200, '2035-01-31', { dom: -1, until: '2035-06-15', status: 'paused' });
  await add('Kita', 'Giro', -250, '2035-06-15', { dom: 15, until: '2035-12-01', status: 'paused', after: 'Kita' });
  await add('Garage', 'Dollarkonto', -60, '2035-01-05', { dom: 5, until: '2035-06-15' });
  await add('Garage', 'Dollarkonto', -70, '2035-06-15', { dom: 15, after: 'Garage' });

  for (const [tool, input] of Object.entries(HANDOFF)) {
    tasks[tool] = (await b.admin.one<{ id: number }>(`INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, wanted)
      VALUES ('finance', 'finance', 'kern_erika', 's', 'other', $1, 'working', now() - interval '2 minutes', $2::jsonb) RETURNING id`, [tool, JSON.stringify({ tool, input: { ...input, amount: 99 } })]))!.id;
  }
});
after(async () => { await b?.drop(); });
beforeEach(() => { for (const seen of [b.alerts, b.sent]) seen.length = 0; });

const PAYMENTS = `SELECT r.name, a.name AS account, t.name AS target, r.amount::float8 AS amount, r.schedule_interval AS every, r.schedule_unit::text AS unit, r.schedule_day_of_month AS day,
    r.first_payment_date::text AS first, r.valid_from::text AS starts, r.valid_to::text AS ends, r.status::text AS status, r.notes, r.executed_by AS by
  FROM finance.recurring_payments r JOIN finance.accounts a ON a.id = r.account_id LEFT JOIN finance.accounts t ON t.id = r.target_account_id WHERE r.name = ANY ($1) ORDER BY r.id`;
const BOOKED = `SELECT a.name AS account, t.amount::float8 AS amount, t.recurring_due_date::text AS due, r.amount::float8 AS planned
  FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id JOIN finance.recurring_payments r ON r.id = t.recurring_payment_id WHERE r.name = ANY ($1) ORDER BY t.id`;
const PLAIN = { target: null, every: 1, unit: 'month', day: null, ends: null, status: 'active', notes: null, by: null };
const CREATED = { handoff_diff: '', recurring_payment_id: 'id', savings_funding: '' };
const SET = { handoff_diff: '', recurring_payment_id: 'id', split: false, cashflow_coverage: '', first_due: '' };

type Given<T> = T | ((at: typeof day) => Promise<T>);
const given = async <T>(x: Given<T>): Promise<T> => (typeof x === 'function' ? (x as (at: typeof day) => Promise<T>)(day) : x);
interface Case {
  title: string; tool: string; input: JsonObject; who?: number;
  // Beschriftungen und Hinweise, an denen man sieht, dass die Karte den gemeinten Fall zeigt.
  shows?: string[]; hides?: string[];
  // Eine Kennung steht als 'id', ein Hinweis der Datenbank als 'note'. saved: alle Zeilen dieses Namens danach.
  result: Given<JsonObject>; saved: Given<JsonObject[]>;
}
// Reihenfolge zählt: Die Stände bauen aufeinander auf.
const CASES: Case[] = [
  { title: 'Einnahme, nur Pflichtfelder; bis dahin sind die Ausgaben höher', tool: 'create_recurring_payment', input: { name: 'Gehalt Erika', account_name: 'Giro', direction: 'income', amount: 2500, schedule_unit: 'month', first_payment_date: '2035-03-15' },
    shows: ['finance.label.credit_day'], hides: ['finance.label.debit_day', 'core.label.note'],
    result: { ...CREATED, monthly_equivalent: 2500, cashflow_coverage: 'note' }, saved: [{ ...PLAIN, name: 'Gehalt Erika', account: 'Giro', amount: 2500, first: '2035-03-15', starts: '2035-03-15' }] },
  { title: 'Ausgabe in Dollar mit allen Angaben', tool: 'create_recurring_payment', who: PARTNER,
    input: { name: 'Beitrag', account_name: 'dollarkonto', direction: 'expense', amount: 30.5, schedule_unit: 'month', schedule_interval: '3', schedule_day_of_month: '-1', first_payment_date: '2035-03-31', valid_from: '2035-03-01',
      valid_to: '2036-12-31', notes: 'Muster', counterparty_iban: 'DE89370400440532013000' },
    shows: ['finance.label.debit_day', 'finance.note.recurring_iban_key'], hides: ['finance.label.credit_day'],
    result: { ...CREATED, monthly_equivalent: -10.17, cashflow_coverage: '' },
    saved: [{ ...PLAIN, name: 'Beitrag', account: 'Dollarkonto', amount: -30.5, every: 3, day: -1, first: '2035-03-31', starts: '2035-03-01', ends: '2037-01-01', notes: 'Muster' }] },

  { title: 'nur Pflichtfelder', tool: 'create_recurring_transfer', input: { name: 'Sparen', from_account_name: 'Giro', to_account_name: 'Zweitkonto', amount: 200, schedule_unit: 'month', first_payment_date: '2035-03-15' },
    shows: ['finance.label.valid_to'], hides: ['finance.label.last_transfer', 'finance.note.until_free_money'],
    result: { ...CREATED, monthly_equivalent: -200 }, saved: [{ ...PLAIN, name: 'Sparen', account: 'Giro', target: 'Zweitkonto', amount: -200, first: '2035-03-15', starts: '2035-03-15' }] },

  { title: 'neuer Betrag ab einem Tag', tool: 'set_recurring_payment', input: { payment_name: 'Lohn', amount: '2.700,50', valid_from: '2035-05-01' }, who: PARTNER,
    shows: ['finance.tpl.new_amount_from_date'], hides: ['core.label.status', 'finance.label.effective_from'], result: { ...SET, split: true, first_due: '2035-05-15' },
    saved: [{ ...PLAIN, name: 'Lohn', account: 'Giro', amount: 2500, first: '2035-01-15', starts: '2035-01-15', ends: '2035-05-01' }, { ...PLAIN, name: 'Lohn', account: 'Giro', amount: 2700.5, first: '2035-01-15', starts: '2035-05-01' }] },
  { title: 'pausiert, wieder aktiv mit neuem Betrag', tool: 'set_recurring_payment', input: { payment_name: 'Verein', status: 'active', amount: '25', new_name: 'Sportverein', notes: 'neu' },
    shows: ['finance.tpl.new_amount_resumed', 'core.label.status', 'finance.label.next_payment', 'finance.label.new_name'], hides: ['finance.note.no_auto_resume', 'finance.label.effective_from'],
    result: async (at) => ({ ...SET, split: true, first_due: await at(26) }),
    saved: async (at) => [{ ...PLAIN, name: 'Verein', account: 'Dollarkonto', amount: -20, every: 4, unit: 'week', first: await at(-58), starts: await at(-58), ends: await at(0) },
      { ...PLAIN, name: 'Sportverein', account: 'Dollarkonto', amount: -25, every: 4, unit: 'week', first: await at(-58), starts: await at(0), notes: 'neu' }] },

  { title: 'ein Versehen', tool: 'delete_recurring_payment', input: { recurring_payment_name: 'Versehen' }, shows: ['core.label.amount', 'finance.label.booked_occurrences', 'finance.note.delete_rp_hard'], hides: ['finance.label.planned'],
    result: { action: 'deleted', recurring_payment_id: 'id', planned_from: '', remaining_amount: '' }, saved: [] },
  { title: 'geplante Änderung, die auch den Tag verlegt', tool: 'delete_recurring_payment', input: { recurring_payment_name: 'Garage' }, who: PARTNER,
    shows: ['finance.label.planned', 'finance.note.delete_rp_planned', 'finance.note.delete_rp_planned_day'], hides: ['core.label.amount', 'finance.note.delete_rp_hard', 'finance.note.delete_rp_planned_paused', 'finance.note.delete_rp_planned_ends'],
    result: { action: 'planned_change_deleted', recurring_payment_id: 'id', planned_from: '2035-06-15', remaining_amount: 60 },
    saved: [{ ...PLAIN, name: 'Garage', account: 'Dollarkonto', amount: -60, day: 5, first: '2035-01-05', starts: '2035-01-05' }] },

  { title: 'mehr als 5 % über dem Plan', tool: 'book_recurring_occurrence', input: { recurring_payment_name: 'Strom', actual_amount: 95 }, shows: ['finance.note.deviation_planned'],
    result: { due_date: 'due', transaction_id: 'id', amount: -95, plan_amount: -80 }, saved: async (at) => [{ account: 'Giro', amount: -95, due: await at(-20), planned: -80 }] },
  { title: 'Termin des alten Betrags, 4 % darunter', tool: 'book_recurring_occurrence', input: { recurring_payment_name: 'Pension', actual_amount: 96 }, who: PARTNER, hides: ['finance.note.deviation_planned'],
    result: { due_date: 'due', transaction_id: 'id', amount: 96, plan_amount: 100 }, saved: async (at) => [{ account: 'Dollarkonto', amount: 96, due: await at(-20), planned: 100 }] },
  { title: 'einer von mehreren offenen', tool: 'book_recurring_occurrence', input: { recurring_payment_name: 'Turnen', actual_amount: 30, due_date: '-30 days' },
    result: { due_date: 'due', transaction_id: 'id', amount: -30, plan_amount: -30 }, saved: async (at) => [{ account: 'Giro', amount: -30, due: await at(-30), planned: -30 }] },
  { title: 'Übertrag mit anderem Betrag, beide Seiten', tool: 'book_recurring_occurrence', input: { recurring_payment_name: 'Übertrag', actual_amount: 60 },
    result: { due_date: 'due', amount: -60, plan_amount: -50 }, saved: async (at) => [{ account: 'Giro', amount: -60, due: await at(-20), planned: -50 }, { account: 'Zweitkonto', amount: 60, due: await at(-20), planned: -50 }] },
];
const NOTES = ['cashflow_coverage', 'savings_funding'];
const shape = (r: JsonObject, due?: string): JsonObject => Object.fromEntries(Object.entries(r).filter(([, v]) => v !== undefined).map(([k, v]) =>
  [k, k.endsWith('_id') && typeof v === 'number' ? 'id' : NOTES.includes(k) && v !== '' ? 'note' : k === 'due_date' && v === due ? 'due' : v]));
const shown = (parked: { request: { summary: { lines: { label?: string; value: unknown }[] } } }) => parked.request.summary.lines.flatMap((l) => [l.label, l.value]);

for (const c of CASES) {
  test(`${c.tool}, ${c.title}: Karte wie in n8n, ohne Ja nichts, mit Ja genau diese Zeilen`, async () => {
    const names = ['name', 'payment_name', 'new_name', 'recurring_payment_name'].flatMap((k) => c.input[k] ?? []);
    const stored = () => b.admin.many<JsonObject>(c.tool.startsWith('book_') ? BOOKED : PAYMENTS, [names]);
    const old = await stored();
    const parked = await b.sameCard(c.tool, c.input, c.who);
    const on = shown(parked);
    assert.deepEqual([(c.shows ?? []).filter((x) => !on.includes(x)), (c.hides ?? []).filter((x) => on.includes(x))], [[], []], JSON.stringify(on));
    assert.ok(!Object.values(parked.request.params).includes(''), 'Fehlendes bleibt ungenannt');
    assert.equal((await b.cancelled(parked, 'declined')).ok, false);
    assert.deepEqual(await stored(), old);
    const { ok, ...r } = await b.commit(await b.sameCard(c.tool, c.input, c.who));
    assert.deepEqual([ok, shape(r, String(parked.request.params.due_date))], [true, await given(c.result)]);
    assert.deepEqual(await stored(), await given(c.saved));
    assert.deepEqual(b.alerts, []);
  });
}

// Weitere Fassungen der Karten; gespeichert wird derselbe Weg wie oben.
const CARDS: [title: string, tool: string, input: JsonObject, shows: string[], hides?: string[]][] = [
  ['nur Name und Ende', 'set_recurring_payment', { payment_name: 'Gehalt Erika', new_name: 'Gehalt', valid_to: '2036-01-31' }, ['finance.label.new_name', 'finance.label.valid_to', 'finance.note.no_auto_resume'], ['core.label.status', 'finance.tpl.new_amount_from_today']],
  ['nur ein neuer Tag', 'set_recurring_payment', { payment_name: 'Gehalt Erika', schedule_day_of_month: '-2' }, ['finance.label.debit_day', 'finance.label.effective_from']],
  ['neuer Betrag ab sofort', 'set_recurring_payment', { payment_name: 'Turnen', amount: '35' }, ['finance.tpl.new_amount_from_today']],
  ['neuer Betrag und neuer Tag', 'set_recurring_payment', { payment_name: 'Gehalt Erika', amount: '2600', valid_from: '2035-06-01', schedule_day_of_month: '20' }, ['finance.tpl.new_amount_from_date', 'finance.label.debit_day'], ['finance.label.effective_from']],
  ['pausieren', 'set_recurring_payment', { payment_name: 'Turnen', status: 'paused' }, ['core.label.status', 'finance.note.no_auto_resume']],
  ['schon pausiert, nichts anderes genannt', 'set_recurring_payment', { payment_name: 'Kita', status: 'paused' }, ['core.label.status']],
  ['schon pausiert, dazu eine Notiz', 'set_recurring_payment', { payment_name: 'Kita', status: 'paused', notes: 'Sommerpause' }, ['core.label.note'], ['core.label.status']],
  ['wieder aktiv ab einem Tag', 'set_recurring_payment', { payment_name: 'Kita', status: 'active', valid_from: '2035-07-01' }, ['finance.label.next_payment'], ['finance.label.effective_from', 'finance.note.no_auto_resume']],
  ['nur wer überweist', 'set_recurring_payment', { payment_name: 'Umschichtung', executed_by: 'manual' }, ['finance.label.executed_by'], ['finance.note.until_free_money']],
  ['bis das freie Geld weg ist, über die Bank', 'set_recurring_payment', { payment_name: 'Umschichtung', until_free_money: 'true', executed_by: 'bank' }, ['finance.label.last_transfer', 'finance.note.until_free_money', 'finance.note.until_free_money_bank']],
  ['geplante Änderung einer pausierten Zahlung mit Ende', 'delete_recurring_payment', { recurring_payment_name: 'Kita' }, ['finance.note.delete_rp_planned_day_end', 'finance.note.delete_rp_planned_paused', 'finance.note.delete_rp_planned_ends']],
  ['füllt ein Sparziel, ausdrücklich bestätigt', 'delete_recurring_payment', { recurring_payment_name: 'Zuwachs', confirm_feeds_savings: 'true' }, ['finance.note.delete_rp_hard']],
];
for (const [title, tool, input, shows, hides = []] of CARDS) {
  test(`${tool}, ${title}: Karte wie in n8n`, async () => {
    const on = shown(await b.sameCard(tool, input));
    assert.deepEqual([shows.filter((x) => !on.includes(x)), hides.filter((x) => on.includes(x))], [[], []], JSON.stringify(on));
  });
}

test('create_recurring_transfer bis das freie Geld weg ist: letzter Termin aus der Datenbank, null Euro sind ein Betrag, genau ein Schlusssatz je Weg', async () => {
  for (const [from, executed_by, free, end] of [['Rücklage', undefined, 0, 'manual'], ['Rücklage', 'bank', 0, 'bank'], ['Reserve', undefined, 0, 'unsure'], ['Polster', 'manual', 500, 'manual']] as const) {
    const input = { name: `Abbau ${from}`, from_account_name: from, to_account_name: 'Dollarkonto', amount: 1000, schedule_unit: 'month', first_payment_date: '2035-03-15', until_free_money: 'true', ...(executed_by && { executed_by }) };
    const parked = await b.sameCard('create_recurring_transfer', input);
    const { lines } = parked.request.summary;
    assert.deepEqual(lines.filter((l) => String(l.value).startsWith('finance.note.until_free_money')).map((l) => l.value), ['finance.note.until_free_money', `finance.note.until_free_money_${end}`]);
    assert.equal(lines.find((l) => l.value === 'finance.note.until_free_money')!.params!.free !== undefined && parked.request.params.free_after, free);
    assert.equal(lines.find((l) => l.label === 'finance.label.last_transfer')!.value, '2035-05-15');
    assert.ok(!lines.some((l) => l.label === 'finance.label.valid_to'));
  }
});

test('Ja auf eine geplante Änderung, die es nicht mehr gibt: Die Zahlung selbst bleibt stehen', async () => {
  const parked = await b.card('delete_recurring_payment', { recurring_payment_name: 'Kita' });
  await b.admin.many("DELETE FROM finance.recurring_payments WHERE name = 'Kita' AND predecessor_id IS NOT NULL");
  const r = await b.commit(parked);
  assert.equal(r.ok, false);
  assert.match(String(r.reason), /changed after the confirmation card/);
  assert.equal((await b.admin.many(PAYMENTS, [['Kita']])).length, 1);
});

const HANDOFF: Record<string, JsonObject> = {
  create_recurring_payment: { name: 'Plan-Beitrag', account_name: 'Giro', direction: 'expense', amount: 10, schedule_unit: 'month', first_payment_date: '2035-03-15' },
  create_recurring_transfer: { name: 'Plan-Übertrag', from_account_name: 'Giro', to_account_name: 'Zweitkonto', amount: 10, schedule_unit: 'month', first_payment_date: '2035-03-15' },
  set_recurring_payment: { payment_name: 'Lohn', amount: '2800', valid_from: '2035-08-01' },
};
test('Vereinbarter Plan-Eintrag: Nein gibt ihn frei, Ja erledigt ihn und nennt die Abweichung', async () => {
  for (const [tool, wanted] of Object.entries(HANDOFF)) {
    const input = { ...wanted, handoff_task_id: String(tasks[tool]) };
    const status = async () => (await b.admin.one<{ status: string }>('SELECT status FROM agent.handoff_tasks WHERE id = $1', [tasks[tool]]))!.status;
    await b.cancelled(await b.sameCard(tool, input), 'declined');
    assert.equal(await status(), 'open', tool);
    const r = await b.commit(await b.sameCard(tool, input));
    assert.deepEqual([r.ok, await status(), (JSON.parse(String(r.handoff_diff)) as JsonObject[]).map((d) => d.field)], [true, 'done', ['amount']], tool);
  }
});

// Jede Eingabe trägt auch den nächsten Fehler: Gemeldet wird der erste.
const REFUSALS: [tool: string, node: string, input: JsonObject][] = [
  ['book_recurring_occurrence', 'Payment ambiguous', { recurring_payment_name: 'Nirgends', actual_amount: -1 }],
  ['book_recurring_occurrence', 'Due date unclear', { recurring_payment_name: 'Turnen', actual_amount: -1 }],
  ['book_recurring_occurrence', 'Due date unclear', { recurring_payment_name: 'Turnen', actual_amount: -1, due_date: 'yesterday' }],
  ['book_recurring_occurrence', 'No open occurrence', { recurring_payment_name: 'Zeitung', actual_amount: -1 }],
  ['book_recurring_occurrence', 'No open occurrence', { recurring_payment_name: 'Umschichtung', actual_amount: -1 }],
  ['create_recurring_payment', 'Account ambiguous', { name: 'Neu', account_name: 'Doppelt', direction: 'seitwärts', amount: 1, schedule_unit: 'month', first_payment_date: 'irgendwann' }],
  ['create_recurring_transfer', 'From ambiguous', { name: 'Neu', from_account_name: 'Doppelt', to_account_name: 'Nirgends', amount: 1, schedule_unit: 'month', first_payment_date: 'today' }],
  ['create_recurring_transfer', 'To ambiguous', { name: 'Neu', from_account_name: 'Giro', to_account_name: 'Doppelt', amount: -1, schedule_unit: 'month', first_payment_date: 'today' }],
  ['set_recurring_payment', 'Payment ambiguous', { payment_name: 'Nirgends', amount: '-1' }],
  ['delete_recurring_payment', 'Recurring Payment not found', { recurring_payment_name: 'Nirgends' }],
];
test('Ablehnungen vor der Karte: wörtlich und in der Reihenfolge des letzten n8n-Ablaufs; ein Zubringer scheitert im Probelauf', async () => {
  // Der gebaute Satz nennt die offenen Termine aus dem Knoten davor; ein Sollwert enthält sie schon.
  const open = async (input: JsonObject) => (await b.admin.one<JsonObject>(nodeOf(builtNodes('finance', 'tool_book_recurring_occurrence'), 'Find occurrence').parameters.query!.replace(/^=/, ''),
    [JSON.stringify({ id: (await b.admin.one<{ id: number }>('SELECT id FROM finance.fn_resolve_recurring_payment($1, TRUE)', [input.recurring_payment_name]))!.id, due_date: input.due_date ?? '' })]))!;
  for (const [tool, node, input] of REFUSALS) {
    const reads = tool === 'book_recurring_occurrence' && node !== 'Payment ambiguous' && manifestOf('finance').runtime !== 'kern';
    await b.sameRefusal(tool, input, node, OWNER, { $json: reads ? await open(input) : {} });
  }
  assert.match(String((await b.result('book_recurring_occurrence', { recurring_payment_name: 'Zeitung', actual_amount: 1 })).error), /fell into a pause/);
  const r = await b.result('delete_recurring_payment', { recurring_payment_name: 'Zuwachs' });
  assert.deepEqual([r.ok, r.card_sent, r.code], [false, false, 'feeds_savings']);
  assert.deepEqual(b.alerts, []);
});

// ---- Vorschläge ---------------------------------------------------------------------------------------------------
const SUGGEST = 'tool_send_recurring_suggestions';
const suggest = async (name: string, amount: number, unit = 'month') => (await b.admin.one<{ id: number }>(
  `INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, source, origin, chat_id, version, merged_at)
   SELECT '11111111-1111-4111-8111-111111111111', (SELECT count(*) + 1 FROM finance.import_staging), 'recurring_payment',
     jsonb_build_object('name', $1::text, 'series', $1::text, 'account_id', a.id, 'account', a.name, 'direction', 'expense', 'amount', $2::numeric, 'schedule_unit', $3::text, 'schedule_interval', 1, 'schedule_day_of_month', 5,
       'first_payment_date', '2035-01-05', 'recurring_kind', 'subscription', 'rhythm_hint', 'monthly', 'origin_kind', 'statement',
       'occurrences', (SELECT jsonb_agg(jsonb_build_object('date', (date_trunc('month', core.fn_today()) - make_interval(months => g) + interval '4 days')::date, 'amount', -$2::numeric, 'account_id', a.id)) FROM generate_series(0, 2) g)),
     'staged', 'vision', 'recurring_suggestion', $4, 1, now() FROM finance.accounts a WHERE a.name = 'Dollarkonto' RETURNING id`, [name, amount, unit, String(OWNER)]))!.id;
// Antwort des letzten n8n-Ablaufs, aus dem, was sein Knoten „Collect results“ gezählt hätte.
const replied = (counted: JsonObject) => b.recorded(`send_recurring_suggestions, gezählt ${JSON.stringify(counted)}`, () => ({ ok: true, ...Object.fromEntries(nodeOf(builtNodes('finance', SUGGEST), 'Return').parameters.assignments!.assignments.filter((a) => a.name !== 'ok')
  .map((a) => [a.name, evaluate(a.value, { 'Collect results': { sent: [], rejected: [], more: 0, group: 0, open_count: 0, tried: 0, ...counted } })])) }) as JsonObject);
const stamps = () => b.admin.many<{ name: string; status: string; sent: number | null }>("SELECT payload->>'name' AS name, status, sent_version AS sent FROM finance.import_staging ORDER BY id");
const send = async (who: Parameters<ToolBench['result']>[2] = OWNER) => b.result('send_recurring_suggestions', {}, who);

test('send_recurring_suggestions: Knopf-Nachricht wie in n8n; ein Sende-Fehler hält die übrigen nicht auf, und vermerkt wird nur Gesendetes', async () => {
  assert.deepEqual(await send(), await replied({}));
  await suggest('Abo Eins', 6);
  const { items } = await b.admin.fn<{ items: JsonObject[] }>('finance.fn_get_recurring_suggestion_queue', { chat_id: String(OWNER) });
  assert.deepEqual([await send(CHILD), b.sent], [await replied({}), []]);
  const ctx = await b.context();
  assert.deepEqual(await send(ctx), await replied({ sent: [1], tried: 1, open_count: 1 }));
  const want = await b.recorded('send_recurring_suggestions: Nachricht', () => shippedSend('finance', SUGGEST, 'Send suggestion', { Start: { chat_id: String(OWNER) } }, items[0]));
  assert.deepEqual(b.sent.map((s) => [s.chat, s.args[0], (s.args[1] as { buttons: { text: string; data: string }[][] }).buttons.map((r) => r.map((x) => [x.text, x.data]))]), [[want.chat, want.text, want.buttons]]);
  // Der Text der Nachricht steht in keinem Schritt.
  assert.ok(!JSON.stringify(await b.admin.many('SELECT * FROM agent.run_steps WHERE run_id = $1', [ctx.runId])).includes('Abo Eins'));
  assert.deepEqual(await send(), await replied({ open_count: 1 }), 'schon im Chat');

  // Solange eine Frage offen ist, gehen auch mehrere einzeln hinaus.
  await suggest('Abo Zwei', 7);
  await suggest('Abo Drei', 8);
  await suggest('Abo Unklar', 9, 'nie');
  await b.admin.many("INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, ord, status, card, options, payload) VALUES ($1, 'kern_erika', 'agent.finance', 'recurring_group', 1, 'open', '{}', '[]', '{}')", [String(OWNER)]);
  b.sent.length = 0;
  const { tg } = ctx;
  const flaky = { sendText: async (...args: Parameters<TelegramOut['sendText']>) => {
    if (args[1].includes('Abo Drei')) throw new KernError('telegram', 'tg_429', { status: 429 });
    return tg.sendText(...args);
  } } as TelegramOut;
  assert.deepEqual(await send(await b.context(OWNER, { tg: flaky })), await replied({ sent: [1], rejected: [1], tried: 2, open_count: 4 }));
  assert.deepEqual((await stamps()).map((s) => [s.name, s.status, s.sent]), [['Abo Eins', 'staged', 1], ['Abo Zwei', 'staged', 1], ['Abo Drei', 'staged', null], ['Abo Unklar', 'declined', null]]);
  assert.deepEqual(await send(), await replied({ sent: [1], tried: 1, open_count: 3 }), 'der gescheiterte kommt beim nächsten Aufruf');
  assert.deepEqual([b.sent.length, b.alerts], [2, []]);
});

test('send_recurring_suggestions, ab zwei: eine wartende Frage statt Nachrichten, ohne Vermerk', async () => {
  await b.admin.many('DELETE FROM agent.chat_prompts');
  await b.admin.many('DELETE FROM finance.import_staging');
  await suggest('Abo Vier', 10);
  await suggest('Abo Fünf', 11);
  assert.deepEqual(await send(), await replied({ group: 2, open_count: 2 }));
  assert.deepEqual([b.sent, (await stamps()).map((s) => s.sent), await b.admin.many('SELECT kind, status FROM agent.chat_prompts')], [[], [null, null], [{ kind: 'recurring_group', status: 'queued' }]]);
});
