// Sparziele und Sparpläne: von der Eingabe über die Karte bis zu dem, was danach gespeichert ist. Karten und Ablehnungen sind mit dem letzten
// n8n-Ablauf (fixtures/shipped/finance_savings.json) verglichen, Beschreibung und Felder in finance_lib.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { CardSummary, FnName, JsonObject } from '../src/types.ts';
import { OWNER, PARTNER } from './helpers.ts';
import { builtNodes, nodeOf, renderCard, toolBench } from './tool_bench.ts';
import type { Parked, ToolBench } from './tool_bench.ts';

let b: ToolBench;
let task: number;
before(async () => {
  // Kein Kurs-Dienst erreichbar: Nach einer Ausführung bleibt die Buchung.
  b = await toolBench('finance', 'finance', { shipped: 'finance_savings', http: { request: async () => { throw new KernError('http', 'http_unreachable'); } } });
  const account = (p: JsonObject) => b.admin.fn('finance.fn_create_account' as FnName, p);
  const { account_id: giro } = await account({ name: 'Giro', account_type: 'cash', opening_balance: 50000, opening_balance_date: '2 weeks ago' });
  for (const name of ['Tagesgeld', 'Rücklagen']) await account({ name, account_type: 'cash', opening_balance: 9000 });
  await account({ name: 'Dollarkonto', account_type: 'cash', currency: 'USD', opening_balance: 900 });
  await account({ name: 'Depot', account_type: 'stocks_depot', settlement_id: giro });
  await account({ name: 'Krypto', account_type: 'crypto_depot', settlement_id: giro });
  // Zweimal derselbe Name: nicht eindeutig.
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status) SELECT 'Doppelt', 'cash', 'EUR', 'active' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) SELECT 'Doppelt', 10, '2042-01-01', 'active' FROM generate_series(1, 2)");
  // Das Haus bleibt 36 Jahre alt: Sein Alter steht auf der Karte.
  await b.admin.many("INSERT INTO finance.real_estate (name, status, current_value, living_area_m2, year_built) VALUES ('Musterhaus', 'active', 300000, 90, extract(year FROM core.fn_today())::int - 36)");
  day = (await b.admin.one<typeof day>(`SELECT d::text AS today, (d - 3)::text AS ago3, (d + 10)::text AS in10, (d + interval '18 months')::date::text AS months18, (d + interval '10 years')::date::text AS years10 FROM core.fn_today() d`))!;
  task = (await b.admin.one<{ id: number }>(`INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, wanted)
    VALUES ('finance', 'finance', 'kern_erika', 's', 'other', 'Sparplan anlegen', 'working', now() - interval '2 minutes', $1::jsonb) RETURNING id`,
  [JSON.stringify({ tool: 'create_savings_plan', input: { plan_name: 'Planwunsch', depot_name: 'Krypto', amount: 100, schedule_unit: 'month' } })]))!.id;
});
after(async () => { await b?.drop(); });

// Wie b.sameCard, dazu für Tage in Monaten oder Jahren: Die Deckung der Konten reicht zwei Jahre weit, ein Ziel zehn. recorded hielte sie als
// festen Tag, und morgen wäre der Sollwert falsch.
const FAR = [120, 24, 18];
async function farDays(): Promise<[mark: string, value: string][]> {
  const rows = await b.admin.many<{ n: number; day: string }>("SELECT n, (core.fn_today() + n * interval '1 month')::date::text AS day FROM unnest($1::int[]) n", [[...FAR, 6]]);
  // Erst die ganzen Tage, dann die Monate allein: 2028-06 steckt auch in 2028-06-29.
  return [...rows.map((r): [string, string] => [`{{Tag in ${r.n} Monaten}}`, r.day]), ...rows.map((r): [string, string] => [`{{Monat in ${r.n} Monaten}}`, r.day.slice(0, 7)])];
}
async function sameCard(title: string, tool: string, input: JsonObject, who = OWNER): Promise<Parked> {
  const parked = await b.card(tool, input, who);
  const far = await farDays();
  const swap = (card: unknown, from: 0 | 1, to: 0 | 1) => JSON.parse(far.reduce((text, pair) => text.replaceAll(`"${pair[from]}"`, `"${pair[to]}"`), JSON.stringify(card))) as CardSummary;
  const want = swap(await b.recorded(`${tool}, ${title}`, async () =>
    swap(await b.shipped(tool, { ...input, user_message: parked.ctx.task }, who)('Build Approval Summary', 'summary'), 1, 0)), 0, 1);
  const plain = (summary: CardSummary, lang: string): unknown => JSON.parse(JSON.stringify(renderCard(summary, 'finance', lang)));
  for (const lang of ['de', 'en', 'ko']) assert.deepEqual(plain(parked.request.summary, lang), plain(want, lang), `${tool} (${lang})`);
  assert.equal(parked.request.tier, await b.shippedTier(tool), `${tool}: Stufe`);
  const { def } = b.tool(tool);
  const action = await b.recorded(`${tool}: Aktion`, () => /The same confirmation card for (.+?) was already/.exec(
    nodeOf(builtNodes('finance', b.tool(tool).workflow), 'Return cancelled').parameters.assignments!.assignments.find((a) => a.name === 'message')!.value)![1]);
  assert.equal('action' in def && def.action, action, `${tool}: Satz der Aktion`);
  return parked;
}

// Alles, was diese Werkzeuge speichern, je Zeile unter eigenem Namen, ohne leere Felder.
const STORED = `SELECT 'goal ' || g.id AS key, to_jsonb(x) AS r FROM finance.savings_goals g JOIN finance.savings_goal_progress p USING (id) LEFT JOIN finance.recurring_payments rp ON rp.id = g.recurring_payment_id
    CROSS JOIN LATERAL (SELECT g.name, g.kind::text, g.goal_type::text AS type, g.target_amount::float8 AS target, g.target_date::text AS by, g.target_months::float8 AS months, g.status::text, g.priority, g.notes, g.beneficiary_person_id AS person,
      (SELECT e.name FROM finance.real_estate e WHERE e.id = g.real_estate_id) AS house, p.current_amount::float8 AS saved, rp.amount::float8 AS rate, rp.status::text AS rate_status, rp.schedule_day_of_month AS day, rp.first_payment_date::text AS first,
      (SELECT a.name FROM finance.accounts a WHERE a.id = rp.account_id) AS debit, (SELECT a.name FROM finance.accounts a WHERE a.id = rp.target_account_id) AS pot) x
  UNION ALL SELECT 'plan ' || s.id, to_jsonb(x) FROM finance.savings_plans s JOIN finance.recurring_payments rp ON rp.id = s.recurring_payment_id
    CROSS JOIN LATERAL (SELECT s.name, s.isin, s.symbol, s.security_name AS security, s.status::text, s.asset_class, s.beneficiary_person_id AS person, s.notes, (SELECT g.name FROM finance.savings_goals g WHERE g.id = s.savings_goal_id) AS goal,
      rp.amount::float8 AS amount, rp.schedule_interval AS every, rp.schedule_unit::text AS unit, rp.schedule_day_of_month AS day, rp.schedule_days_of_month AS days, rp.first_payment_date::text AS first, rp.valid_from::text AS since, rp.valid_to::text AS until) x
  UNION ALL SELECT 'tx ' || t.id, to_jsonb(x) FROM finance.transactions t
    CROSS JOIN LATERAL (SELECT (SELECT a.name FROM finance.accounts a WHERE a.id = t.account_id) AS account, t.amount::float8 AS amount, t.transaction_date::text AS on, t.shares::float8 AS shares, (SELECT g.name FROM finance.savings_goals g WHERE g.id = t.savings_goal_id) AS goal) x
  UNION ALL SELECT 'reserve ' || e.id, to_jsonb(x) FROM finance.savings_goal_reserve_entries e
    CROSS JOIN LATERAL (SELECT (SELECT a.name FROM finance.accounts a WHERE a.id = e.account_id) AS account, e.delta_native::float8 AS reserve, (SELECT g.name FROM finance.savings_goals g WHERE g.id = e.savings_goal_id) AS goal) x`;
async function stored(): Promise<Map<string, JsonObject>> {
  return new Map((await b.admin.many<{ key: string; r: JsonObject }>(STORED)).map(({ key, r }) => [key, r]));
}
// Neue Zeilen ganz, geänderte nur mit ihren neuen Werten.
async function changes(old: Map<string, JsonObject>): Promise<JsonObject[]> {
  const now = [...(await stored())].sort(([x], [y]) => x.localeCompare(y, 'de', { numeric: true }));
  return now.map(([key, r]) => Object.fromEntries(Object.entries(r).filter(([k, v]) => JSON.stringify(v) !== JSON.stringify(old.get(key)?.[k] ?? null)))).filter((r) => Object.keys(r).length);
}

interface Case {
  title: string; tool: string; input: JsonObject; who?: number;
  before?: string;   // SQL
  // Zuerst, was in der Antwort nicht leer ist (Kennungen als 'id', lange Hinweise als 'note'), dann jede geänderte Zeile der Datenbank.
  want(): [result: JsonObject, ...changed: JsonObject[]];
}
let day: Record<'today' | 'ago3' | 'in10' | 'months18' | 'years10', string>;
// Reihenfolge zählt: Die Stände bauen aufeinander auf.
const CASES: Case[] = [
  { title: 'schon angespart, ohne Rate', tool: 'create_savings_goal', want: () => [{ goal_id: 'id', monthly_rate: 0, target_date: '2042-01-01', current_amount: 1200 },
      { name: 'Reise', kind: 'goal', target: 1200, by: '2042-01-01', saved: 1200, status: 'active' }, { account: 'Tagesgeld', reserve: 1200, goal: 'Reise' }],
    input: { goal_name: 'Reise', target_amount: 1200, target_date: '2042-01-01', already_saved: '1200', reserve_account_name: 'Tagesgeld' } },
  { title: 'normales Ziel mit allen Angaben', tool: 'create_savings_goal', who: PARTNER, want: () => [{ goal_id: 'id', recurring_payment_id: 'id', monthly_rate: 923.08, target_date: '2042-01-01', current_amount: 500 },
      { name: 'Küche', kind: 'goal', type: 'other', person: 'kern_lena', target: 12500, by: '2042-01-01', priority: 2, day: 1, first: '2041-01-01', rate: -923.08, rate_status: 'active', debit: 'Giro', pot: 'Tagesgeld', saved: 500, status: 'active', notes: 'Eiche' }, { account: 'Tagesgeld', reserve: 500, goal: 'Küche' }],
    input: { goal_name: 'Küche', goal_type: 'other', target_amount: 12500, target_date: '2042-01-01', account_name: 'Giro', schedule_day_of_month: '1', first_payment_date: '2041-01-01', notes: 'Eiche', beneficiary_person: 'ich',
      reserve_account_name: 'Tagesgeld', priority: '2', already_saved: '500' } },
  { title: 'Notreserve', tool: 'create_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', monthly_rate: 100, current_amount: 0 },
      { name: 'Notreserve', kind: 'emergency_reserve', months: 3.5, day: -1, first: '2041-01-31', rate: -100, rate_status: 'active', debit: 'Giro', pot: 'Rücklagen', saved: 0, status: 'active' }],
    input: { kind: 'emergency_reserve', target_months: '3,5', monthly_savings_rate: 100, account_name: 'Giro', reserve_account_name: 'Rücklagen', schedule_day_of_month: '-1', first_payment_date: '2041-01-31' } },
  { title: 'Instandhaltungs-Rücklage, zusätzlich zum Dauerauftrag', tool: 'create_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', monthly_rate: 140, current_amount: 0, recommended_monthly: 140 },
      { name: 'Instandhaltungsrücklage Musterhaus', kind: 'maintenance_reserve', house: 'Musterhaus', first: day.today, rate: -140, rate_status: 'active', debit: 'Giro', pot: 'Rücklagen', saved: 0, status: 'active' }],
    input: { real_estate_name: 'Musterhaus', account_name: 'Giro', reserve_account_name: 'Rücklagen', replace_transfer: 'false' } },
  { title: 'nur Pflichtfelder', tool: 'create_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id' },
      { name: 'Weltplan', isin: 'IE00TEST0001', symbol: 'IE00TEST0001', security: 'Weltfonds', amount: -100, every: 1, unit: 'month', first: day.ago3, since: day.ago3, status: 'active' }],
    input: { plan_name: 'Weltplan', depot_name: 'Depot', isin: 'IE00TEST0001', security_name: 'Weltfonds', amount: 100, first_payment_date: '3 days ago' } },
  { title: 'Krypto je Woche mit allen Angaben', tool: 'create_savings_plan', who: PARTNER, want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id' },
      { name: 'Münzplan', symbol: 'MUSTER', security: 'Mustermünze', person: 'kern_lena', amount: -25.5, every: 1, unit: 'week', first: '2041-01-15', since: '2041-01-15', status: 'active', notes: 'Testlauf', asset_class: 'crypto' }],
    input: { plan_name: 'Münzplan', depot_name: 'Krypto', symbol: 'MUSTER', security_name: 'Mustermünze', amount: 25.5, schedule_unit: 'week', schedule_interval: '1', first_payment_date: '2041-01-15', depot_execution_days: 'none', notes: 'Testlauf',
      beneficiary_person: 'ich', asset_class: 'crypto' } },
  { title: 'feste Tage der Bank', tool: 'create_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id' },
      { name: 'Tageplan', isin: 'IE00TEST0002', symbol: 'TAGE', security: 'Tagefonds', amount: -50, every: 1, unit: 'month', days: [2, 9, 16, 23], first: '2041-01-16', since: '2041-01-16', status: 'active' }],
    input: { plan_name: 'Tageplan', depot_name: 'Depot', isin: 'IE00TEST0002', symbol: 'TAGE', security_name: 'Tagefonds', amount: 50, schedule_unit: 'week', schedule_interval: '1', first_payment_date: '2041-01-16', depot_execution_days: '2, 9, 16, 23' } },
  { title: 'Ziel im Depot aus einem Sparplan', tool: 'create_savings_goal', want: () => [{ goal_id: 'id', monthly_rate: 0, target_date: day.years10, current_amount: 0, savings_plan_id: 'id', required_monthly_rate: 1.08, plan_monthly_amount: 100 },
      { name: 'Studium', kind: 'goal', target: 130, by: day.years10, saved: 0, status: 'active' }, { goal: 'Studium' }],
    input: { goal_name: 'Studium', target_amount: 130, target_date: 'in 10 years', savings_plan_name: 'Weltplan', reserve_account_name: 'Depot' } },
  { title: 'nur Pflichtfelder', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', paused_plan_count: 0 }], input: { goal_name: 'Reise' } },
  { title: 'alles neu, die Rate rechnet die Datenbank', tool: 'set_savings_goal', who: PARTNER, want: () => [{ goal_id: 'id', recurring_payment_id: 'id', new_monthly_rate: 1200, paused_plan_count: 0 },
      { name: 'Weltreise', person: 'kern_lena', target: 2400, by: day.in10, priority: 1, first: day.today, rate: -1200, rate_status: 'active', debit: 'Giro', pot: 'Tagesgeld', notes: 'Zu zweit' }, { goal: 'Weltreise' }],
    input: { goal_name: 'Reise', new_name: 'Weltreise', target_amount: 2400, target_date: 'in 10 days', status: 'active', notes: 'Zu zweit', beneficiary_person: 'ich', reserve_account_name: 'Tagesgeld', priority: '1', account_name: 'Giro',
      replace_transfer: 'false' } },
  { title: 'schon gedeckt', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', covered: true, rate_note: 'note', paused_plan_count: 0 }, { target: 1000 }], input: { goal_name: 'Weltreise', target_amount: 1000 } },
  { title: 'Sparplan dazu', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', linked_savings_plan_id: 'id', paused_plan_count: 0 },
      { goal: 'Küche' }],
    input: { goal_name: 'Küche', link_savings_plan_name: 'Tageplan' } },
  { title: 'Sparplan weg', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', linked_savings_plan_id: 'id', paused_plan_count: 0 },
      { goal: null }],
    input: { goal_name: 'Küche', unlink_savings_plan_name: 'Tageplan' } },
  { title: 'Beiträge stoppen', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', paused_cash_rate: true, paused_plan_count: 0 }, { rate_status: 'paused' }], input: { goal_name: 'Weltreise', stop_funders: ' Yes' } },
  { title: 'Notreserve: Monate und Rate', tool: 'set_savings_goal', want: () => [{ goal_id: 'id', recurring_payment_id: 'id', new_monthly_rate: 120, paused_plan_count: 0 },
      { months: 4, rate: -120 }],
    input: { goal_name: 'Notreserve', kind: 'emergency_reserve', target_months: '4', monthly_savings_rate: '120' } },
  { title: 'aus Dollar einzahlen, Ziel erreicht', tool: 'book_savings_goal_transfer', want: () => [{ debit_tx_id: 'id', credit_tx_id: 'id', current_amount: 1300, from_balance: 790, to_balance: 9100, savings_goal_reached: 'note' },
      { saved: 1300 }, { account: 'Dollarkonto', amount: -110, on: day.today }, { account: 'Tagesgeld', amount: 100, on: day.today, goal: 'Weltreise' }],
    input: { savings_goal_name: 'Weltreise', from_account_name: 'Dollarkonto', amount: 110, to_amount: '100', direction: 'deposit' } },
  { title: 'entnehmen', tool: 'book_savings_goal_transfer', who: PARTNER, want: () => [{ debit_tx_id: 'id', credit_tx_id: 'id', current_amount: 400, from_balance: 9000, to_balance: 50100 },
      { saved: 400 }, { account: 'Tagesgeld', amount: -100, on: day.today, goal: 'Küche' }, { account: 'Giro', amount: 100, on: day.today }],
    input: { savings_goal_name: 'küche', amount: 100, direction: 'withdrawal', to_account_name: 'Giro', transaction_date: 'today', purpose: 'Farbe' } },
  { title: 'Summe weit über dem Betrag', tool: 'book_savings_plan_execution', want: () => [{ holding_id: 'id', buy_tx_id: 'id', due_date: day.ago3, total_cost: 121.5, variance: 21.5, settlement_change: -121.5, price_status: 'missing' },
      { saved: 121.5 }, { account: 'Depot', reserve: 121.5, goal: 'Studium' }, { account: 'Giro', amount: -121.5, shares: 2, on: day.ago3 }],
    input: { savings_plan_name: 'Weltplan', shares: 2, price_per_share: 60, order_fee: '1,50' } },
  { title: 'Termin im Depot vorgezogen: Das Ja nimmt das Risiko an', tool: 'set_savings_goal', want: () => [{ depot_risk_recorded: true, depot_risk_reminder_month: 'month', goal_id: 'id', required_monthly_rate: 0.45, paused_plan_count: 0 },
      { by: day.months18 }],
    before: "INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('IE00TEST0001', 100, 'EUR', current_date)",
    input: { goal_name: 'Studium', target_date: 'in 18 months' } },
  { title: 'ins Depot umwidmen, das zu wenig wert ist', tool: 'book_savings_goal_transfer', want: () => [{ current_amount: 400, from_share: 100, to_share: 300, shortfall: 221.5 },
      { account: 'Depot', reserve: 300, goal: 'Küche' }, { account: 'Tagesgeld', reserve: -300, goal: 'Küche' }],
    input: { savings_goal_name: 'Küche', amount: 300, direction: 'reassign', to_account_name: 'Depot' } },
  { title: 'Betrag ab heute', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id', split: true }, { amount: -150, since: day.today }], input: { savings_plan_name: 'Weltplan', new_amount: 150 } },
  { title: 'Betrag ab einem späteren Tag', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id', split: true },
      { amount: -175, since: '2041-03-01' }],
    input: { savings_plan_name: 'Weltplan', new_amount: 175, valid_from: '2041-03-01' } },
  { title: 'Betrag der geplanten Änderung', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id' }, { amount: -180 }], input: { savings_plan_name: 'Weltplan', new_amount: 180 } },
  { title: 'je Quartal', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id', split: true },
      { every: 3, unit: 'month', first: '2041-02-20', since: '2041-02-20' }],
    input: { savings_plan_name: 'Münzplan', schedule_unit: 'month', schedule_interval: '3', valid_from: '2041-02-20' } },
  { title: 'pausieren', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id' }, { status: 'paused' }], input: { savings_plan_name: 'Münzplan', status: 'paused' } },
  { title: 'wieder laufen lassen', tool: 'set_savings_plan', want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id', first_due: '2041-01-15', first_due_amount: 25.5, later_planned: '25.50 (unchanged) from 2041-02-20 (quarterly, on day 20)' },
      { status: 'active' }],
    input: { savings_plan_name: 'Münzplan', status: 'active' } },
  { title: 'Ende, Notiz, Klasse und Person', tool: 'set_savings_plan', who: PARTNER, want: () => [{ savings_plan_id: 'id', recurring_payment_id: 'id', last_execution: '2041-12-23' },
      { person: 'kern_lena', until: '2042-01-02', notes: 'Bis zum Umzug', asset_class: 'welt' }],
    input: { savings_plan_name: 'Tageplan', valid_to: '2042-01-01', notes: 'Bis zum Umzug', asset_class: 'welt', beneficiary_person: 'ich' } },
];
const shape = (r: JsonObject): JsonObject => Object.fromEntries(Object.entries(r).filter(([, v]) => v !== undefined && v !== '' && v !== null && v !== false)
  .map(([k, v]) => [k, k.endsWith('_id') ? 'id' : k === 'depot_risk_reminder_month' && /^\d{4}-\d\d$/.test(String(v)) ? 'month' : k === 'price_status' ? (v as JsonObject).status : ['rate_note', 'savings_goal_reached'].includes(k) ? 'note' : v]));

for (const c of CASES) {
  test(`${c.tool}, ${c.title}: Karte wie in n8n, danach genau diese Werte`, async () => {
    if (c.before) await b.admin.many(c.before);
    const old = await stored();
    const parked = await sameCard(c.title, c.tool, c.input, c.who);
    assert.ok(!Object.values(parked.request.params).includes(''), 'Fehlendes bleibt ungenannt');
    if (c.tool !== 'book_savings_plan_execution') assert.equal(parked.request.params.chat_id, String(c.who ?? OWNER));
    assert.deepEqual(await changes(old), [], 'die Karte allein speichert nichts');
    const { ok, ...result } = await b.commit(parked);
    assert.deepEqual([ok, shape(result), ...await changes(old)], [true, ...c.want()]);
    assert.deepEqual(b.alerts, []);
  });
}

test('create_savings_plan für einen vereinbarten Plan-Eintrag: Nein speichert nichts und gibt ihn frei, Ja erledigt ihn und nennt die Abweichung', async () => {
  const input = { handoff_task_id: String(task), plan_name: 'Planwunsch', depot_name: 'Krypto', symbol: 'WUNSCH', security_name: 'Wunschfonds', amount: 80, first_payment_date: '2041-01-15' };
  const status = async () => (await b.admin.one<{ status: string }>('SELECT status FROM agent.handoff_tasks WHERE id = $1', [task]))!.status;
  const old = await stored();
  await b.cancelled(await sameCard('vereinbarter Plan-Eintrag', 'create_savings_plan', input), 'declined');
  assert.deepEqual([await status(), await changes(old)], ['open', []]);
  const r = await b.commit(await sameCard('vereinbarter Plan-Eintrag', 'create_savings_plan', input));
  assert.deepEqual([r.ok, await status()], [true, 'done']);
  assert.deepEqual((JSON.parse(String(r.handoff_diff)) as JsonObject[]).map((d) => d.field), ['amount']);
});

test('book_savings_plan_execution: zwei Karten für denselben Termin buchen ihn einmal, das zweite Ja nennt den Grund mit Code', async () => {
  // Kurs unter 1: Die Karte zeigt drei zählende Stellen.
  const input = { savings_plan_name: 'Einmalplan', shares: 1000, price_per_share: 0.1234 };
  await b.commit(await b.card('create_savings_plan', { plan_name: 'Einmalplan', depot_name: 'Krypto', symbol: 'EINMAL', security_name: 'Einmalfonds', amount: 100, schedule_unit: 'week', first_payment_date: '1 week ago' }));
  const [first, second] = [await sameCard('Kurs unter 1', 'book_savings_plan_execution', input), await b.card('book_savings_plan_execution', input)];
  assert.equal((await b.commit(first)).ok, true);
  const old = await stored();
  const { ok, code, reason } = await b.commit(second);
  assert.deepEqual([ok, code, await changes(old)], [false, 'occurrence_booked', []]);
  assert.match(String(reason), /already booked/);
  // Auch schon vor der Karte, mit demselben Code.
  const again = { ...input, execution_date: '1 week ago' };
  const want = await b.recorded('book_savings_plan_execution, schon gebucht: No open execution', async () => {
    const node = b.shipped('book_savings_plan_execution', again);
    return { error: await node('No open execution', 'error'), code: await node('No open execution', 'code') };
  });
  assert.deepEqual(await b.result('book_savings_plan_execution', again), { ok: false, ...want });
  assert.equal(want.code, 'occurrence_booked');
});

// Jede Eingabe trägt auch den nächsten Fehler: Gemeldet wird der erste.
const REFUSALS: [tool: string, node: string, input: JsonObject][] = [
  ['create_savings_goal', 'Goal exists', { goal_name: 'Doppelt', account_name: 'Doppelt', reserve_account_name: 'Nirgends' }],
  ['create_savings_goal', 'Account ambiguous', { goal_name: 'Neu', account_name: 'Doppelt', beneficiary_person: 'Niemand', reserve_account_name: 'Nirgends' }],
  ['create_savings_goal', 'Person unresolved', { goal_name: 'Neu', beneficiary_person: 'Niemand', reserve_account_name: 'Nirgends' }],
  ['create_savings_goal', 'Reserve unresolved', { goal_name: 'Neu', target_amount: -1, reserve_account_name: 'Doppelt' }],
  ['set_savings_goal', 'Goal ambiguous', { goal_name: 'Doppelt', beneficiary_person: 'Niemand' }],
  ['set_savings_goal', 'Person unresolved', { goal_name: 'Küche', beneficiary_person: 'Niemand', reserve_account_name: 'Depot' }],
  // Ein Depot ist kein Topf für eine Rate, und von ihm bucht auch nichts ab.
  ['set_savings_goal', 'Reserve unresolved', { goal_name: 'Küche', reserve_account_name: 'Depot', account_name: 'Depot' }],
  ['set_savings_goal', 'Funding unresolved', { goal_name: 'Küche', account_name: 'Depot', target_amount: -1 }],
  ['create_savings_plan', 'Person unresolved', { plan_name: 'Neu', depot_name: 'Nirgends', security_name: 'X', amount: -1, first_payment_date: 'today', beneficiary_person: 'Niemand' }],
  ['set_savings_plan', 'Savings Plan not found', { savings_plan_name: 'Nirgends', beneficiary_person: 'Niemand' }],
  ['set_savings_plan', 'Person unresolved', { savings_plan_name: 'Weltplan', beneficiary_person: 'Niemand', new_amount: -1 }],
  ['book_savings_goal_transfer', 'Goal ambiguous', { savings_goal_name: 'Doppelt', amount: -1, direction: 'seitwärts' }],
];
test('Ablehnungen vor der Karte: wörtlich und in der Reihenfolge des letzten n8n-Ablaufs', async () => {
  for (const [tool, node, input] of REFUSALS) await b.sameRefusal(tool, input, node);
  assert.deepEqual(b.alerts, []);
});
