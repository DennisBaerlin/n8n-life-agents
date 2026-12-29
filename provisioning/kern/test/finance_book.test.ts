// Finanz-Werkzeuge, die Geschehenes buchen, und die Altersvorsorge: von der Eingabe bis zur gespeicherten Zeile. Karten und Ablehnungen sind mit dem
// letzten n8n-Ablauf (fixtures/shipped/finance_book.json) verglichen, Beschreibung und Felder in finance_lib.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { JsonObject } from '../src/types.ts';
import { CHILD, OWNER, PARTNER, text } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
let task: number;
// „Topf“ und „Kasse“ halten genau, was für ein Sparziel zurückgelegt ist: Jede Ausgabe unterschreitet es.
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_book' });
  await b.admin.many("INSERT INTO finance.currencies (code) VALUES ('USD') ON CONFLICT DO NOTHING");
  await b.admin.many(`INSERT INTO finance.accounts (name, account_type, currency) VALUES
    ('Giro', 'cash', 'EUR'), ('Dollarkonto', 'cash', 'USD'), ('Doppelt', 'cash', 'EUR'), ('Doppelt', 'p2p', 'EUR'), ('Topf', 'cash', 'EUR'), ('Kasse', 'cash', 'EUR'), ('Zinskonto', 'cash', 'USD'), ('Älteres Zinskonto', 'cash', 'USD')`);
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, settlement_account_id) SELECT d.name, d.type::finance.account_type, 'USD', a.id FROM finance.accounts a, (VALUES ('Depot', 'stocks_depot'), ('Krypto', 'crypto_depot')) d(name, type) WHERE a.name = 'Dollarkonto'");
  await b.admin.many("INSERT INTO finance.depot_holdings (account_id, isin, symbol, name) SELECT id, isin, symbol, symbol FROM finance.accounts JOIN (VALUES ('Depot', 'IE00BK5BQT80', 'WELT'), ('Krypto', NULL, 'MUSTER')) h(name, isin, symbol) USING (name)");
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('Reise', 5000, current_date + 365, 'active')");
  await b.admin.many(`INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
    SELECT a.id, 500, current_date - 5, 'other', g.id FROM finance.accounts a, finance.savings_goals g WHERE a.name IN ('Topf', 'Kasse')`);
  // Das ältere trägt den Zins, den eine Suche ohne Konto zuerst fände. Gutschrift alle zwei Wochen und taggenau: Bei Monaten hingen Tag und
  // Betrag am Kalender, und der Sollwert gälte nur am Tag der Aufzeichnung.
  const interest = "finance.accounts a JOIN (VALUES ('Zinskonto', 12000, 50), ('Älteres Zinskonto', 3000, 55)) z(name, amount, days) USING (name)";
  await b.admin.many(`INSERT INTO finance.transactions (account_id, amount, transaction_date, category) SELECT a.id, z.amount, current_date - z.days, 'other' FROM ${interest}`);
  await b.admin.many(`INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month, day_count_convention, valid_from)
    SELECT a.id, 2.4, 2, 'week', NULL, 'ACT/365', current_date - z.days FROM ${interest}`);
  await b.admin.many("INSERT INTO finance.pension (name, pension_type, status) VALUES ('Alte Vorsorge', 'private', 'active')");
  task = (await b.admin.one<{ id: number }>(`INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, wanted)
    VALUES ('finance', 'finance', 'kern_erika', 's', 'other', 'Vorsorge anlegen', 'working', now() - interval '2 minutes', $1::jsonb) RETURNING id`,
  [JSON.stringify({ tool: 'create_pension', input: { name: 'Muster-Riester', pension_type: 'riester', contribution_amount: 100, schedule_unit: 'month', debit_account_name: 'Giro' } })]))!.id;
});
after(async () => { await b?.drop(); });

const BOOKED = `SELECT a.name AS account, t.amount::float8 AS amount, t.transaction_date::text AS day, t.category::text AS category, t.description, h.symbol
  FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id LEFT JOIN finance.depot_holdings h ON h.id = t.holding_id ORDER BY t.id`;
const PENSIONS = `SELECT p.name, p.pension_type::text AS type, p.owner_person_id AS owner, p.current_value::float8 AS value, p.value_updated_at::text AS value_day, p.provider, p.contract_number, p.notes,
    p.guaranteed_monthly_pension::float8 AS guaranteed, p.retirement_start_date::text AS starts, r.amount::float8 AS contribution, r.schedule_interval AS every, r.schedule_unit::text AS unit,
    r.schedule_day_of_month AS day, r.first_payment_date::text AS first, a.name AS debit
  FROM finance.pension p LEFT JOIN finance.recurring_payments r ON r.id = p.recurring_payment_id LEFT JOIN finance.accounts a ON a.id = r.account_id ORDER BY p.id`;
const rowsOf = (tool: string) => b.admin.many<JsonObject>(tool === 'create_pension' ? PENSIONS : BOOKED);
const row = (account: string, amount: number, day: string, category: string, description: string, symbol: string | null = null): JsonObject => ({ account, amount, day, category, description, symbol });
const NOTHING = { owner: null, value: null, value_day: null, provider: null, contract_number: null, notes: null, guaranteed: null, starts: null, contribution: null, every: null, unit: null, day: null, first: null, debit: null };

interface Case {
  title: string; tool: string; input: JsonObject; who?: number;
  // Eine Kennung steht als 'id'. saved: die neuen Zeilen, today = Tag der Datenbank.
  result: JsonObject; saved(today: string): JsonObject[];
}
// Reihenfolge zählt: Die Stände bauen aufeinander auf.
const CASES: Case[] = [
  { title: 'Einnahme, nur Pflichtfelder', tool: 'book_transaction', input: { account_name: 'Giro', direction: 'inflow', amount: 2500 },
    result: { tx_id: 'id', amount: 2500, account_balance: 2500, reserve_breach: '' }, saved: (today) => [row('Giro', 2500, today, 'other', 'Einnahme')] },
  { title: 'Gebühr in Dollar mit allen Angaben', tool: 'book_transaction', who: PARTNER,
    input: { account_name: 'dollarkonto', direction: 'outflow', amount: 12.5, transaction_date: '2026-06-01', description: 'Kontoführung', category: 'fee', paid_in_cash: 'false' },
    result: { tx_id: 'id', amount: -12.5, account_balance: -12.5, reserve_breach: '' }, saved: () => [row('Dollarkonto', -12.5, '2026-06-01', 'fee', 'Kontoführung')] },
  { title: 'Ausgabe unter die Rücklage', tool: 'book_transaction', input: { account_name: 'Topf', direction: 'outflow', amount: 100 },
    result: { tx_id: 'id', amount: -100, account_balance: 400, reserve_breach: 'note' }, saved: (today) => [row('Topf', -100, today, 'other', 'Ausgabe')] },
  // Den Zielbetrag darf das Modell auch bei gleicher Währung nennen; auf der Karte steht er dann nicht.
  { title: 'Umbuchung in einer Währung, unter die Rücklage', tool: 'book_transfer', input: { from_account_name: 'Kasse', to_account_name: 'Giro', amount: 100, to_amount: '100', purpose: 'Miete' },
    result: { debit_tx_id: 'id', credit_tx_id: 'id', from_balance: 400, to_balance: 2600, fx_rate: null, reserve_breach: 'note' },
    saved: (today) => [row('Kasse', -100, today, 'transfer', 'Transfer -> Giro (Miete)'), row('Giro', 100, today, 'transfer', 'Transfer <- Kasse (Miete)')] },
  { title: 'Umbuchung von Euro nach Dollar', tool: 'book_transfer', who: PARTNER, input: { from_account_name: 'Giro', to_account_name: 'Dollarkonto', amount: 1000, to_amount: '1.100,50', transaction_date: '2026-06-02' },
    result: { debit_tx_id: 'id', credit_tx_id: 'id', from_balance: 1600, to_balance: 1088, fx_rate: 1.1005, reserve_breach: '' },
    saved: () => [row('Giro', -1000, '2026-06-02', 'transfer', 'Transfer -> Dollarkonto'), row('Dollarkonto', 1100.5, '2026-06-02', 'transfer', 'Transfer <- Giro')] },
  { title: 'Dividende nach ISIN, in der Währung des Verrechnungskontos', tool: 'book_dividend', input: { isin: 'IE00BK5BQT80', depot_name: 'Depot', amount: 12, transaction_date: '2026-06-03' },
    result: { transaction_id: 'id', holding_id: 'id', account_balance: 1100 }, saved: () => [row('Dollarkonto', 12, '2026-06-03', 'dividend', 'Dividende ISIN IE00BK5BQT80', 'WELT')] },
  { title: 'Dividende nach Symbol, im Krypto-Depot', tool: 'book_dividend', input: { symbol: 'muster', depot_name: 'Krypto', amount: 3.25 },
    result: { transaction_id: 'id', holding_id: 'id', account_balance: 1103.25 }, saved: (today) => [row('Dollarkonto', 3.25, today, 'dividend', 'Dividende muster', 'MUSTER')] },
  { title: 'Vorsorge ohne Beitrag, nur Pflichtfelder', tool: 'create_pension', input: { name: 'Muster-Rente', pension_type: 'statutory' },
    result: { handoff_diff: '', pension_id: 'id', recurring_payment_id: null }, saved: () => [{ ...NOTHING, name: 'Muster-Rente', type: 'statutory' }] },
  { title: 'Vorsorge mit Beitrag je Quartal und allen Angaben', tool: 'create_pension', who: PARTNER,
    input: { name: 'Muster-Privat', pension_type: 'private', provider: 'Eichenversicherung', contract_number: 'V-1', owner_person: 'ich', current_value: '12.500,50', value_updated_at: '2026-05-31', guaranteed_monthly_pension: '310',
      retirement_start_date: '2052-07-01', contribution_amount: '150,25', schedule_unit: 'month', schedule_interval: '3', debit_account_name: 'Giro', schedule_day_of_month: '-1', first_payment_date: '2035-03-31', notes: 'Tarif Muster' },
    result: { handoff_diff: '', pension_id: 'id', recurring_payment_id: 'id' },
    saved: () => [{ name: 'Muster-Privat', type: 'private', owner: 'kern_lena', value: 12500.5, value_day: '2026-05-31', provider: 'Eichenversicherung', contract_number: 'V-1', notes: 'Tarif Muster', guaranteed: 310, starts: '2052-07-01',
      contribution: -150.25, every: 3, unit: 'month', day: -1, first: '2035-03-31', debit: 'Giro' }] },
];
const shape = (r: JsonObject): JsonObject => Object.fromEntries(Object.entries(r).map(([k, v]) =>
  [k, k.endsWith('_id') && typeof v === 'number' ? 'id' : k === 'reserve_breach' && /^Warning: "/.test(String(v)) ? 'note' : v]));

for (const c of CASES) {
  test(`${c.tool}, ${c.title}: Karte wie in n8n, ohne Ja nichts, mit Ja genau diese Zeilen`, async () => {
    const old = await rowsOf(c.tool);
    const parked = await b.sameCard(c.tool, c.input, c.who);
    assert.ok(!Object.values(parked.request.params).includes(''), 'Fehlendes bleibt ungenannt');
    // Wem die Datenbank eine Warnung schon gezeigt hat und wessen Plan-Eintrag es ist, liest sie am Chat.
    if (c.tool !== 'book_dividend') assert.equal(parked.request.params.chat_id, String(c.who ?? OWNER));
    assert.equal((await b.cancelled(parked, 'declined')).ok, false);
    assert.deepEqual(await rowsOf(c.tool), old);
    const { ok, ...saved } = await b.commit(await b.sameCard(c.tool, c.input, c.who));
    assert.deepEqual([ok, shape(saved)], [true, c.result]);
    const today = (await b.admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d;
    assert.deepEqual((await rowsOf(c.tool)).slice(old.length), c.saved(today));
    if (['book_transaction', 'book_transfer'].includes(c.tool)) {
      const again = await b.sameCard(c.tool, c.input, c.who);
      assert.equal(again.request.summary.lines.at(-1)!.value, 'finance.note.possible_duplicate', 'dieselbe Buchung noch einmal: Die Karte warnt');
    }
    assert.deepEqual(b.alerts, []);
  });
}

test('book_transaction bar bezahlt: ohne Bargeld-Konto geht nur die Frage hinaus; mit einem gilt es statt des genannten Kontos', async () => {
  const input = { account_name: 'Giro', direction: 'outflow', amount: 4.5, description: 'Kaffee', paid_in_cash: 'true' };
  const old = await rowsOf('book_transaction');
  const ctx = await b.context(PARTNER);
  b.sent.length = 0;
  assert.deepEqual(await b.result('book_transaction', input, ctx), { ok: true, booked: false, note: await b.recorded('book_transaction: Return asked', () => b.shipped('book_transaction', input, PARTNER)('Return asked', 'note')) });
  const { text: question } = await b.admin.fn<{ text: string }>('finance.fn_cash_route', { ...input, chat_id: String(PARTNER) });
  assert.match(question, /4,50.*Kaffee/s);
  assert.deepEqual(b.sent, [{ method: 'sendText', chat: String(PARTNER), args: [question,
    { buttons: [[{ text: text('finance.cash.btn_yes'), data: 'cash:yes' }, { text: text('finance.cash.btn_no'), data: 'cash:no' }]] }] }]);
  assert.deepEqual([await rowsOf('book_transaction'), await b.admin.many('SELECT kind FROM agent.run_steps WHERE run_id = $1', [ctx.runId])], [old, []]);
  await b.sameRefusal('book_transaction', input, 'Cash refused', CHILD);

  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Geldbörse', 'wallet', 'EUR')");
  await b.commit(await b.sameCard('book_transaction', input, PARTNER));
  const [booked, ...more] = (await rowsOf('book_transaction')).slice(old.length);
  assert.deepEqual([booked!.account, booked!.amount, more, b.sent.length], ['Geldbörse', -4.5, [], 1]);
});

test('book_interest: die Datenbank schlägt den ältesten offenen Zins vor; ein genannter Betrag ersetzt ihn, eine erledigte Periode kommt nicht wieder', async () => {
  const next = async () => (await b.admin.one<{ day: string; end: string; amount: number }>(`SELECT value_date::text AS day, period_end::text AS end, amount::float8 AS amount
    FROM finance.fn_interest_to_ask(CURRENT_DATE, (SELECT id FROM finance.accounts WHERE name = 'Zinskonto'))`))!;
  const old = await rowsOf('book_interest');
  const seen: JsonObject[] = [];
  for (const actual_amount of [undefined, '23,45']) {
    const due = await next();
    const amount = actual_amount ? 23.45 : due.amount;
    assert.ok(due.amount > 0 && due.amount !== 23.45);
    const input = { account_name: 'Zinskonto', ...(actual_amount && { actual_amount }) };
    await b.cancelled(await b.sameCard('book_interest', input), 'declined');
    assert.deepEqual(await next(), due);
    const parked = await b.sameCard('book_interest', input);
    const shown = (label: string) => Number(parked.request.summary.lines.find((l) => l.label === label)!.value);
    assert.deepEqual([shown('finance.label.suggested_computed'), shown('finance.label.book_amount')], [due.amount, amount]);
    const { account_balance, ...r } = await b.commit(parked);
    assert.deepEqual([shape(r), typeof account_balance], [{ ok: true, transaction_id: 'id', amount }, 'number']);
    seen.push(row('Zinskonto', amount, due.day, 'interest', `Zinsgutschrift ${due.end}`));
  }
  assert.deepEqual((await rowsOf('book_interest')).slice(old.length), seen);
  const first = await b.admin.one<{ name: string }>('SELECT account_name AS name FROM finance.fn_interest_to_ask(CURRENT_DATE)');
  assert.equal(first!.name, 'Älteres Zinskonto', 'die Suche ohne Konto fände das andere');
});

test('create_pension für einen vereinbarten Plan-Eintrag: Nein gibt ihn frei, Ja erledigt ihn und nennt die Abweichung', async () => {
  const input = { handoff_task_id: String(task), name: 'Muster-Riester', pension_type: 'riester', contribution_amount: '80', debit_account_name: 'Giro' };
  const status = async () => (await b.admin.one<{ status: string }>('SELECT status FROM agent.handoff_tasks WHERE id = $1', [task]))!.status;
  await b.cancelled(await b.sameCard('create_pension', input), 'declined');
  assert.equal(await status(), 'open');
  const r = await b.commit(await b.sameCard('create_pension', input));
  assert.deepEqual([r.ok, await status()], [true, 'done']);
  assert.deepEqual((JSON.parse(String(r.handoff_diff)) as JsonObject[]).map((d) => d.field), ['contribution_amount']);
});

// Jede Eingabe trägt auch den nächsten Fehler: Gemeldet wird der erste.
const REFUSALS: [tool: string, node: string, input: JsonObject][] = [
  ['book_transaction', 'Account ambiguous', { account_name: 'Doppelt', direction: 'seitwärts', amount: 1 }],
  ['book_transaction', 'Account ambiguous', { direction: 'inflow', amount: 1 }],
  ['book_transfer', 'From ambiguous', { from_account_name: 'Doppelt', to_account_name: 'Nirgends', amount: 1 }],
  ['book_transfer', 'To ambiguous', { from_account_name: 'Giro', to_account_name: 'Doppelt', amount: -1 }],
  // Ein Geldkonto ist kein Depot.
  ['book_dividend', 'Depot ambiguous', { isin: 'IE00B5BMR087', depot_name: 'Giro', amount: 1 }],
  ['book_dividend', 'Holding missing', { isin: 'IE00B5BMR087', symbol: 'NICHTS', depot_name: 'Depot', amount: -1 }],
  ['book_dividend', 'Holding missing', { depot_name: 'Depot', amount: 1 }],
  ['book_interest', 'Account ambiguous', { account_name: 'Doppelt', actual_amount: '-1' }],
  ['book_interest', 'No open occurrence', { account_name: 'Giro', actual_amount: '-1' }],
  ['create_pension', 'Pension exists', { name: 'Alte Vorsorge', debit_account_name: 'Nirgends' }],
  // Ein Depot zahlt keinen Beitrag.
  ['create_pension', 'Debit ambiguous', { name: 'Neu', debit_account_name: 'Depot', owner_person: 'Niemand' }],
  ['create_pension', 'Person unresolved', { name: 'Neu', pension_type: 'unbekannt', owner_person: 'Niemand' }],
];
test('Ablehnungen vor der Karte: wörtlich und in der Reihenfolge des letzten n8n-Ablaufs; ein künftiger Tag scheitert im Probelauf', async () => {
  for (const [tool, node, input] of REFUSALS) await b.sameRefusal(tool, tool === 'create_pension' ? { pension_type: 'private', ...input } : input, node);
  for (const [tool, input] of [['book_transaction', { account_name: 'Giro', direction: 'inflow' }], ['book_transfer', { from_account_name: 'Giro', to_account_name: 'Topf' }], ['book_dividend', { symbol: 'MUSTER', depot_name: 'Krypto' }]] as const) {
    const r = await b.result(tool, { ...input, amount: 1, transaction_date: 'tomorrow' });
    assert.deepEqual([r.ok, r.card_sent, r.code], [false, false, 'future_date'], tool);
  }
  assert.deepEqual(b.alerts, []);
});
