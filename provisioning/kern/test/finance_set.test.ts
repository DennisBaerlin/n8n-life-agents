// Konto, Versicherung, Kredit und Altersvorsorge ändern, eine Kreditrate buchen, die Zeichen eines Kontos zur Auswahl senden: Karten und
// Ablehnungen wie im letzten n8n-Ablauf (fixtures/shipped/finance_set.json), danach der gespeicherte Stand. Beschreibung und Felder prüft
// finance_lib.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { CardLine, FnName, JsonObject } from '../src/types.ts';
import { CHILD, OWNER, PARTNER } from './helpers.ts';
import { builtNodes, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
let task: number;
let expense: number;
// Fest und fern: Vom nächsten Monatsersten ist heute jeden Tag anders weit weg, ein Sollwert hält aber nur einen festen Abstand oder einen festen Tag.
const first = ['2035-02-01', '2035-03-01', '2035-04-01'] as const;
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_set' });
  const make = async (fn: string, p: JsonObject) => {
    const r = await b.admin.fn<JsonObject>(`finance.fn_create_${fn}` as FnName, p);
    assert.equal(r.ok, true, JSON.stringify(r));
    return r;
  };
  const { account_id: giro } = await make('account', { name: 'Musterkonto', account_type: 'cash', opening_balance: 50000 });
  await make('account', { name: 'Haushaltskonto', account_type: 'cash' });
  await make('account', { name: 'Dollarkonto', account_type: 'cash', currency: 'USD' });
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, fixed_deposit_maturity_date) VALUES ('Festgeld', 'fixed_deposit', 'EUR', current_date + 90)");
  await make('account', { name: 'Musterdepot', account_type: 'stocks_depot', settlement_id: giro });
  for (const name of ['Haftpflicht', 'Hausrat']) await make('insurance', { name, premium_amount: '30', schedule_unit: 'month', first_payment_date: first[0], debit_account_id: giro });
  await make('insurance', { name: 'Rechtsschutz' });
  const loan = { lender: 'Musterbank', interest_rate: '3', debit_account_id: giro };
  await make('loan', { ...loan, name: 'Autokredit', current_balance: '10000', monthly_annuity: '500', first_payment_date: first[0] });
  await make('loan', { ...loan, name: 'Baukredit', original_amount: '20000', disbursement_date: 'today', monthly_annuity: '600', first_payment_date: 'today' });
  await make('loan', { ...loan, name: 'Privatkredit', original_amount: '3000', disbursement_date: 'today' });
  await make('pension', { name: 'Muster-Riester', pension_type: 'riester', contribution_amount: '100', first_payment_date: first[0], debit_account_id: giro });
  await make('pension', { name: 'Muster-Rente', pension_type: 'private', current_value: '800' });
  task = (await b.admin.one<{ id: number }>(`INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, wanted)
    VALUES ('finance', 'finance', 'kern_erika', 's', 'other', 'Beitrag erhöhen', 'working', now() - interval '2 minutes', $1::jsonb) RETURNING id`,
  [JSON.stringify({ tool: 'set_pension', input: { pension_name: 'Muster-Riester', contribution_amount: 150 } })]))!.id;
  expense = (await b.admin.one<{ id: number }>(`WITH s AS (INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
      SELECT id, current_date - 40, current_date - 10, 900, 600, 'EUR', 5, 0, -300, 0 FROM finance.accounts WHERE name = 'Haushaltskonto' RETURNING id)
    INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff) SELECT id, current_date - 20, 'Möbelhaus', -300, true FROM s RETURNING id`))!.id;
  // Zweimal derselbe Name: nicht eindeutig.
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency) SELECT 'Doppelt', 'cash', 'EUR' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.insurances (name, valid_from, status) SELECT 'Doppelt', current_date, 'active' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.pension (name, pension_type, status) SELECT 'Doppelt', 'private', 'active' FROM generate_series(1, 2)");
  await b.admin.many("INSERT INTO finance.loans (name, interest_rate, status, loan_account_id) SELECT 'Doppelt', 1, 'paused', id FROM finance.accounts WHERE name = 'Doppelt'");
});
after(async () => { await b?.drop(); });

const ACCOUNT = `SELECT a.name, a.bank, a.account_number AS number, a.owner_person_id AS owner, s.name AS settles, a.notes, a.fixed_deposit_maturity_date = current_date + 14 AS matures, a.fixed_deposit_auto_renew AS renews,
    a.ownership, a.has_transmortal_poa AS poa, a.min_balance, a.everyday_monthly AS everyday, a.emoji FROM finance.accounts a LEFT JOIN finance.accounts s ON s.id = a.settlement_account_id WHERE a.id = $1`;
// Die letzte Änderung der Zahlungs-Kette, geplant oder schon gültig.
const RATE = `LEFT JOIN LATERAL (SELECT r.amount, r.schedule_interval AS every, r.schedule_unit AS unit, r.schedule_day_of_month AS day, r.status AS runs FROM finance.recurring_payments r
    WHERE r.id IN (SELECT finance.fn_recurring_lineage(x.recurring_payment_id)) ORDER BY r.valid_from DESC, r.id DESC LIMIT 1) r ON true WHERE x.id = $1`;
const STORED: Record<string, { id: string; sql: string }> = {
  set_account: { id: 'account_id', sql: ACCOUNT },
  set_insurance: { id: 'insurance_id', sql: `SELECT x.name, x.insurance_company AS company, x.policy_number AS number, x.policyholder_person_id AS owner, x.insurance_type AS type, x.beneficiary, x.coverage_amount AS coverage,
    x.claim_deadline_hours AS hours, x.status, x.notes, r.* FROM finance.insurances x ${RATE}` },
  set_loan: { id: 'loan_id', sql: `SELECT x.name, x.lender, x.borrower_person_id AS owner, x.interest_rate AS rate, x.interest_rate_fixed_until AS fixed, x.term_end_date AS term, x.original_amount AS original,
    x.disbursement_date AS paid_out, x.status, x.notes, r.* FROM finance.loans x ${RATE}` },
  set_pension: { id: 'pension_id', sql: `SELECT x.name, x.provider, x.contract_number AS number, x.owner_person_id AS owner, x.current_value AS value, x.value_updated_at = current_date AS today, x.guaranteed_monthly_pension AS guaranteed,
    x.retirement_start_date AS starts, x.status, x.notes, r.* FROM finance.pension x ${RATE}` },
};
const stored = async (tool: string, id: unknown) => (await b.admin.one<{ r: JsonObject }>(`SELECT to_jsonb(q) AS r FROM (${STORED[tool]!.sql}) q`, [id]))!.r;
const line = (lines: readonly CardLine[], label: string) => lines.find((l) => l.label === label);

// saved: was der Stand danach mindestens zeigt; card: Zeilen, auf die es ankommt, false = steht nicht auf der Karte; tells: was das Modell erfährt;
// also: Angaben dazu, nur für eine zweite Karte.
interface Case { title: string; tool: string; input: () => JsonObject; who?: number; saved: JsonObject; card?: Record<string, Partial<CardLine> | false>; tells?: () => JsonObject; also?: () => JsonObject }
// Reihenfolge zählt: Die Stände bauen aufeinander auf.
const CASES: Case[] = [
  { title: 'Stammdaten, Puffer und Alltagsgeld je Woche', tool: 'set_account', who: PARTNER,
    input: () => ({ account_name: 'Haushaltskonto', new_name: 'Hauskonto', bank: 'Lindenbank', account_number: 'K-4711', owner_person: 'ich', notes: 'Notiz', ownership: 'joint_or', has_transmortal_poa: 'yes', min_balance: '1.200,50', everyday_amount: '70', everyday_unit: 'week', emoji: '🐷' }),
    saved: { name: 'Hauskonto', bank: 'Lindenbank', number: 'K-4711', owner: 'kern_lena', notes: 'Notiz', ownership: 'joint_or', poa: true, min_balance: 1200.5, emoji: '🐷' }, tells: () => ({ label: '🐷 Hauskonto', expense_kind: '', everyday_per_month: '304.38', everyday_source: 'account' }) },
  { title: 'zurück auf die Vorgaben', tool: 'set_account', input: () => ({ account_name: 'Hauskonto', remove_account_number: 'true', min_balance_default: 'yes', everyday_default: '1', emoji_default: 'on' }),
    saved: { name: 'Hauskonto', number: null, min_balance: null, everyday: null, emoji: null } },
  { title: 'Puffer und Alltagsgeld 0, Nein zur Vollmacht', tool: 'set_account', input: () => ({ account_name: 'Hauskonto', min_balance: '0', everyday_amount: '0', has_transmortal_poa: 'false' }), saved: { min_balance: 0, everyday: 0, poa: false } },
  { title: 'Verrechnungskonto', tool: 'set_account', input: () => ({ account_name: 'Musterdepot', settlement_account: 'Hauskonto' }), saved: { settles: 'Hauskonto' } },
  { title: 'Festgeld', tool: 'set_account', input: () => ({ account_name: 'Festgeld', fixed_deposit_maturity_date: 'in 2 weeks', fixed_deposit_auto_renew: 'true' }), saved: { matures: true, renews: true } },
  { title: 'Wechselkurs von Hand', tool: 'set_account', input: () => ({ account_name: 'Dollarkonto', fx_rate: '1,25', fx_rate_unit: 'units_per_eur', fx_rate_date: 'yesterday' }), saved: { name: 'Dollarkonto' } },

  { title: 'neuer Beitrag und alle Angaben', tool: 'set_insurance', who: PARTNER,
    input: () => ({ insurance_name: 'Haftpflicht', new_name: 'Privathaftpflicht', insurance_company: 'Eichenversicherung', policy_number: 'P-1', policyholder_person: 'ich', premium_amount: '95,50', schedule_unit: 'month', schedule_interval: '3',
      schedule_day_of_month: '15', effective_from: first[1], notes: 'Notiz', insurance_type: 'liability', beneficiary: 'Lena Muster', coverage_amount: '5.000.000', claim_deadline_hours: '48' }),
    saved: { name: 'Privathaftpflicht', company: 'Eichenversicherung', number: 'P-1', owner: 'kern_lena', type: 'liability', beneficiary: 'Lena Muster', coverage: 5000000, hours: 48, notes: 'Notiz', amount: -95.5, every: 3, unit: 'month', day: 15 },
    card: { 'finance.label.rate_per_debit': { value: 'finance.tpl.change' }, 'finance.label.payment_mode': {} } },
  { title: 'Korrektur des geplanten Beitrags, als Jahresbeitrag', tool: 'set_insurance', input: () => ({ insurance_name: 'Privathaftpflicht', annual_premium: '400' }), saved: { amount: -100, every: 3 },
    card: { 'finance.label.rate_per_debit': { value: 'finance.tpl.change_planned' }, 'finance.label.payment_mode': {} } },
  { title: 'erster Beitrag', tool: 'set_insurance', input: () => ({ insurance_name: 'Rechtsschutz', premium_amount: '20', schedule_unit: 'month', effective_from: first[0], debit_account_name: 'Musterkonto' }), saved: { amount: -20, every: 1 } },
  { title: 'nur ein neuer Abbuchungstag', tool: 'set_insurance', input: () => ({ insurance_name: 'Rechtsschutz', schedule_day_of_month: '-1' }), saved: { amount: -20, day: -1 }, card: { 'finance.label.effective_from': { kind: 'date' }, 'finance.label.rate_per_debit': false } },
  { title: 'gekündigt', tool: 'set_insurance', input: () => ({ insurance_name: 'Hausrat', status: 'cancelled', valid_to: 'today' }), saved: { status: 'cancelled' } },
  // Mit neuem Beitrag ab der nächsten Zahlung nennt schon „Gilt ab“ den Tag der nächsten Zahlung.
  { title: 'wieder aufgenommen', tool: 'set_insurance', input: () => ({ insurance_name: 'Hausrat', status: 'active' }), also: () => ({ premium_amount: '33', effective_from: first[0] }), saved: { status: 'active', runs: 'active' }, card: { 'finance.label.next_payment': { value: 'finance.tpl.amount_on_date' } } },

  { title: 'neue Rate, neuer Zins und alle Angaben', tool: 'set_loan', who: PARTNER,
    input: () => ({ loan_name: 'Autokredit', new_name: 'Wagenkredit', lender: 'Lindenbank', borrower_person: 'ich', interest_rate: '2,5', interest_rate_fixed_until: '2040-06-30', term_end_date: '2041-06-30', monthly_annuity: '450,50', schedule_day_of_month: '15',
      original_amount: '15.000', disbursement_date: '2024-01-15', notes: 'Notiz' }),
    saved: { name: 'Wagenkredit', lender: 'Lindenbank', owner: 'kern_lena', rate: 2.5, fixed: '2040-06-30', term: '2041-06-30', original: 15000, paid_out: '2024-01-15', notes: 'Notiz', amount: -450.5, day: 15 } },
  { title: 'geplante Rate', tool: 'set_loan', input: () => ({ loan_name: 'Wagenkredit', monthly_annuity: '600', effective_from: first[2] }), saved: { amount: -600 }, card: { 'finance.label.monthly_instalment': { value: 'finance.tpl.change' } } },
  { title: 'Korrektur der geplanten Rate', tool: 'set_loan', input: () => ({ loan_name: 'Wagenkredit', monthly_annuity: '650' }), saved: { amount: -650 }, card: { 'finance.label.monthly_instalment': { value: 'finance.tpl.change_planned' } } },
  { title: 'ohne Zins', tool: 'set_loan', input: () => ({ loan_name: 'Privatkredit', interest_rate: '0' }), saved: { rate: 0 }, card: { 'finance.label.interest_rate': {} } },
  { title: 'erste Rate', tool: 'set_loan', input: () => ({ loan_name: 'Privatkredit', monthly_annuity: '50', effective_from: first[0] }), saved: { amount: -50 } },
  { title: 'pausiert', tool: 'set_loan', input: () => ({ loan_name: 'Privatkredit', status: 'paused' }), saved: { status: 'paused', runs: 'paused' } },
  { title: 'wieder aufgenommen, mit neuem Abbuchungstag', tool: 'set_loan', input: () => ({ loan_name: 'Privatkredit', status: 'active', schedule_day_of_month: '20' }), also: () => ({ schedule_day_of_month: '', monthly_annuity: '60' }), saved: { status: 'active', runs: 'active', day: 20 }, card: { 'finance.label.next_payment': {} } },

  { title: 'neuer Beitrag und alle Angaben', tool: 'set_pension',
    input: () => ({ pension_name: 'Muster-Riester', new_name: 'Riester neu', provider: 'Eichenversicherung', contract_number: 'V-1', owner_person: 'ich', current_value: '12.500,50', value_updated_at: 'yesterday', guaranteed_monthly_pension: '310',
      retirement_start_date: '2052-07-01', notes: 'Notiz', contribution_amount: '360', schedule_interval: '3', schedule_unit: 'month', effective_from: first[1] }),
    saved: { name: 'Riester neu', provider: 'Eichenversicherung', number: 'V-1', owner: 'kern_erika', value: 12500.5, today: false, guaranteed: 310, starts: '2052-07-01', notes: 'Notiz', amount: -360, every: 3, unit: 'month' },
    card: { 'finance.label.rate_per_debit': { value: 'finance.tpl.change' }, 'finance.label.monthly_equivalent': {} } },
  { title: 'erster Beitrag, Wert 0 ohne Datum', tool: 'set_pension', input: () => ({ pension_name: 'Muster-Rente', current_value: '0', contribution_amount: '50', effective_from: first[0], debit_account_name: 'Musterkonto' }),
    saved: { value: 0, today: true, amount: -50, every: 1 }, card: { 'finance.label.rate_per_debit': { kind: 'money' }, 'finance.label.monthly_equivalent': false, 'finance.label.value': {}, 'finance.label.valuation_date': {} } },
  { title: 'beitragsfrei', tool: 'set_pension', input: () => ({ pension_name: 'Muster-Rente', status: 'paused' }), saved: { status: 'paused', runs: 'paused' } },
  { title: 'wieder aufgenommen', tool: 'set_pension', input: () => ({ pension_name: 'Muster-Rente', status: 'active' }), saved: { status: 'active', runs: 'active' }, card: { 'finance.label.next_payment': {} } },
];
// Das Modell erfährt dieselben Angaben wie aus dem letzten n8n-Ablauf.
const answered = (tool: string) => b.recorded(`${tool}: Felder der Antwort`, () => nodeOf(builtNodes('finance', b.tool(tool).workflow), 'Return').parameters.assignments!.assignments.map((a) => a.name).sort());

test('Nein speichert nichts und gibt den Plan-Eintrag frei, Ja erledigt ihn und nennt die Abweichung; eine Ablehnung nach dem Ja kommt mit Grund zurück', async () => {
  const status = async () => (await b.admin.one<{ status: string }>('SELECT status FROM agent.handoff_tasks WHERE id = $1', [task]))!.status;
  const input = { handoff_task_id: String(task), pension_name: 'Muster-Riester', contribution_amount: '120' };
  const parked = await b.sameCard('set_pension', input);
  const old = await stored('set_pension', parked.request.params.pension_id);
  assert.equal((await b.cancelled(parked, 'declined')).ok, false);
  assert.deepEqual([await status(), await stored('set_pension', parked.request.params.pension_id)], ['open', old]);
  const saved = await b.commit(await b.sameCard('set_pension', input));
  assert.deepEqual([saved.ok, await status()], [true, 'done']);
  assert.deepEqual((JSON.parse(String(saved.handoff_diff)) as JsonObject[]).map((d) => d.field), ['contribution_amount']);

  const late = await b.sameCard('set_account', { account_name: 'Haushaltskonto', account_number: 'K-1' });
  await b.admin.many("UPDATE finance.accounts SET account_number = 'K-1' WHERE name = 'Musterkonto'");
  const r = await b.commit(late);
  assert.deepEqual([r.ok, Object.keys(r)], [false, ['ok', 'reason']]);
  assert.match(String(r.reason), /already belongs to the account/);
  assert.deepEqual(b.alerts, []);
});

for (const c of CASES) {
  test(`${c.tool}, ${c.title}: Karte wie in n8n, danach steht genau das in der Datenbank`, async () => {
    const parked = await b.sameCard(c.tool, c.input(), c.who);
    for (const [label, want] of Object.entries(c.card ?? {})) {
      const shown = line(parked.request.summary.lines, label);
      if (want === false) assert.equal(shown, undefined, label);
      else assert.partialDeepStrictEqual(shown, want, label);
    }
    if (c.also) await b.sameCard(c.tool, { ...c.input(), ...c.also() }, c.who);
    const r = await b.commit(parked);
    assert.equal(r.ok, true, JSON.stringify(r));
    assert.deepEqual(Object.keys(r).sort(), await answered(c.tool));
    assert.partialDeepStrictEqual(await stored(c.tool, r[STORED[c.tool]!.id]), c.saved);
    assert.partialDeepStrictEqual(r, c.tells?.() ?? {});
    assert.deepEqual(b.alerts, []);
  });
}

test('set_account für eine Ausgabe aus dem Auszug: eigene Überschrift, alle Zeilen aus der Datenbank, am Konto ändert sich nichts', async () => {
  const before = await b.admin.many('SELECT * FROM finance.accounts ORDER BY id');
  const parked = await b.sameCard('set_account', { account_name: 'Hauskonto', expense_id: String(expense), expense_kind: 'everyday' });
  assert.equal(parked.request.summary.title, 'finance.hitl.set_expense');
  assert.equal(parked.request.summary.lines[0]!.value, 'Möbelhaus');
  assert.partialDeepStrictEqual(await b.commit(parked), { ok: true, label: '🏦 Hauskonto', expense_kind: 'everyday' });
  assert.deepEqual(await b.admin.one('SELECT is_oneoff FROM finance.statement_expenses WHERE id = $1', [expense]), { is_oneoff: false });
  assert.deepEqual(await b.admin.many('SELECT * FROM finance.accounts ORDER BY id'), before);
});

test('book_loan_payment: ohne Betrag die fällige Rate, mit Betrag und Tilgung eine Sondertilgung; gebucht wird, was die Karte zeigt', async () => {
  const booked = (r: JsonObject) => b.admin.many<{ amount: number; category: string; today: boolean }>('SELECT amount::float8 AS amount, category::text AS category, transaction_date = current_date AS today FROM finance.transactions WHERE id = ANY($1) ORDER BY id',
    [[r.loan_payment_tx_id, r.principal_tx_id]]);
  for (const [input, amount, principal, given] of [[{}, 600, null, true], [{ payment_amount: '1.000,50', payment_date: 'today', principal_amount: '1000,50' }, 1000.5, 1000.5, false]] as const) {
    const parked = await b.sameCard('book_loan_payment', { loan_name: 'Baukredit', ...input });
    const rate = line(parked.request.summary.lines, 'finance.label.rate_total')!;
    assert.deepEqual([rate.value, rate.currency, rate.is_default === true, parked.request.params.payment_amount], [amount, 'EUR', given, amount]);
    const r = await b.commit(parked);
    assert.deepEqual(Object.keys(r).sort(), await answered('book_loan_payment'));
    assert.equal(line(parked.request.summary.lines, 'finance.label.principal_part')!.value, r.principal_amount);
    if (principal) assert.equal(r.principal_amount, principal);
    assert.deepEqual(await booked(r), [{ amount: -amount, category: 'loan_payment', today: true }, { amount: r.principal_amount, category: 'principal', today: true }]);
  }
});

test('send_account_emoji_picker: Der Owner bekommt Knöpfe, zwei je Reihe und „weitere“ darunter; ein Mitglied nur die Liste im Grund; gespeichert wird nichts', async () => {
  const input = { account_name: 'Hauskonto' };
  const ctx = await b.context(OWNER);
  b.sent.length = 0;
  const picked = await b.result('send_account_emoji_picker', input, ctx);
  assert.deepEqual(picked, { ok: true, sent: true, note: await b.recorded('send_account_emoji_picker: Hinweis', () => b.shipped('send_account_emoji_picker', input)('Return', 'note')) });
  const { r: { card } } = (await b.admin.one<{ r: { card: { text: string; options: JsonObject[]; more: JsonObject } } }>(
    "SELECT finance.fn_account_emoji_picker($1, id) AS r FROM finance.accounts WHERE name = 'Hauskonto'", [String(OWNER)]))!;
  const [o1, o2, o3, o4, o5, o6] = card.options;
  assert.deepEqual(b.sent, [{ method: 'sendText', chat: String(OWNER), args: [card.text, { buttons: [[o1, o2], [o3, o4], [o5, o6], [card.more]] }] }]);
  assert.deepEqual(await b.admin.many('SELECT kind FROM agent.run_steps WHERE run_id = $1', [ctx.runId]), []);
  await b.sameRefusal('send_account_emoji_picker', input, 'Picker refused', CHILD);
  assert.equal(b.sent.length, 1);
});

// Jede Eingabe trägt, wo es geht, auch den nächsten Fehler: Gemeldet wird der erste.
const REFUSALS: [tool: string, node: string, input: JsonObject][] = [
  ['set_account', 'Account ambiguous', { account_name: 'Doppelt', owner_person: 'Niemand' }],
  ['set_account', 'Person unresolved', { account_name: 'Hauskonto', owner_person: 'Niemand', settlement_account: 'Doppelt' }],
  ['set_account', 'Settlement unresolved', { account_name: 'Hauskonto', settlement_account: 'Doppelt', min_balance: '-1' }],
  ['send_account_emoji_picker', 'Account ambiguous', { account_name: 'Doppelt' }],
  ['set_insurance', 'Insurance ambiguous', { insurance_name: 'Doppelt', status: 'kaputt' }],
  ['set_insurance', 'Invalid values', { insurance_name: 'Hausrat', status: 'kaputt', policyholder_person: 'Niemand' }],
  ['set_insurance', 'Invalid values', { insurance_name: 'Hausrat', insurance_type: 'kaputt', policyholder_person: 'Niemand' }],
  ['set_insurance', 'Person unresolved', { insurance_name: 'Hausrat', policyholder_person: 'Niemand', debit_account_name: 'Doppelt' }],
  ['set_insurance', 'Debit ambiguous', { insurance_name: 'Hausrat', debit_account_name: 'Doppelt', premium_amount: '-1' }],
  ['set_loan', 'Loan ambiguous', { loan_name: 'Doppelt', borrower_person: 'Niemand' }],
  ['set_loan', 'Person unresolved', { loan_name: 'Wagenkredit', borrower_person: 'Niemand', interest_rate: '-1' }],
  ['set_pension', 'Pension ambiguous', { pension_name: 'Doppelt', owner_person: 'Niemand' }],
  ['set_pension', 'Person unresolved', { pension_name: 'Muster-Rente', owner_person: 'Niemand', debit_account_name: 'Doppelt' }],
  ['set_pension', 'Debit ambiguous', { pension_name: 'Muster-Rente', debit_account_name: 'Doppelt', contribution_amount: '0' }],
  ['book_loan_payment', 'Loan ambiguous', { loan_name: 'Doppelt', payment_amount: '-1' }],
  ['book_loan_payment', 'Payment not possible', { loan_name: 'Baukredit', payment_amount: '90000' }],
];
test('Ablehnungen vor der Karte: wörtlich und in der Reihenfolge des letzten n8n-Ablaufs; was erst der Probelauf ablehnt, trägt seinen Code', async () => {
  for (const [tool, node, input] of REFUSALS) await b.sameRefusal(tool, input, node);
  for (const [tool, input, code] of [
    ['set_account', { account_name: 'Hauskonto', emoji: '🦖' }, 'invalid_emoji'],
    ['set_insurance', { insurance_name: 'Hausrat', valid_to: 'irgendwann' }, 'invalid_date'],
    ['set_loan', { loan_name: 'Wagenkredit', interest_rate: '2', effective_from: 'tomorrow', monthly_annuity: '700' }, 'interest_alone'],
    ['set_pension', { pension_name: 'Muster-Rente', value_updated_at: 'irgendwann' }, 'invalid_date'],
    ['book_loan_payment', { loan_name: 'Baukredit', payment_amount: '100', payment_date: 'tomorrow' }, 'future_date'],
  ] as const) {
    const r = await b.result(tool, input);
    assert.deepEqual([r.ok, r.card_sent, r.code], [false, false, code], tool);
  }
  assert.deepEqual(b.alerts, []);
});
