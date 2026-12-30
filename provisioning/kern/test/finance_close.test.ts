// Finanzen schließen: Konto, Versicherung, Vorsorge, Sparziel, Sparplan. Karte wie im letzten n8n-Ablauf (fixtures/shipped/finance_close.json), danach der gespeicherte Stand.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { FnName, JsonObject } from '../src/types.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
// „Irrtum“ hat in jeder Tabelle nichts Gebuchtes und nur die nötigsten Angaben, „Doppelt“ gibt es zweimal.
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_close' });
  const make = async (fn: string, p: JsonObject): Promise<JsonObject> => {
    const r = await b.admin.fn(`finance.fn_create_${fn}` as FnName, p);
    assert.equal(r.ok, true, `${fn} ${JSON.stringify(r)}`);
    return r;
  };
  const { account_id: giro } = await make('account', { name: 'Musterkonto', account_type: 'cash', opening_balance: 5000 });
  const { account_id: pot } = await make('account', { name: 'Sparkonto', account_type: 'cash', opening_balance: 3000 });
  await make('account', { name: 'Altkonto', account_type: 'cash', currency: 'USD', fee_amount: 3, fee_unit: 'month', fee_day_of_month: 15, fee_first_date: 'tomorrow' });
  await make('account', { name: 'Irrtum', account_type: 'wallet' });
  await make('account', { name: 'Wechselkonto', account_type: 'cash' });
  await make('account', { name: 'Musterdepot', account_type: 'stocks_depot', settlement_id: giro });
  const rate = { debit_account_id: giro, first_payment_date: 'today' };
  await make('insurance', { ...rate, name: 'Hausrat', insurance_company: 'Lindenversicherung', policyholder_person_id: 'kern_lena', premium_amount: '30', schedule_interval: '3', schedule_unit: 'month' });
  await make('insurance', { name: 'Irrtum' });
  await make('pension', { ...rate, name: 'Betriebsrente', pension_type: 'private', provider: 'Lindenrente', contribution_amount: 150 });
  await make('pension', { name: 'Nur Bescheid', pension_type: 'private' });
  await make('pension', { name: 'Irrtum', pension_type: 'ruerup' });
  const plan = { depot_name: 'Musterdepot', amount: 100, schedule_interval: 1, schedule_unit: 'month', first_payment_date: 'today' };
  await make('savings_plan', { ...plan, name: 'Weltplan', isin: 'IE00BK5BQT80', symbol: 'KERNTEST', security_name: 'Musterfonds' });
  await make('savings_plan', { ...plan, name: 'Irrtum', isin: 'IE00B5BMR087', symbol: 'KARG', security_name: 'Fonds' });
  await b.admin.many("UPDATE finance.savings_plans SET security_name = '' WHERE symbol = 'KARG'");
  const goal = { target_amount: 6000, reserve_account_id: pot };
  const date = '2035-06-30';
  await make('savings_goal', { ...goal, name: 'Reise', target_date: date, account_id: giro, first_payment_date: 'today' });
  await make('savings_goal', { ...goal, name: 'Fahrrad', target_date: date, account_id: giro, first_payment_date: 'today' });
  await make('savings_goal', { ...goal, name: 'Auto', target_date: date, already_saved: 500, account_id: giro, first_payment_date: 'today' });
  await b.admin.many("INSERT INTO finance.savings_goals (name, kind, target_months, status) VALUES ('Irrtum', 'emergency_reserve', 3, 'active')");
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date) SELECT 'Doppelt', 10, '2035-06-30' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('Urlaub', 1000, '2024-06-30', 'completed'), ('Urlaub', 2000, '2035-06-30', 'active')");
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency) SELECT 'Doppelt', 'cash', 'EUR' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.insurances (name, valid_from) SELECT 'Doppelt', current_date FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.pension (name, pension_type) SELECT 'Doppelt', 'private' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.pension_statements (pension_id, statement_date) SELECT id, current_date - 30 FROM finance.pension WHERE name IN ('Betriebsrente', 'Nur Bescheid')");
  for (const [table, name] of [['insurances', 'Hausrat'], ['pension', 'Betriebsrente'], ['savings_plans', 'Weltplan'], ['savings_goals', 'Reise'], ['savings_goals', 'Fahrrad']]) {
    const booked = await b.admin.many(`INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, description)
      SELECT $1, -30, current_date, 'other', recurring_payment_id, 'Rate' FROM finance.${table} WHERE name = $2 AND recurring_payment_id IS NOT NULL RETURNING id`, [giro, name]);
    assert.equal(booked.length, 1, name);
  }
});
after(async () => { await b?.drop(); });

const TABLE = { close_account: 'accounts', close_insurance: 'insurances', close_pension: 'pension', close_savings_goal: 'savings_goals', close_savings_plan: 'savings_plans' } as const;
type Tool = keyof typeof TABLE;
const inputOf = (tool: Tool, name: string, more: JsonObject = {}): JsonObject => ({ [`${tool.slice('close_'.length)}_name`]: name, ...more });
// Zustand und Ende der verknüpften Zahlung (beim Konto die Gebühr). undefined: Der Eintrag ist gelöscht.
async function stored(tool: Tool, name: string): Promise<JsonObject | undefined> {
  const account = tool === 'close_account';
  return (await b.admin.one<{ r: JsonObject }>(`SELECT to_jsonb(x) AS r FROM (SELECT t.status, r.status AS rate, r.valid_to - current_date AS ends_in${account ? ", replace(t.notes, current_date::text, 'heute') AS notes" : ''}
    FROM finance.${TABLE[tool]} t LEFT JOIN finance.recurring_payments r ON r.id = t.${account ? 'fee_' : ''}recurring_payment_id WHERE t.name = $1) x`, [name]))?.r;
}

test('Unbekannt, nicht eindeutig oder gesperrt: dieselbe Absage wie n8n, ohne Karte', async () => {
  for (const [tool, name, node] of [
    ['close_account', 'Doppelt', 'Account ambiguous'],
    ['close_account', 'Musterkonto', 'Close not possible'],
    ['close_insurance', 'Nirgendwo', 'Insurance not found'],
    ['close_pension', 'Nirgendwo', 'Pension not found'],
    ['close_savings_goal', 'Nirgendwo', 'Savings Goal not found'],
    ['close_savings_plan', 'Nirgendwo', 'Savings Plan not found'],
  ] as const) await b.sameRefusal(tool, inputOf(tool, name), node);
});

test('Was erst der Probelauf ablehnt, kommt mit seinem Grund und ohne Karte zurück', async () => {
  for (const [tool, name, more, candidates] of [
    ['close_insurance', 'Doppelt', {}, 2],
    ['close_pension', 'Doppelt', {}, 2],
    ['close_savings_goal', 'Doppelt', {}, 2],
    ['close_savings_goal', 'Auto', { outcome: 'completed' }, 0],
    ['close_savings_goal', 'Auto', { outcome: 'complete' }, 0],
  ] as const) {
    const input = inputOf(tool, name, more);
    const r = await b.admin.fn(`finance.fn_${tool}`, input);
    assert.equal(r.ok, false);
    assert.deepEqual(await b.result(tool, input), { ok: false, card_sent: false, error: r.reason, code: r.code ?? '', candidates: r.candidates ?? [] }, `${tool} ${name}`);
    assert.equal((r.candidates as unknown[] | undefined)?.length ?? 0, candidates);
  }
});

// title: Schlüssel in der Überschrift, wo beides möglich ist. row: gespeicherter Stand, ohne Angabe gelöscht.
const ENDED = { rate: 'paused', ends_in: 0 };
const NO_RATE = { rate: null, ends_in: null };
const CASES: { tool: Tool; name: string; more?: JsonObject; kind: 'end' | 'delete'; title?: string; note: string; row?: JsonObject; result: JsonObject }[] = [
  { tool: 'close_account', name: 'Altkonto', more: { closure_date: 'in 6 weeks', notes: 'Bankwechsel' }, kind: 'end', note: 'finance.hitl.line.close_fee_ends', row: { status: 'closed', rate: 'paused', ends_in: 42 }, result: { status: 'closed' } },
  { tool: 'close_account', name: 'Irrtum', kind: 'end', note: 'finance.note.close_account_warning', row: { status: 'closed', ...NO_RATE, notes: '[Geschlossen heute]' }, result: { status: 'closed' } },
  { tool: 'close_insurance', name: 'Hausrat', kind: 'end', title: 'close', note: 'finance.note.close_insurance_soft', row: { status: 'cancelled', ...ENDED }, result: { action: 'closed', tx_count: 1 } },
  { tool: 'close_insurance', name: 'Irrtum', kind: 'delete', title: 'delete', note: 'finance.note.close_insurance_hard', result: { action: 'deleted', tx_count: 0 } },
  { tool: 'close_pension', name: 'Betriebsrente', kind: 'end', title: 'close', note: 'finance.note.close_pension_soft', row: { status: 'paused', ...ENDED }, result: { action: 'closed', tx_count: 1 } },
  // Nichts gebucht, aber ein Bescheid: nur beendet.
  { tool: 'close_pension', name: 'Nur Bescheid', kind: 'end', title: 'close', note: 'finance.note.close_pension_soft', row: { status: 'paused', ...NO_RATE }, result: { action: 'closed', tx_count: 0 } },
  { tool: 'close_pension', name: 'Irrtum', kind: 'delete', title: 'delete', note: 'finance.note.close_pension_hard', result: { action: 'deleted', tx_count: 0 } },
  { tool: 'close_savings_plan', name: 'Weltplan', kind: 'end', title: 'close', note: 'finance.note.close_plan_soft', row: { status: 'paused', ...ENDED }, result: { action: 'closed', tx_count: 1 } },
  { tool: 'close_savings_plan', name: 'Irrtum', kind: 'delete', title: 'delete', note: 'finance.note.close_plan_hard', result: { action: 'deleted', tx_count: 0 } },
  { tool: 'close_savings_goal', name: 'Reise', kind: 'end', title: 'cancelled', note: 'finance.note.close_goal_cancel', row: { status: 'cancelled', ...ENDED }, result: { action: 'closed', status: 'cancelled', tx_count: 1 } },
  { tool: 'close_savings_goal', name: 'Fahrrad', more: { outcome: 'completed' }, kind: 'end', title: 'completed', note: 'finance.note.close_goal_done', row: { status: 'completed', ...ENDED }, result: { action: 'closed', status: 'completed', tx_count: 1 } },
  { tool: 'close_savings_goal', name: 'Auto', more: { outcome: 'completed', force: 'true' }, kind: 'end', title: 'completed', note: 'finance.note.close_goal_reserve_left', row: { status: 'completed', ...ENDED }, result: { action: 'closed', status: 'completed', tx_count: 1 } },
  { tool: 'close_savings_goal', name: 'Irrtum', kind: 'delete', title: 'deleted', note: 'finance.note.close_goal_delete', result: { action: 'deleted', status: 'cancelled', tx_count: 0 } },
];

for (const c of CASES) test(`${c.tool} ${c.name}: Karte wie in n8n; nach dem Ja ist der Eintrag ${c.row ? 'beendet' : 'gelöscht'}`, async () => {
  const parked = await b.sameCard(c.tool, inputOf(c.tool, c.name, c.more));
  const { card_kind, title_params, lines } = parked.request.summary;
  assert.deepEqual([card_kind, title_params?.title], [c.kind, c.title && { kind: 'key', value: `finance.hitl.${c.tool}_${c.title}` }]);
  assert.ok(lines.some((l) => l.kind === 'note' && l.value === c.note), c.note);
  const { account_id, ...result } = await b.commit(parked);
  assert.deepEqual(result, { ok: true, ...c.result });
  assert.equal(typeof account_id, c.tool === 'close_account' ? 'number' : 'undefined');
  const row = await stored(c.tool, c.name);
  if (c.name === 'Altkonto') assert.match(String(row?.notes), /^\[Geschlossen \d{4}-\d\d-\d\d: Bankwechsel\]$/);
  assert.deepEqual(row, c.row && { ...(c.name === 'Altkonto' && { notes: row?.notes }), ...c.row });
});

test('close_savings_goal: Neben einem alten Ziel gleichen Namens zeigt die Karte das laufende, und nur dieses wird beendet', async () => {
  const goals = () => b.admin.many<JsonObject>("SELECT target_amount::int AS amount, status::text FROM finance.savings_goals WHERE name = 'Urlaub' ORDER BY id");
  const parked = await b.card('close_savings_goal', inputOf('close_savings_goal', 'Urlaub'));
  const shown = parked.request.summary.lines.find((l) => l.label === 'finance.label.target_amount');
  assert.equal(Number(shown?.value), 2000);
  assert.deepEqual(await goals(), [{ amount: 1000, status: 'completed' }, { amount: 2000, status: 'active' }]);
  assert.equal((await b.commit(parked)).ok, true);
  assert.deepEqual(await goals(), [{ amount: 1000, status: 'completed' }]);
});

test('close_savings_goal: Groß geschrieben schließt die Datenbank genauso als erledigt; die Karte sagt dasselbe, n8n nannte es Abbrechen', async () => {
  const { summary } = (await b.card('close_savings_goal', inputOf('close_savings_goal', 'Fahrrad', { outcome: 'Completed' }))).request;
  assert.deepEqual(summary.title_params?.title, { kind: 'key', value: 'finance.hitl.close_savings_goal_completed' });
});

test('Ein Nein ändert nichts; kommt vor dem Ja noch Geld aufs Konto, bleibt es offen und das Modell erfährt den Grund', async () => {
  const input = inputOf('close_account', 'Wechselkonto');
  const open = await stored('close_account', 'Wechselkonto');
  const no = await b.cancelled(await b.card('close_account', { ...input, notes: 'Versehen' }), 'declined');
  assert.equal(no.ok, false);
  const parked = await b.card('close_account', input);
  await b.admin.many("INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description) SELECT id, 25, current_date, 'other', 'Eingang' FROM finance.accounts WHERE name = 'Wechselkonto'");
  const late = await b.commit(parked);
  assert.deepEqual(Object.keys(late), ['ok', 'reason']);
  assert.match(String(late.reason), /^This account cannot be closed yet: it still holds a balance of 25\.00 EUR/);
  assert.deepEqual(await stored('close_account', 'Wechselkonto'), open);
  assert.deepEqual(b.alerts, []);
});
