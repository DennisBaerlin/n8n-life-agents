// Finanz-Werkzeuge, die etwas anlegen: von der Eingabe bis zum gespeicherten Eintrag. Karten und Ablehnungen sind mit dem letzten n8n-Ablauf (fixtures/shipped/finance_create.json) verglichen.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { FnName, JsonObject } from '../src/types.ts';
import { OWNER, PARTNER } from './helpers.ts';
import { renderCard, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let bench: ToolBench;
before(async () => {
  bench = await toolBench('finance', 'finance', { shipped: 'finance_create' });
  await bench.admin.fn('finance.fn_offer_user_value' as FnName, { chat_id: String(OWNER), account_number: 'K 9911', amount: 777, balance_date: '2026-05-31', origin: 'statement' });
  // Das Alter eines Hauses steht auf der Karte und stiege jedes Jahr. Hier rechnet die Datenbank es immer für 2026.
  await bench.admin.many(`DO $do$ BEGIN EXECUTE replace(pg_get_functiondef('finance.fn_maintenance_reserve_rate(numeric,int)'::regprocedure), 'core.fn_today()', 'DATE ''2026-06-30'''); END $do$`);
});
after(async () => { await bench?.drop(); });

// Der gespeicherte Eintrag; Zins, Beitrag oder Rate stehen in einer eigenen Zeile und kommen dazu.
const STORED = {
  account: `SELECT COALESCE(to_jsonb(r), '{}') || jsonb_build_object('fee', fee.amount, 'settlement', s.name) || to_jsonb(a) AS r FROM finance.accounts a
    LEFT JOIN finance.account_interest_rates r ON r.account_id = a.id LEFT JOIN finance.recurring_payments fee ON fee.id = a.fee_recurring_payment_id
    LEFT JOIN finance.accounts s ON s.id = a.settlement_account_id WHERE a.id = $1`,
  insurance: `SELECT COALESCE(to_jsonb(rp), '{}') || jsonb_build_object('debit', d.name) || to_jsonb(i) AS r FROM finance.insurances i
    LEFT JOIN finance.recurring_payments rp ON rp.id = i.recurring_payment_id LEFT JOIN finance.accounts d ON d.id = rp.account_id WHERE i.id = $1`,
  loan: `SELECT COALESCE(to_jsonb(rp), '{}') || jsonb_build_object('debit', d.name, 'payout', p.name, 'property', re.name) || to_jsonb(l) AS r FROM finance.loans l
    LEFT JOIN finance.recurring_payments rp ON rp.id = l.recurring_payment_id LEFT JOIN finance.accounts d ON d.id = l.debit_account_id
    LEFT JOIN finance.accounts p ON p.id = l.disbursement_account_id LEFT JOIN finance.real_estate re ON re.id = l.real_estate_id WHERE l.id = $1`,
  real_estate: 'SELECT to_jsonb(t) AS r FROM finance.real_estate t WHERE id = $1',
};
interface Case {
  // real_estate_id nennt hier den Namen; die Kennung schlägt der Test nach.
  title: string; what: keyof typeof STORED; input: JsonObject; who?: number; task?: string;
  // Antwort ans Modell ohne ok; eine Kennung steht als 'id'.
  result: JsonObject; stored: JsonObject;
  // Name des ähnlichen Eintrags, vor dem die Karte warnt.
  similar?: string;
}
// Vergangenes liegt lange zurück, Künftiges weit voraus: Ein Tag nahe heute hätte morgen einen anderen Sollwert.
const NO_RATE = { recurring_payment_id: null, balance_at_fixed_until: null, balance_at_term_end: null, disbursement_balance: null, monthly_annuity: null, term_end_date: null, installment_count: null };
const LOAN_IDS = { loan_id: 'id', loan_account_id: 'id', debit_account_id: 'id' };
// Reihenfolge zählt: Spätere Einträge nutzen frühere Konten und die Immobilie.
const CASES: Case[] = [
  { title: 'Girokonto mit Zins, Gebühr und Startstand aus der Nachricht', what: 'account', who: PARTNER, task: 'Mein Musterbank Giro hat 1.234,56 Euro, Stand 31.05.2026',
    input: { name: 'Musterbank Giro', account_type: 'cash', bank: 'Musterbank', account_number: 'K 4711', owner_person: 'ich', opening_balance: '1234,56', opening_balance_date: '2026-05-31', emoji: '🏠',
      interest_rate: '1.5', interest_credit_unit: 'month', interest_credit_interval: '3', interest_credit_day_of_month: '-1', interest_valid_from: '2026-06-01',
      fee_amount: '4,90', fee_unit: 'month', fee_day_of_month: '15', fee_first_date: '2035-01-15' },
    result: { account_id: 'id', interest_added: true, balance: 1234.56, label: '🏠 Musterbank Giro' },
    stored: { account_type: 'cash', bank: 'Musterbank', owner_person_id: 'kern_lena', currency: 'EUR', opening_balance_date: '2026-05-31', emoji: '🏠', annual_rate: 1.5, schedule_unit: 'month', schedule_interval: 3, schedule_day_of_month: -1, fee: -4.9 } },
  { title: 'Girokonto, nur Pflichtfelder', what: 'account', input: { name: 'Haushaltskonto', account_type: 'cash' },
    result: { account_id: 'id', interest_added: false, balance: 0, label: '🏦 Haushaltskonto' }, stored: { owner_person_id: null, opening_balance_date: null, bank: null, annual_rate: undefined, fee: null } },
  // Ohne Startdatum beginnen Zins und Gebühr heute. Zwei Wochen liegen immer gleich weit weg, ein Monatsende rückte jeden Tag näher.
  { title: 'Konto mit Zins und Gebühr ab heute', what: 'account', input: { name: 'Wochenkonto', account_type: 'cash', interest_rate: '1', interest_credit_unit: 'week', interest_credit_interval: '2', fee_amount: '1', fee_unit: 'week', fee_interval: '2' },
    result: { account_id: 'id', interest_added: true, balance: 0, label: '🏦 Wochenkonto' }, stored: { annual_rate: 1, schedule_unit: 'week', schedule_interval: 2, fee: -1 } },
  { title: 'Bargeld, leer zum Stichtag', what: 'account', task: 'Meine Geldbörse war am 31.05.2026 leer',
    input: { name: 'Geldbörse', account_type: 'wallet', opening_balance: '0', opening_balance_date: '2026-05-31', currency: 'EUR' },
    result: { account_id: 'id', interest_added: false, balance: 0, label: '👛 Geldbörse' }, stored: { account_type: 'wallet', opening_balance_date: '2026-05-31' } },
  { title: 'Depot erbt die Währung seines Verrechnungskontos', what: 'account', input: { name: 'Musterdepot', account_type: 'stocks_depot', settlement_account_name: 'Haushaltskonto' },
    result: { account_id: 'id', interest_added: false, balance: 0, label: '📈 Musterdepot' }, stored: { settlement: 'Haushaltskonto', currency: 'EUR' } },
  { title: 'P2P-Konto mit Verrechnungskonto, Zins-Buchung im Folgemonat und Startstand aus einem Auszug in diesem Chat', what: 'account', task: 'Ja, leg es bitte an',
    input: { name: 'Muster-P2P', account_type: 'p2p', account_number: 'K 9911', settlement_account_name: 'Haushaltskonto', opening_balance: '777', interest_rate: '3', interest_credit_unit: 'month', interest_credit_day_of_month: '-1', interest_posting_day_of_month: '5', interest_valid_from: '2026-06-01' },
    result: { account_id: 'id', interest_added: true, balance: 777, label: '🤝 Muster-P2P' }, stored: { settlement: 'Haushaltskonto', posting_day_of_month: 5, opening_balance_date: '2026-05-31' } },
  { title: 'Festgeld', what: 'account', input: { name: 'Muster-Festgeld', account_type: 'fixed_deposit', interest_rate: '2.75', interest_credit_unit: 'year', interest_valid_from: '2026-06-01',
    fixed_deposit_maturity_date: '2035-06-01', fixed_deposit_auto_renew: 'false', interest_auto_post: 'true', interest_day_count_convention: 'ACT/360' },
    result: { account_id: 'id', interest_added: true, balance: 0, label: '🔒 Muster-Festgeld' },
    stored: { fixed_deposit_maturity_date: '2035-06-01', fixed_deposit_auto_renew: false, annual_rate: 2.75, auto_post: true, day_count_convention: 'ACT/360', valid_from: '2026-06-01' } },

  { title: 'Immobilie mit Eckdaten', what: 'real_estate', who: PARTNER,
    input: { name: 'Wohnung Beispielstadt', current_value: '350.000', value_updated_at: 'yesterday', owner_person: 'Lena', status: 'active', notes: 'vermietet', living_area_m2: '105', year_built: '1994' },
    result: { real_estate_id: 'id', name: 'Wohnung Beispielstadt' }, stored: { current_value: 350000, owner_person_id: 'kern_lena', status: 'active', notes: 'vermietet', living_area_m2: 105, year_built: 1994 } },
  { title: 'Immobilie, nur Pflichtfelder', what: 'real_estate', input: { name: 'Garten' },
    result: { real_estate_id: 'id', name: 'Garten' }, stored: { current_value: null, value_updated_at: null, owner_person_id: null, status: 'active' } },

  { title: 'Versicherung mit Beitrag je Halbjahr und Nachlass-Angaben', what: 'insurance', who: PARTNER,
    input: { name: 'Muster-Leben', insurance_company: 'Musterversicherung', policy_number: 'P-1', policyholder_person: 'ich', premium_amount: '600,25', schedule_interval: 6, schedule_unit: 'month', valid_from: '2026-06-01',
      first_payment_date: '2035-01-15', debit_account_name: 'Haushaltskonto', notes: 'Tarif Muster', insurance_type: 'life', beneficiary: 'Kim', coverage_amount: '100000', claim_deadline_hours: '48' },
    result: { insurance_id: 'id', recurring_payment_id: 'id', monthly_equivalent: 100.04, annual_premium: 1200.5, premium_missing: false },
    stored: { insurance_company: 'Musterversicherung', policy_number: 'P-1', policyholder_person_id: 'kern_lena', valid_from: '2026-06-01', valid_from_defaulted: false, insurance_type: 'life', beneficiary: 'Kim', coverage_amount: 100000,
      claim_deadline_hours: 48, notes: 'Tarif Muster', debit: 'Haushaltskonto', amount: -600.25, schedule_interval: 6, schedule_unit: 'month', first_payment_date: '2035-01-15' } },
  { title: 'Versicherung mit Jahresbeitrag: ohne Rhythmus jährlich', what: 'insurance', similar: 'Muster-Leben', input: { name: 'Muster-Haftpflicht', insurance_company: 'Musterversicherung', annual_premium: '1.200,50', first_payment_date: '2035-02-01', debit_account_name: 'Haushaltskonto' },
    result: { insurance_id: 'id', recurring_payment_id: 'id', monthly_equivalent: 100.04, annual_premium: 1200.5, premium_missing: false },
    stored: { amount: -1200.5, schedule_unit: 'year', schedule_interval: 1, valid_from: '2035-02-01', valid_from_defaulted: true } },
  { title: 'Versicherung ohne Beitrag, nur Pflichtfelder', what: 'insurance', input: { name: 'Muster-Rechtsschutz' },
    result: { insurance_id: 'id', recurring_payment_id: null, monthly_equivalent: null, annual_premium: null, premium_missing: true }, stored: { recurring_payment_id: null, coverage_amount: null, policyholder_person_id: null } },

  { title: 'Laufender Kredit für die Immobilie', what: 'loan', who: PARTNER,
    input: { name: 'Baufi Musterbank', lender: 'Musterbank', borrower_person: 'ich', original_amount: '200000', current_balance: '150000', disbursement_date: '2020-03-01', interest_rate: 2, interest_rate_fixed_until: '2039-01-15',
      term_end_date: '2045-01-15', monthly_annuity: '900', schedule_day_of_month: '-1', first_payment_date: '2035-01-31', debit_account_name: 'Haushaltskonto', real_estate_id: 'Wohnung Beispielstadt', notes: 'Schlussrate offen' },
    result: { ...LOAN_IDS, recurring_payment_id: 'id', balance_at_fixed_until: 117546.17, balance_at_term_end: 63732.2, remaining_debt: 150000, disbursement_balance: null, monthly_annuity: 900, term_end_date: '2045-01-15', installment_count: null },
    stored: { lender: 'Musterbank', borrower_person_id: 'kern_lena', original_amount: 200000, interest_rate: 2, interest_rate_fixed_until: '2039-01-15', status: 'active', debit: 'Haushaltskonto', payout: null,
      property: 'Wohnung Beispielstadt', amount: -900, schedule_day_of_month: -1, notes: 'Schlussrate offen' } },
  { title: 'Neuer Kredit, auf das eigene Konto ausgezahlt', what: 'loan',
    input: { name: 'Autokredit', lender: 'Musterbank', original_amount: '12000', disbursement_date: '2026-06-01', interest_rate: 4.5, monthly_annuity: '350', first_payment_date: '2035-01-15',
      disbursement_account_name: 'Haushaltskonto', debit_account_name: 'Musterbank Giro' },
    result: { ...LOAN_IDS, recurring_payment_id: 'id', balance_at_fixed_until: null, balance_at_term_end: null, remaining_debt: 12000, disbursement_balance: 12000, monthly_annuity: 350, term_end_date: null, installment_count: null },
    stored: { borrower_person_id: null, debit: 'Musterbank Giro', payout: 'Haushaltskonto', disbursement_date: '2026-06-01', amount: -350 } },
  { title: 'Ratenkauf: Rate und Laufzeitende rechnet die Datenbank', what: 'loan',
    input: { name: 'Küche', lender: 'Musterhaus', original_amount: '1200', interest_rate: 0, installment_count: '12', first_payment_date: '2035-01-15', debit_account_name: 'Haushaltskonto' },
    result: { ...LOAN_IDS, ...NO_RATE, recurring_payment_id: 'id', balance_at_term_end: 0, remaining_debt: 1200, monthly_annuity: 100, term_end_date: '2035-12-15', installment_count: 12 },
    stored: { term_end_date: '2035-12-15', amount: -100 } },
  { title: 'Kredit ohne Rate, nur Pflichtfelder und Betrag', what: 'loan', similar: 'Autokredit', input: { name: 'Zweitwagen', lender: 'Musterbank', original_amount: '12000', interest_rate: 0, debit_account_name: 'Haushaltskonto' },
    result: { ...LOAN_IDS, ...NO_RATE, remaining_debt: 12000 }, stored: { status: 'paused', recurring_payment_id: null } },
];

const withoutIds = (r: JsonObject): JsonObject => Object.fromEntries(Object.entries(r).map(([k, v]) => [k, k.endsWith('_id') && typeof v === 'number' ? 'id' : v]));
const dryRun = async (tool: string, params: JsonObject): Promise<JsonObject> =>
  withoutIds((await bench.admin.one<{ r: JsonObject }>('SELECT core.fn_dry_run($1::regprocedure, $2::jsonb) AS r', [`finance.fn_${tool}(jsonb)`, JSON.stringify(params)]))!.r);

for (const c of CASES) {
  test(`${c.title}: Karte wie in n8n, Leeres wie Fehlendes, gespeichert wie eingegeben`, async () => {
    const tool = `create_${c.what}`;
    const input = { ...c.input };
    if (input.real_estate_id) input.real_estate_id = (await bench.admin.one<{ id: string }>('SELECT id::text FROM finance.real_estate WHERE name = $1', [input.real_estate_id]))!.id;
    const parked = await bench.sameCard(tool, input, await bench.context(c.who ?? OWNER, { task: c.task ?? 'x' }));
    if (c.similar) assert.match(renderCard(parked.request.summary, 'finance').parts.join('\n'), new RegExp(`„${c.similar}“ gibt es schon`));
    const { params } = parked.request;
    const blank = Object.fromEntries([...Object.keys(bench.tool(tool).def.fields), ...Object.keys(params)].map((k) => [k, params[k] ?? '']));
    assert.deepEqual(await dryRun(tool, params), await dryRun(tool, blank));
    const { ok, ...saved } = await bench.commit(parked);
    assert.equal(ok, true);
    assert.deepEqual(withoutIds(saved), c.result);
    const { r } = (await bench.admin.one<{ r: JsonObject }>(STORED[c.what], [saved[`${c.what}_id`]]))!;
    assert.deepEqual(Object.fromEntries(Object.keys(c.stored).map((k) => [k, r[k]])), c.stored);
    assert.deepEqual(bench.alerts, []);
  });
}

// Jede Eingabe trägt auch den nächsten Fehler: Gemeldet wird der erste.
const REFUSALS: [tool: string, node: string, input: JsonObject][] = [
  ['create_account', 'Type not allowed', { account_type: 'loan', settlement_account_name: 'Nirgends' }],
  ['create_account', 'Type not allowed', { account_type: 'crypto_depot', opening_balance: 'viel' }],
  ['create_account', 'Depot needs settlement', { account_type: 'crypto_depot', opening_balance: '0', owner_person: 'Niemand' }],
  ['create_account', 'Settlement ambiguous', { account_type: 'stocks_depot', settlement_account_name: 'Nirgends', owner_person: 'Niemand' }],
  ['create_account', 'Person unresolved', { name: 'Haushaltskonto', account_type: 'cash', owner_person: 'Niemand' }],
  ['create_insurance', 'Insurance exists', { name: 'Muster-Leben', debit_account_name: 'Nirgends' }],
  ['create_insurance', 'Debit ambiguous', { debit_account_name: 'Nirgends', premium_amount: '10' }],
  ['create_insurance', 'Invalid values', { premium_amount: '10', policyholder_person: 'Niemand' }],
  ['create_insurance', 'Person unresolved', { premium_amount: '10', schedule_unit: 'month', policyholder_person: 'Niemand' }],
  ['create_loan', 'Loan exists', { name: 'Autokredit', debit_account_name: 'Nirgends' }],
  // Ein Depot zahlt keine Rate.
  ['create_loan', 'Debit ambiguous', { debit_account_name: 'Musterdepot', disbursement_account_name: 'Nirgends' }],
  ['create_loan', 'Disbursement ambiguous', { debit_account_name: 'Haushaltskonto', disbursement_account_name: 'Musterdepot', borrower_person: 'Niemand' }],
  ['create_loan', 'Person unresolved', { debit_account_name: 'Haushaltskonto', borrower_person: 'Niemand' }],
  ['create_real_estate', 'Real estate exists', { name: 'Garten', owner_person: 'Niemand' }],
  ['create_real_estate', 'Person unresolved', { status: 'unbekannt', owner_person: 'Niemand' }],
];
test('Ablehnungen vor der Karte: wörtlich und in der Reihenfolge des letzten n8n-Ablaufs', async () => {
  for (const [tool, node, input] of REFUSALS) await bench.sameRefusal(tool, { name: 'Neu', lender: 'Musterbank', interest_rate: 1, ...input }, node);
});

test('create_account: ein Startstand, den die Nachricht nicht nennt, kommt nicht auf eine Karte', async () => {
  const r = await bench.result('create_account', { name: 'Neu', account_type: 'cash', opening_balance: '500' }, await bench.context(OWNER, { task: 'Leg bitte das Konto Neu an' }));
  assert.deepEqual([r.ok, r.card_sent, r.code], [false, false, 'balance_not_stated']);
});

test('create_insurance: die Versicherungssumme steht so auf der Karte, wie die Datenbank sie liest', async () => {
  const { request } = await bench.sameCard('create_insurance', { name: 'Muster-Unfall', coverage_amount: '100.000' });
  assert.equal(request.params.coverage_amount, 100000);
  assert.match(renderCard(request.summary, 'finance').parts.join('\n'), /100\.000,00/);
});
