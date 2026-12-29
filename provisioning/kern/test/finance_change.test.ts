// Buchen und Ändern in den Finanzen: Karte wie im letzten n8n-Ablauf (fixtures/shipped/finance_change.json), danach der gespeicherte Stand.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { FnName, Json, JsonObject, WithCard, WriteToolDef } from '../src/types.ts';
import { renderCard, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_change' });
  const make = (fn: string, p: JsonObject) => b.admin.fn(`finance.fn_create_${fn}` as FnName, p);
  const { account_id: giro } = await make('account', { name: 'Musterkonto', account_type: 'cash', opening_balance: 50000 });
  const { account_id: dollar } = await make('account', { name: 'Dollarkonto', account_type: 'cash', currency: 'USD', opening_balance: 900 });
  await make('account', { name: 'Sparkonto', account_type: 'cash' });
  const { account_id: depot } = await make('account', { name: 'Musterdepot', account_type: 'stocks_depot', settlement_id: dollar });
  await b.admin.many("INSERT INTO finance.depot_holdings (account_id, symbol, name, shares, average_purchase_price, currency) VALUES ($1, 'KERNTEST', 'Musterfonds', 1000, 100, 'EUR')", [depot]);
  await b.admin.many("INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('KERNTEST', 100, 'EUR', current_date)");
  await b.admin.many("INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month, day_count_convention, auto_post, valid_from) VALUES ($1, 1, 3, 'month', -1, '30E/360', false, current_date - 60)", [giro]);
  // Zwei Wochen: Die erste Gutschrift liegt immer gleich weit weg. Ein Monatsende rückte jeden Tag näher, der Sollwert gälte nur am Tag der Aufzeichnung.
  const { account_id: weekly } = await make('account', { name: 'Wochenkonto', account_type: 'cash' });
  await b.admin.many("INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, day_count_convention, auto_post, valid_from) VALUES ($1, 1, 2, 'week', '30E/360', false, current_date - 50)", [weekly]);
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('Reise', 6000, '2035-06-30', 'active'), ('Fahrrad', 700, '2035-06-30', 'active')");
  await b.admin.many("INSERT INTO finance.real_estate (name, status) VALUES ('Garten', 'active')");
  await b.admin.many("INSERT INTO finance.real_estate (name, status, current_value, owner_person_id, living_area_m2, year_built) SELECT n, 'active', 300000, 'kern_lena', 90, 1990 FROM unnest(ARRAY['Ferienhaus', 'Altbau']) n");
  for (const name of ['Baukredit', 'Autokredit', 'Restkredit', 'Altkredit']) {
    await make('loan', { name, lender: 'Musterbank', original_amount: '10000', current_balance: '10000', disbursement_date: 'today', interest_rate: '3', monthly_annuity: '500', schedule_day_of_month: '1', first_payment_date: 'today', debit_account_id: giro });
  }
  await make('loan', { name: 'Neukredit', lender: 'Lindenbank', original_amount: '9000', interest_rate: '2', debit_account_id: giro });
  await b.admin.many("UPDATE finance.loans SET real_estate_id = (SELECT id FROM finance.real_estate WHERE name = 'Ferienhaus') WHERE name = 'Restkredit'");
  // Diese Funktionen rechnen einen Abstand zu heute, der auf der Karte steht: das Alter des Hauses, die Monate bis zum Ziel. Er änderte sich jeden Monat,
  // deshalb steht ihr Heute fest.
  for (const [fn, day] of [['fn_maintenance_reserve_rate(numeric,int)', '2026-06-30'], ['fn_goal_in_derisk_window(int)', '2033-06-20'], ['fn_savings_goal_derisk_status(int)', '2033-06-20'], ['fn_goal_depot_risk_fold(int,jsonb,boolean)', '2033-06-20']]) {
    await b.admin.many(`DO $do$ BEGIN EXECUTE regexp_replace(pg_get_functiondef('finance.${fn}'::regprocedure), 'current_date|core\\.fn_today\\(\\)', 'DATE ''${day}''', 'g'); END $do$`);
  }
  // Zweimal derselbe Name: nicht eindeutig.
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status) SELECT 'Doppelt', 'cash', 'EUR', 'active' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) SELECT 'Doppelt', 10, '2035-06-30', 'active' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.real_estate (name, status) SELECT 'Doppelt', 'active' FROM generate_series(1, 2)");
});
after(async () => { await b?.drop(); });

const one = async (sql: string) => (await b.admin.one<{ r: JsonObject }>(`SELECT to_jsonb(x) AS r FROM (${sql}) x`))?.r;

test('Nicht eindeutig oder unbekannt: dieselbe Absage wie n8n; bei zwei Fehlern der erste', async () => {
  for (const [tool, input, node] of [
    ['book_savings_reservation', { savings_goal_name: 'Doppelt', account_name: 'Nirgendwo', amount: 1 }, 'Goal ambiguous'],
    ['book_savings_reservation', { savings_goal_name: 'Reise', account_name: 'Doppelt', amount: 1 }, 'Account ambiguous'],
    ['settle_loan', { loan_name: 'Nirgendwo', debit_account_name: 'Musterdepot' }, 'Debit ambiguous'],
    ['settle_loan', { loan_name: 'Autokredit' }, 'Debit ambiguous'],
    ['settle_loan', { loan_name: 'Nirgendwo', debit_account_name: 'Musterkonto' }, 'Loan not found'],
    ['settle_loan', { loan_name: 'Nirgendwo', new_loan_name: 'Neukredit' }, 'Loan not found'],
    ['sell_real_estate', { real_estate_name: 'Nirgendwo', proceeds_account_name: 'Doppelt', sale_price: 1 }, 'Proceeds ambiguous'],
    ['sell_real_estate', { real_estate_name: 'Nirgendwo', proceeds_account_name: 'Musterkonto', sale_price: 1 }, 'Property not found'],
    ['set_account_interest', { account_name: 'Doppelt', annual_rate: '-1' }, 'Account ambiguous'],
    ['set_account_interest', { account_name: 'Sparkonto', annual_rate: '2' }, 'Interest rejected'],
    ['set_real_estate', { real_estate_name: 'Doppelt', owner_person: 'Unbekannt' }, 'Real estate ambiguous'],
    ['set_real_estate', { real_estate_name: 'Garten', owner_person: 'Unbekannt', status: 'sold' }, 'Person unresolved'],
  ] as const) await b.sameRefusal(tool, input, node);
});

test('Was erst der Probelauf ablehnt, kommt mit Code und ohne Karte zurück', async () => {
  for (const [tool, input, code, candidates] of [
    ['book_savings_reservation', { savings_goal_name: 'Reise', account_name: 'Dollarkonto', amount: 901 }, 'insufficient_free_balance', 0],
    ['sell_real_estate', { real_estate_name: 'Doppelt', proceeds_account_name: 'Musterkonto', sale_price: 1 }, 'ambiguous', 2],
    ['settle_loan', { loan_name: 'Autokredit', new_loan_name: 'Nirgendwo' }, 'new_loan_missing', 0],
    ['settle_loan', { loan_name: 'Altkredit', new_loan_name: 'Neukredit', settlement_amount: '10100' }, 'fee_separately', 0],
    ['set_real_estate', { real_estate_name: 'Garten', status: 'sold' }, 'use_sell_tool', 0],
  ] as const) {
    const r = await b.result(tool, input);
    assert.deepEqual([r.ok, r.card_sent, r.code, (r.candidates as unknown[]).length], [false, false, code, candidates], tool);
  }
});

// Eingabe nur mit Pflichtfeldern, Eingabe mit allen Feldern, danach der gespeicherte Stand (sql) und die Rückgabe mit der Nummer der neuen Zeile. now = Stand des Ziels nach dem Ja.
const CASES: { tool: string; what?: string; least: JsonObject; full: JsonObject; sql: string; stored: JsonObject; result: (id: Json | undefined, now: Json | undefined) => JsonObject }[] = [
  { tool: 'book_savings_reservation', least: { savings_goal_name: 'Fahrrad', account_name: 'Musterkonto', amount: 100 }, full: { savings_goal_name: 'Fahrrad', account_name: 'Dollarkonto', amount: 200.5 },
    sql: "SELECT e.id, p.current_amount AS now, delta_native, e.currency FROM finance.savings_goal_reserve_entries e JOIN finance.savings_goal_progress p ON p.id = e.savings_goal_id JOIN finance.accounts a ON a.id = e.account_id WHERE a.name = 'Dollarkonto'",
    stored: { delta_native: 200.5, currency: 'USD' }, result: (id, now) => ({ entry_id: id, delta: 200.5, reserved: 200.5, current_amount: now, free_balance: 699.5, depot_risk_recorded: false, depot_risk_reminder_month: '', savings_goal_reached: '' }) },
  { tool: 'settle_loan', least: { loan_name: 'Autokredit', debit_account_name: 'Musterkonto' }, full: { loan_name: 'Baukredit', debit_account_name: 'Musterkonto', settlement_date: 'yesterday', settlement_amount: '10100' },
    sql: "SELECT t.id, amount, l.status, transaction_date = current_date - 1 AS yesterday, b.balance FROM finance.loans l JOIN finance.transactions t ON t.loan_id = l.id AND t.amount < 0 AND t.category = 'settlement' JOIN finance.account_balances b ON b.account_id = l.loan_account_id WHERE l.name = 'Baukredit'",
    stored: { amount: -10100, status: 'paid_off', yesterday: true, balance: 0 }, result: (id) => ({ remaining_debt: 10000, interest: 100, settlement_tx_id: id }) },
  // Ein genanntes Konto zählt dabei nicht, auch kein unbekanntes.
  { tool: 'settle_loan', what: 'Umschuldung', least: { loan_name: 'Altkredit', new_loan_name: 'Neukredit' }, full: { loan_name: 'Altkredit', new_loan_name: 'Neukredit', debit_account_name: 'Nirgendwo', settlement_date: 'yesterday', settlement_amount: '10.000' },
    sql: "SELECT l.id, l.status, n.name AS new_loan, t.legs, t.yesterday, b.balance FROM finance.loans l JOIN finance.loans n ON n.id = l.replaced_by_loan_id JOIN finance.account_balances b ON b.account_id = l.loan_account_id CROSS JOIN LATERAL (SELECT array_agg(amount) AS legs, bool_and(transaction_date = current_date - 1) AS yesterday FROM finance.transactions WHERE loan_id = l.id AND category = 'settlement') t WHERE l.name = 'Altkredit'",
    stored: { status: 'refinanced', new_loan: 'Neukredit', legs: [10000], yesterday: true, balance: 0 }, result: () => ({ remaining_debt: 10000, interest: 0, settlement_tx_id: null }) },
  { tool: 'sell_real_estate', least: { real_estate_name: 'Garten', proceeds_account_name: 'Musterkonto', sale_price: 5000 }, full: { real_estate_name: 'Ferienhaus', proceeds_account_name: 'Musterkonto', sale_date: 'yesterday', sale_price: 320000 },
    sql: "SELECT re.id, re.status, current_value, amount, transaction_date = current_date - 1 AS yesterday FROM finance.real_estate re JOIN finance.transactions t ON t.id = sale_tx_id WHERE name = 'Ferienhaus'",
    stored: { status: 'sold', current_value: 320000, amount: 320000, yesterday: true },
    result: (id) => ({ real_estate_id: id, sale_price: 320000, linked_loan_count: 1, linked_loans: [{ name: 'Restkredit', remaining_debt: 10000 }],
      note: '1 linked loan(s) remain after the sale and were NOT paid off automatically — settle them separately via settle_loan.' }) },
  { tool: 'set_account_interest', least: { account_name: 'Wochenkonto', annual_rate: '2,5' },
    full: { account_name: 'Sparkonto', annual_rate: '1.75', schedule_interval: '1', schedule_unit: 'month', schedule_day_of_month: '15', posting_day_of_month: '5', day_count_convention: 'ACT/360', auto_post: 'true', valid_from: '2035-03-10' },
    sql: "SELECT r.id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month, posting_day_of_month, day_count_convention, auto_post, valid_from FROM finance.account_interest_rates r JOIN finance.accounts a ON a.id = r.account_id WHERE a.name = 'Sparkonto'",
    stored: { annual_rate: 1.75, schedule_interval: 1, schedule_unit: 'month', schedule_day_of_month: 15, posting_day_of_month: 5, day_count_convention: 'ACT/360', auto_post: true, valid_from: '2035-03-10' },
    result: (id) => ({ interest_rate_id: id, closed_previous: false }) },
  { tool: 'set_real_estate', least: { real_estate_name: 'Altbau' },
    full: { real_estate_name: 'Altbau', new_name: 'Stadthaus', current_value: '350000.50', value_updated_at: 'yesterday', owner_person: 'ich', status: 'active', notes: 'Notiz', living_area_m2: '105.5', year_built: '1985' },
    sql: "SELECT id, name, current_value, value_updated_at = current_date - 1 AS yesterday, owner_person_id, status, notes, living_area_m2, year_built FROM finance.real_estate WHERE name = 'Stadthaus'",
    stored: { name: 'Stadthaus', current_value: 350000.5, yesterday: true, owner_person_id: 'kern_erika', status: 'active', notes: 'Notiz', living_area_m2: 105.5, year_built: 1985 }, result: (id) => ({ real_estate_id: id }) },
];

for (const c of CASES) test(`${c.tool}${c.what ? `, ${c.what}` : ''}: Karte wie in n8n; nach dem Ja steht genau das in der Datenbank`, async () => {
  const least = await b.sameCard(c.tool, c.least);

  // n8n schickt leere Angaben als '', der Kern lässt sie weg: Die Funktion macht daraus dasselbe. Nummern neuer Zeilen zählen auch im Probelauf weiter.
  const def = b.tool(c.tool).def as WriteToolDef<any>;
  const { params } = await def.params(c.least, least.ctx) as unknown as WithCard<JsonObject, unknown>;
  const dry = async (p: JsonObject) => {
    const { r } = (await b.admin.one<{ r: JsonObject }>('SELECT core.fn_dry_run($1::regprocedure, $2::jsonb) AS r', [`${def.write.fn}(jsonb)`, JSON.stringify(p)]))!;
    return Object.fromEntries(Object.entries(r).filter(([k]) => !/_id$/.test(k)));
  };
  assert.deepEqual(await dry(params), await dry(Object.fromEntries(Object.entries(params).map(([k, v]) => [k, v ?? '']))));

  const parked = await b.sameCard(c.tool, c.full);
  assert.equal(await one(c.sql), undefined, 'vor dem Ja ist nichts gespeichert');
  const result = await b.commit(parked);
  const { id, now, ...stored } = (await one(c.sql))!;
  assert.deepEqual(stored, c.stored);
  // So sieht es das Modell.
  assert.deepEqual(JSON.parse(JSON.stringify(result)), { ok: true, ...c.result(id, now) });
});

test('book_savings_reservation im Dollar-Depot: Betrag in Euro, Warnung und eigener Knopf auf der Karte; das Ja hält genau das gezeigte Risiko fest', async () => {
  const goal = { savings_goal_name: 'Reise', account_name: 'Musterdepot' };
  const parked = await b.sameCard('book_savings_reservation', { ...goal, amount: 6000 });
  assert.equal(parked.request.summary.lines.find((l) => l.label === 'finance.label.reserved_amount')?.currency, 'EUR');
  assert.equal(parked.request.summary.approve_key, 'finance.hitl.accept_depot_risk');
  const r = await b.commit(parked);
  const accepted = await one("SELECT limit_eur, to_char(target_date - interval '12 months', 'YYYY-MM') AS month FROM finance.savings_goal_risk_decisions");
  assert.deepEqual([r.depot_risk_recorded, r.depot_risk_reminder_month, r.market_value, r.shortfall, accepted?.limit_eur], [true, accepted?.month, 100000, 0, 6000]);
  assert.match(String(r.savings_goal_reached), /^Savings goal "Reise" is now fully covered/);
  assert.ok(await one("SELECT 1 FROM core.notification_state WHERE source = 'finance:told_owner' AND key LIKE 'savings_goal_reached:%' AND state = 'fired'"), 'dem Owner schon gesagt: kein zweites Mal vom Zeitplan');
  // 0 gibt das Geld wieder frei; die Null steht auf der Karte.
  assert.equal((await b.commit(await b.sameCard('book_savings_reservation', { ...goal, amount: 0 }))).delta, -6000);
});

test('settle_loan: Ein Betrag mit Komma zeigt den Zins aus der Datenbank', async () => {
  const { request } = await b.sameCard('settle_loan', { loan_name: 'Autokredit', debit_account_name: 'Musterkonto', settlement_amount: '10100,50' });
  const sum = request.summary.lines.find((l) => l.label === 'finance.label.settlement_sum')!;
  assert.deepEqual([sum.value, sum.params!.interest], ['finance.tpl.settle_with_interest', { kind: 'money', value: 100.5, currency: 'EUR' }]);
  assert.match(renderCard(request.summary, 'finance').parts.join(''), /100,50\s€/);
});

test('set_account_interest: Ein neuer Satz beendet den alten und erbt Rhythmus, Tag und Zinsmethode', async () => {
  const r = await b.commit(await b.card('set_account_interest', { account_name: 'Musterkonto', annual_rate: '2,5' }));
  const rates = await b.admin.many<{ r: JsonObject }>("SELECT to_jsonb(x) AS r FROM (SELECT r.id, annual_rate, schedule_interval AS n, schedule_unit AS unit, schedule_day_of_month AS day, day_count_convention AS conv, valid_from = current_date AS today, valid_to = current_date AS ended FROM finance.account_interest_rates r JOIN finance.accounts a ON a.id = r.account_id WHERE a.name = 'Musterkonto' ORDER BY valid_from) x");
  const kept = { n: 3, unit: 'month', day: -1, conv: '30E/360' };
  assert.deepEqual(rates.map(({ r: { id: _id, ...rate } }) => rate), [{ annual_rate: 1, ...kept, today: false, ended: true }, { annual_rate: 2.5, ...kept, today: true, ended: null }]);
  assert.deepEqual(r, { ok: true, interest_rate_id: rates[1]!.r.id, closed_previous: true });
});

test('set_real_estate: Nur ein neuer Wert, auch 0; das Datum setzt die Datenbank, und die Karte nennt beides', async () => {
  const { today } = (await one("SELECT to_char(current_date, 'YYYY-MM-DD') AS today"))!;
  // Der gelesene Betrag, nicht 7,00.
  for (const [given, shown, stored] of [['7.000', /7\.000,00/, 7000], ['0', /7\.000,00\s€ → 0,00\s€/, 0]] as const) {
    const parked = await b.sameCard('set_real_estate', { real_estate_name: 'Garten', current_value: given });
    assert.match(renderCard(parked.request.summary, 'finance').parts.join(''), shown);
    assert.equal(parked.request.summary.lines.find((l) => l.label === 'finance.label.valuation_date')?.value, today);
    await b.commit(parked);
    assert.deepEqual(await one("SELECT current_value, value_updated_at, owner_person_id FROM finance.real_estate WHERE name = 'Garten'"), { current_value: stored, value_updated_at: today, owner_person_id: null });
  }
  assert.deepEqual(b.alerts, []);
});
