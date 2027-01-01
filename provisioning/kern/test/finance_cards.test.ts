// Fertiger Text der Finanz-Karten zu erfundenen Probeläufen: Lagen, die ein Bestand in der Datenbank nur mühsam herstellt. Dass die Karten dem
// letzten n8n-Ablauf gleichen, prüfen die übrigen finance_*.test.ts; dass die Funktionen diese Felder liefern, tests/db/finance.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { sayBooked, statementCancel, statementCard, statementResult } from '../../../packages/finance/kern/lib/statement_gate.ts';
import type { CardSummary, JsonObject, ReadContext } from '../src/types.ts';
import { objectPicture } from '../src/card_picture.ts';
import { makeRenderer } from '../src/card_text.ts';
import { text } from './helpers.ts';
import { renderCard } from './tool_bench.ts';

// Angaben und Karten-Zusatz (extra) hat jedes Werkzeug eigen; hier zählt nur der Text.
interface CardTool { params(input: JsonObject, ctx: ReadContext): Promise<unknown>; card(params: JsonObject, preview: JsonObject, extra: unknown): CardSummary | null; cancel?: { adjustAskMore?: string } }
const load = async (tool: string): Promise<CardTool> => ((await import(`../../../packages/finance/kern/tools/${tool}.ts`)) as { default: unknown }).default as CardTool;
async function summaryOf(tool: string, params: JsonObject, preview: JsonObject = {}, extra: unknown = {}): Promise<CardSummary> {
  const dry: JsonObject = { ok: true, effective: {}, card_lines: [], ...preview };
  return (await load(tool)).card({ ...params, ...(dry.effective as JsonObject) }, dry, extra) ?? assert.fail(`${tool}: keine Karte`);
}
const card = async (tool: string, params: JsonObject, preview?: JsonObject, extra?: unknown): Promise<string> => renderCard(await summaryOf(tool, params, preview, extra), 'finance').parts.join('\n');

const day = (value: string) => ({ kind: 'date', value });
const money = (value: number) => ({ kind: 'money', value, currency: 'EUR' });
const note = (key: string, params: JsonObject): JsonObject => ({ kind: 'note', value: `finance.note.${key}`, params });
const from = (key: string, date: string, amount: number) => note(key, { date: day(date), amount: money(amount) });
const list = (...days: string[]) => ({ kind: 'list', value: days.map(day) });
const insurance = (cur: JsonObject = {}, more: JsonObject = {}) => ({ insurance: 'Probe', cur: { status: 'active', ...cur }, ...more });
const pension = (cur: JsonObject = {}) => ({ pension: 'Probe', cur });
const loan = (cur: JsonObject = {}) => ({ loan: 'Probe', cur });

// ---- Dauerauftrag löschen -----------------------------------------------------------------------------------------
const deleted = (preview: JsonObject, now: JsonObject = {}) => card('delete_recurring_payment', { recurring_payment_name: 'Streaming' }, preview, { amount: '-55.00', currency: 'EUR', rp_status: 'active', tx_count: 0, owned: false, ...now });
const planned = { action: 'planned_change_deleted', planned_from: '2027-05-01', remaining_amount: 50, currency: 'EUR', status: 'active', last_valid_day: null };

test('delete_recurring_payment: nur die geplante Änderung, mit Betrag, Pause und Ende', async () => {
  const c = await deleted(planned);
  assert.match(c, /Geplant: [^\n]*55/);
  assert.match(c, /Nur die geplante Änderung ab [^\n]*2027[^\n]* wird gelöscht\. Betrag ohne diese Änderung: [^\n]*50/);
  assert.doesNotMatch(c, /Neuer Betrag|Tag im Monat|endgültig gelöscht|weiter pausiert|Die Zahlung läuft bis|gebuchte Zahlungen/);
  const p = await deleted({ ...planned, status: 'paused', last_valid_day: '2027-08-31' }, { rp_status: 'paused' });
  assert.match(p, /Die Zahlung ist weiter pausiert\./);
  assert.match(p, /Die Zahlung läuft bis [^\n]*2027/);
});

test('delete_recurring_payment: der Tag, der ohne die Änderung wieder gilt; der Status ist der der Zahlung, die bleibt', async () => {
  assert.match(await deleted({ ...planned, remaining_day: 5 }), /Ohne diese Änderung bleibt der Zahltag der 5\. des Monats\./);
  assert.match(await deleted({ ...planned, remaining_day: -1 }), /Ohne diese Änderung bleibt der Zahltag: letzter Tag des Monats\./);
  assert.doesNotMatch(await deleted({ ...planned, remaining_day: null }), /Zahltag|Tag im Monat/);
  const c = await deleted({ ...planned, status: 'paused' }, { rp_status: 'active' });
  assert.match(c, /Pausiert/);
  assert.match(c, /Die Zahlung ist weiter pausiert\./);
  assert.doesNotMatch(c, /Aktiv/);
});

test('delete_recurring_payment ohne geplante Änderung: endgültig gelöscht', async () => {
  const c = await deleted({ action: 'deleted', recurring_payment_id: 7 });
  assert.match(c, /Der Dauerauftrag wird endgültig gelöscht\./);
  assert.doesNotMatch(c, /geplante Änderung/);
});

// ---- Dauerauftrag ändern ------------------------------------------------------------------------------------------
const changed = (params: JsonObject, preview: JsonObject) => card('set_recurring_payment', params, preview, { payment_name: 'Streaming', asked_from: params.valid_from, currency: 'EUR', account_label: 'Girokonto' });
const resumed = (status_before: string) => ({ status_before, status_after: 'active', resumed: true });

test('set_recurring_payment, wieder aufgenommen: Status, nächste Zahlung, Termine aus der Pause und entfallene Änderungen', async () => {
  const back = (before: string, ...card_lines: JsonObject[]) => changed({ status: 'active' }, { ...resumed(before), first_due: '2027-01-05', card_lines });
  const c = await back('paused', note('recurring_skipped', { n: -2, dates: list('2026-11-05', '2026-12-05') }));
  assert.match(c, /Pausiert → Aktiv/);
  assert.match(c, /Nächste Zahlung: [^\n]*2027/);
  assert.match(c, /Diese Zahlungen fallen wegen der Pause aus: [^\n]*2026, [^\n]*2026\./);
  const m = await back('ended', note('recurring_skipped_more', { n: 2, dates: list('2026-08-05', '2026-09-05', '2026-10-05') }), from('recurring_change_dropped', '2027-05-01', 50));
  assert.match(m, /Beendet → Aktiv/);
  assert.match(m, /2026 und 2 weitere\./);
  assert.match(m, /Die geplante Änderung ab [^\n]*2027 entfällt\. Es gilt 50,00[^\n]*€\./);
  const z = await back('ended', note('recurring_changes_dropped', { dates: list('2027-05-01', '2027-07-01'), amount: money(50) }));
  assert.match(z, /Die geplanten Änderungen ab [^\n]*2027, [^\n]*2027 entfallen\. Es gilt 50,00[^\n]*€\./);
});

test('set_recurring_payment, neuer Betrag: der alte gilt bis dahin, beim Wiederaufnehmen gilt keiner', async () => {
  const dated = { effective: { valid_from: '2027-02-01' }, first_due: '2027-02-05' };
  const later = await changed({ amount: 60, valid_from: '2027-02-01' }, dated);
  assert.match(later, /60,00[^\n]*\(ab [^\n]*2027, bis dahin gilt der alte Betrag\)/);
  assert.match(await changed({ amount: 60 }, { first_due: '2027-01-05' }), /60,00[^\n]*\(ab heute, davor gilt der alte Betrag\)/);
  const back = [await changed({ amount: 60, status: 'active', valid_from: '2027-02-01' }, { ...dated, ...resumed('paused') }),
    // Ohne Datum gilt er ab der nächsten Zahlung.
    await changed({ amount: 60, status: 'active' }, { first_due: '2027-01-05', ...resumed('paused') })];
  for (const c of back) {
    assert.match(c, /60,00[^\n]*\(ab [^\n]*2027\)/);
    assert.doesNotMatch(c, /alte Betrag/);
  }
  for (const c of [later, ...back]) assert.doesNotMatch(c, /Zeile|Stichtag/);
});

test('set_recurring_payment: unveränderter Status ohne Zeile; mit neuem Tag ein Datum, nicht zwei', async () => {
  const c = await changed({ status: 'active', name: 'Musik' }, { status_before: 'paused', status_after: 'paused' });
  assert.match(c, /Musik/);
  assert.doesNotMatch(c, /Aktiv|Pausiert|Nächste Zahlung/);
  const d = await changed({ status: 'active', schedule_day_of_month: '12' }, { ...resumed('ended'), first_due: '2027-02-12' });
  assert.match(d, /Nächste Zahlung/);
  assert.doesNotMatch(d, /Gilt ab/);
});

// ---- Versicherung, Kredit, Vorsorge ändern ------------------------------------------------------------------------
test('Geplante Änderung zurückgenommen: der geplante Betrag als bisheriger und der Wegfall', async () => {
  const lines = { effective_from: '2027-03-01', previous_planned: true, card_lines: [from('recurring_change_dropped', '2027-03-01', 20)] };
  const cards = {
    insurance: await card('set_insurance', { premium_amount: '20' }, { previous_premium_amount: 25, premium_amount: 20, previous_annual_premium: 300, annual_premium: 240, ...lines }, insurance()),
    loan: await card('set_loan', { monthly_annuity: '20' }, { previous_amount: 25, ...lines }, loan({ monthly_annuity: 20 })),
    pension: await card('set_pension', { contribution_amount: '20' }, { previous_contribution_amount: 25, contribution_amount: 20, monthly_contribution: 20, first_due: '2027-03-01', ...lines }, pension()),
  };
  for (const [what, text] of Object.entries(cards)) {
    assert.match(text, /25,00\s€ \(geplant\) → 20,00\s€/, what);
    assert.match(text, /Gilt ab: 01\.03\.2027/, what);
    assert.match(text, /Die geplante Änderung ab 01\.03\.2027 entfällt\. Es gilt 20,00\s€\./, what);
  }
  assert.match(cards.insurance, /300,00\s€ \(geplant\) → 240,00\s€/);
  assert.match(await card('set_loan', { monthly_annuity: '25' }, { previous_amount: 20, effective_from: '2027-03-01' }, loan({ monthly_annuity: 20 })), /20,00\s€ → 25,00\s€/);
});

test('Zwei geplante Änderungen: die Karte nennt, was danach kommt und was davor bleibt', async () => {
  const next = await card('set_loan', { monthly_annuity: '24' }, { previous_amount: 28, effective_from: '2027-02-01', card_lines: [from('recurring_planned_next', '2027-05-01', 35)] }, loan({ monthly_annuity: 20 }));
  assert.match(next, /28,00\s€ → 24,00\s€/);
  assert.match(next, /Ab 01\.05\.2027 gilt wie geplant 35,00\s€\./);
  const lines = { effective_from: '2027-05-01', previous_planned: true, card_lines: [from('recurring_planned_next', '2027-02-01', 28)] };
  for (const text of [
    await card('set_loan', { monthly_annuity: '35' }, { previous_amount: 28, ...lines }, loan({ monthly_annuity: 20 })),
    await card('set_insurance', { premium_amount: '35' }, { previous_premium_amount: 28, premium_amount: 35, ...lines }, insurance()),
    await card('set_pension', { contribution_amount: '35' }, { previous_contribution_amount: 28, contribution_amount: 35, first_due: '2027-05-01', ...lines }, pension()),
  ]) {
    assert.match(text, /28,00\s€ \(geplant\) → 35,00\s€/);
    assert.match(text, /Gilt ab: 01\.05\.2027/);
    assert.match(text, /Ab 01\.02\.2027 gilt wie geplant 28,00\s€\./);
  }
});

test('set_insurance, wieder aktiv: nächste Zahlung nur an einem anderen Tag als „Gilt ab“; entfallenes Ende, geplanter Beitrag', async () => {
  const back = (effective_from: string, first_due_amount = 20) => card('set_insurance', { status: 'active', premium_amount: '22' },
    { previous_premium_amount: 20, premium_amount: 22, effective_from, first_due: '2027-02-01', first_due_amount }, insurance({ status: 'cancelled' }));
  assert.match(await back('2027-05-01'), /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.doesNotMatch(await back('2027-02-01'), /Nächste Zahlung/);
  // Gilt ab heute, abgebucht wird erst später.
  assert.match(await back('2027-01-20', 22), /Nächste Zahlung: 22,00\s€ am 01\.02\.2027/);
  const text = await card('set_insurance', { status: 'active' }, { first_due: '2027-02-01', first_due_amount: 20, card_lines: [note('insurance_end_lifted', { date: day('2027-05-31') }), from('recurring_planned_next', '2027-09-01', 25)] }, insurance({ status: 'cancelled' }));
  assert.match(text, /Gekündigt → Aktiv/);
  assert.match(text, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.match(text, /Das eingetragene Vertragsende am 31\.05\.2027 entfällt\. Der Beitrag läuft weiter\./);
  assert.match(text, /Ab 01\.09\.2027 gilt wie geplant 25,00\s€\./);
  assert.doesNotMatch(text, /Beitrag je Abbuchung|Jahresbeitrag/);
});

test('set_pension, wieder aktiv: nächste Zahlung zum alten Beitrag, entfallene Änderung, Beginn des neuen Beitrags', async () => {
  const text = await card('set_pension', { status: 'active' }, { first_due: '2027-02-01', next_due: '2027-02-01', next_due_amount: 20, card_lines: [from('recurring_change_dropped', '2027-05-01', 20)] }, pension({ status: 'paused' }));
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.match(text, /Die geplante Änderung ab 01\.05\.2027 entfällt\. Es gilt 20,00\s€\./);
  assert.doesNotMatch(text, /Gilt ab|Beitrag je Abbuchung/);
  const later = await card('set_pension', { status: 'active', contribution_amount: '22' },
    { previous_contribution_amount: 20, contribution_amount: 22, monthly_contribution: 22, first_due: '2027-05-01', next_due: '2027-02-01', next_due_amount: 20 }, pension({ status: 'paused' }));
  assert.match(later, /20,00\s€ → 22,00\s€/);
  assert.match(later, /Gilt ab: 01\.05\.2027/);
  assert.match(later, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
});

test('set_loan, wieder aktiv: ausgefallene Raten und nächste Rate, auch bei neuer Rate ab einem späteren Tag', async () => {
  const card_lines = [note('recurring_skipped', { n: -1, dates: list('2026-11-01', '2026-12-01') })];
  const text = await card('set_loan', { status: 'active' }, { next_due: '2027-01-01', next_due_amount: 500, card_lines }, loan({ status: 'paused' }));
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Zahlung: 500,00\s€ am 01\.01\.2027/);
  assert.match(text, /Diese Zahlungen fallen wegen der Pause aus: 01\.11\.2026/);
  const later = (effective_from: string, next_due_amount: number) => card('set_loan', { status: 'active', monthly_annuity: '600' },
    { previous_amount: 500, effective_from, next_due: '2027-01-01', next_due_amount, card_lines }, loan({ status: 'paused', monthly_annuity: 500 }));
  assert.match(await later('2027-04-01', 500), /Nächste Zahlung: 500,00\s€ am 01\.01\.2027/);
  assert.doesNotMatch(await later('2027-01-01', 600), /Nächste Zahlung/);
});

test('Rhythmus auf der Karte kommt aus dem Probelauf, nicht aus der Eingabe', async () => {
  const monthly = { schedule_interval: 1, schedule_unit: 'month' };
  const quarterly = { schedule_interval: 3, schedule_unit: 'month' };
  const cards = async (named: JsonObject, preview: JsonObject, cur: JsonObject) => [
    await card('set_insurance', { premium_amount: '20', ...named }, { previous_premium_amount: 60, premium_amount: 20, ...preview }, insurance(cur)),
    await card('set_pension', { contribution_amount: '20', ...named }, { previous_contribution_amount: 60, contribution_amount: 20, ...preview }, pension(cur))];
  // Läuft alle 3 Monate, genannt nur „monatlich“.
  for (const text of await cards({ schedule_unit: 'month' }, monthly, quarterly)) { assert.match(text, /monatlich/i); assert.doesNotMatch(text, /vierteljährlich/i); }
  // Nichts genannt, die korrigierte geplante Änderung läuft alle 3 Monate.
  for (const text of await cards({}, quarterly, monthly)) assert.match(text, /viertelj|quartal/i);
  for (const text of await cards({}, monthly, monthly)) assert.doesNotMatch(text, /monatlich/i);
});

// Fehlt Gespeichertes auf der Karte, sieht eine Korrektur nach „Anpassen“ aus wie dieselbe Karte.
test('Abbuchungstag der Versicherung und Kreditgeber stehen auf der Karte', async () => {
  const debit = (schedule_day_of_month?: string) => card('set_insurance', { ...(schedule_day_of_month && { schedule_day_of_month }) }, { effective_from: '2027-03-01' }, insurance());
  assert.match(await debit('15'), /Abbuchungstag.*15\./);
  assert.match(await debit('20'), /Abbuchungstag.*20\./);
  assert.match(await debit('-1'), /Abbuchungstag.*letzter/i);
  assert.doesNotMatch(await debit(), /Abbuchungstag/);
  assert.match(await card('set_loan', { lender: 'Ahornbank' }, {}, loan({ status: 'active' })), /Kreditgeber.*Ahornbank/);
  assert.doesNotMatch(await card('set_loan', {}, {}, loan({ status: 'active' })), /Kreditgeber/);
});

// Kürzer als die Grenze des Bild-Malers, sonst kommt die Karte als Text; abgehakt wird erst mit dem Buchen.
test('Kontoauszug, Zahlung an einem anderen Tag: nennt beide Tage, verspricht das Abhaken erst fürs Buchen und passt mit langem Namen aufs Bild', () => {
  const key = 'finance.note.statement_other_day';
  const name = 'Turnverein Musterstadt Abteilung Turnen'.padEnd(40, '1');
  for (const [lang, locale, later, done] of [['de', 'de-DE', /hake .* ab, sobald du buchst/, /abgehakt/], ['en', 'en-GB', /will tick off .* once you book/, /ticked off/], ['ko', 'ko-KR', /기록하면 .*표시할게요/, /표시했어요/]] as const) {
    const r = makeRenderer({ lang, locale, t: { [key]: text(key, lang) } }, {});
    const params = { name, paid: day('2027-02-01'), due: day('2027-02-13') };
    const said = r.fill(key, params);
    for (const part of [name, r.val(params.paid), r.val(params.due)]) assert.ok(said.includes(part), `${lang} ohne ${part}: ${said}`);
    assert.match(said, later); assert.doesNotMatch(said, done);
    const picture = objectPicture({ lines: [{ kind: 'text', label_fallback: 'Konto', value: 'Probe' }, { kind: 'note', value: key, params }] } as unknown as CardSummary, r, { theme: 'light', maxImages: 1 });
    assert.ok('candidates' in picture, `${lang}: ${said.length} Zeichen, ${JSON.stringify(picture)}`);
  }
});

// ---- Beträge als Text ---------------------------------------------------------------------------------------------
// Die Schreibweise der Eingabe liest nur die Datenbank (test_money_input_contract.sql); die Karte zeigt deren Zahl.
test('Karte je Werkzeug: „200.000“ steht als 200.000,00 da, nie als 200,00', async () => {
  const plan = { ok: true, symbol: 'IUSQ', due_date: '2027-01-04', plan_amount: 5, currency: 'EUR' };
  const eur = { label: 'Giro', currency: 'EUR' };
  const legs = { from: eur, to: eur };
  const cases: [tool: string, field: string, extra?: unknown, preview?: JsonObject][] = [
    ['book_dividend', 'amount', { security: 'IUSQ', depot: 'Depot', currency: 'EUR' }],
    ['book_interest', 'amount', { account: 'Giro', currency: 'EUR', computed: 5 }, { amount: 200000 }],
    ['book_recurring_occurrence', 'amount', { name: 'Probe', account_label: 'Giro', plan_amount: -200000, currency: 'EUR' }],
    ['book_savings_goal_transfer', 'amount', 'Rad', { effective: { amount: 200000, from_currency: 'EUR' } }],
    ['book_savings_plan_execution', 'order_fee', plan],
    ['book_savings_plan_execution', 'price_per_share', plan],
    ['book_savings_reservation', 'amount', { goal: 'Rad', account: 'Giro', currency: 'EUR', depot: false }],
    ['book_transaction', 'amount', { account: 'Giro', currency: 'EUR' }],
    ['book_transfer', 'amount', legs],
    ['create_recurring_transfer', 'amount', { from: eur, to: 'Giro' }],
    ['create_savings_plan', 'amount', { label: 'Depot', settlement: 'Giro', currency: 'EUR' }],
    ['create_real_estate', 'current_value', null],
    ['sell_real_estate', 'sale_price', { owner: null, value: 5, proceeds: 'Giro' }],
    ['set_loan', 'monthly_annuity', loan()],
    ['set_loan', 'original_amount', loan()],
    ['set_pension', 'current_value', pension()],
    ['set_pension', 'guaranteed_monthly_pension', pension()],
    ['set_real_estate', 'current_value', { object: 'Haus', cur: {} }],
    ['set_recurring_payment', 'amount', { payment_name: 'Probe', currency: 'EUR', account_label: 'Giro' }],
    ['set_savings_goal', 'target_amount', { goal: 'Rad', now: {} }],
    ['set_savings_plan', 'new_amount', { now: { symbol: 'IUSQ', current_amount: 5, currency: 'EUR' }, dated: false }],
    ['settle_loan', 'settlement_amount', { lender: 'Ahornbank' }, { interest: 500, remaining_debt: 199500 }],
  ];
  for (const [tool, field, extra, preview = {}] of cases) {
    const text = await card(tool, { [field]: '200.000' }, { effective: { [field]: 200000 }, ...preview }, extra);
    assert.match(text, /200\.000,00\s€/, `${tool} ${field}: ${text}`);
    assert.doesNotMatch(text, /(^|[^.\d])200,00\s€/m, `${tool} ${field}: ${text}`);
    if (tool === 'settle_loan') assert.match(text, /[^.\d]500,00\s€/, 'der Zins daneben');
  }
});

test('Weitere Beträge als Text: Wert, Versicherungssumme, Rente und die Gutschrift in fremder Währung', async () => {
  assert.match(await card('set_real_estate', { current_value: '350.000' }, { effective: { current_value: 350000 } }, { object: 'Haus', cur: { current_value: 300000 } }), /300\.000(,00)?\s€ → 350\.000(,00)?\s€/);
  assert.match(await card('create_insurance', { name: 'Probe', coverage_amount: '250.000' }, { effective: { coverage_amount: 250000 } }), /250\.000(,00)?\s€/);
  for (const [tool, extra] of [['create_pension', {}], ['set_pension', pension({ current_value: 1000 })]] as const) {
    const text = await card(tool, { pension_type: 'private', current_value: '350.000', guaranteed_monthly_pension: '1.200' }, { effective: { current_value: 350000, guaranteed_monthly_pension: 1200 } }, extra);
    assert.match(text, /350\.000,00\s€/, tool);
    assert.match(text, /1\.200,00\s€/, tool);
    assert.doesNotMatch(text, /(^|[^.\d])(350|1),(00|20)\s€/m, tool);
  }
  const [giro, travel] = [{ label: 'Giro', currency: 'EUR' }, { label: 'Reisekonto', currency: 'USD' }];
  const effective = { transaction_date: '2027-01-04' };
  assert.match(await card('book_transfer', { amount: 950, to_amount: '1.055' }, { effective: { ...effective, to_amount: 1055 } }, { from: giro, to: travel }), /1\.055,00\s\$/);
  // Bei gleicher Währung streicht die Datenbank den zweiten Betrag.
  assert.doesNotMatch(await card('book_transfer', { amount: 950, to_amount: '950' }, { effective }, { from: giro, to: giro }), /Betrag am Ziel|\$/);
  const goal = await card('book_savings_goal_transfer', { direction: 'deposit', amount: '1.500', to_amount: '1.655' },
    { amount: 1500, effective: { from_currency: 'EUR', to_currency: 'USD', from_account_label: 'Giro', to_account_label: 'Reisekonto', to_amount: 1655, ...effective } }, 'Rad');
  assert.match(goal, /1\.500,00\s€/);
  assert.match(goal, /1\.655,00\s\$/);
});

// ---- Sparen -------------------------------------------------------------------------------------------------------
test('book_savings_plan_execution: Kosten und Abweichung aus dem Probelauf, auch bei Zahlen als Text', async () => {
  const at = (variance: number) => card('book_savings_plan_execution', { savings_plan_name: 'Probe', shares: '2', price_per_share: '100', order_fee: '1' }, { total_cost: 201, variance },
    { ok: true, symbol: 'IUSQ', due_date: '2027-01-04', plan_amount: 200, currency: 'EUR' });
  assert.match(await at(0.5), /201,00\s€/);
  assert.doesNotMatch(await at(0.5), /2\.001,00/);
  assert.doesNotMatch(await at(5), /Mehr als 5 %/);
  assert.match(await at(5.01), /Mehr als 5 %/);
});

test('set_savings_goal: „Einzahlungen stoppen“ steht nur auf der Karte, wenn die Datenbank es auch tut', async () => {
  for (const [stop_funders, stops] of [['true', true], ['Yes', true], ['1', true], ['false', false], ['no', false], ['0', false], ['', false]] as const) {
    const { lines } = await summaryOf('set_savings_goal', { stop_funders, notes: 'x' }, {}, { goal: 'Rad', now: {} });
    assert.equal(lines.some((l) => l.label === 'finance.label.stop_funding'), stops, stop_funders);
  }
});

test('close_savings_goal: Buchungen aus dem Probelauf, „behalten“ und „löschen“ je nachdem, was die Datenbank tut', async () => {
  const closed = (preview: JsonObject) => card('close_savings_goal', { savings_goal_name: 'Rad' }, preview, { target_amount: 500, target_date: null, status: 'active', reserve: 0 });
  assert.notEqual(await closed({ action: 'closed', tx_count: 3 }), await closed({ action: 'deleted', tx_count: 0 }));
  assert.match(await closed({ action: 'closed', tx_count: 3 }), /: 3/);
});

test('set_savings_plan: ein neuer Tag steht mit seiner ersten Ausführung auf der Karte, nie „heute“', async () => {
  const now = { now: { symbol: 'IUSQ', current_amount: 150, currency: 'EUR', plan_status: 'active' }, dated: false };
  const change = (params: JsonObject, preview: JsonObject) => card('set_savings_plan', { savings_plan_name: 'Probe', ...params }, preview, now);
  const day = await change({ schedule_day_of_month: '15' }, { split: true, first_due: '2027-02-15', monthly_amount: 150 });
  assert.match(day, /Ausführungstag: 15\. des Monats/);
  assert.match(day, /Gilt ab: 15\.02\.2027/);
  assert.match(day, /Der neue Tag ersetzt den alten: Keine Ausführung kommt doppelt, keine fällt aus\./);
  assert.doesNotMatch(day, /heute|alte Zahlung/);
  assert.match(await change({ schedule_day_of_month: '-1' }, { split: true, first_due: '2027-02-28' }), /Ausführungstag: letzter Tag/i);
  const both = await change({ schedule_day_of_month: '15', new_amount: '180' }, { split: true, first_due: '2027-02-15' });
  assert.match(both, /150,00\s€ → 180,00\s€ \(ab 15\.02\.2027/);
  assert.doesNotMatch(both, /heute/);
  // Pausiert: Es gibt keinen offenen Termin, der Tag gilt ab dem Stichtag. Ein gesetztes Ende wandert mit und steht auf der Karte.
  assert.match(await change({ schedule_day_of_month: '12' }, { split: true, effective: { valid_from: '2027-02-12' } }), /Gilt ab: 12\.02\.2027/);
  assert.match(await change({ schedule_day_of_month: '20' }, { split: true, first_due: '2027-01-20', last_execution: '2027-03-20' }), /Letzte Ausführung: 20\.03\.2027/);
  assert.doesNotMatch(day, /Letzte Ausführung/);
});

test('set_savings_plan: „ab Juni wieder“ nennt den Juni, auch wenn davor noch Ausführungen kommen', async () => {
  const now = { now: { symbol: 'IUSQ', current_amount: 120, currency: 'EUR', plan_status: 'active' }, dated: true };
  const text = await card('set_savings_plan', { savings_plan_name: 'Probe', status: 'active', valid_from: '2027-06-01' }, { resumes_on: '2027-06-07', first_due: '2027-01-07', first_due_amount: 120, last_execution: '2027-02-07' }, now);
  assert.match(text, /Nächste Ausführung: 120,00\s€ am 07\.01\.2027[^]*Letzte vor der Pause: 07\.02\.2027[^]*Startet wieder am: 07\.06\.2027/);
  assert.doesNotMatch(text, /Aktiv → Aktiv/);
});

test('set_recurring_payment: vor der ersten Zahlung korrigiert, gilt der neue Betrag ab ihr; einen alten gibt es nicht', async () => {
  const extra = { payment_name: 'Verein', asked_from: undefined, currency: 'EUR', account_label: 'Giro', is_first: true };
  const text = await card('set_recurring_payment', { amount: '39' }, { split: false, first_due: '2027-02-10' }, extra);
  assert.match(text, /39,00\s€ \(ab 10\.02\.2027\)/);
  assert.doesNotMatch(text, /heute|alte Betrag/);
  // Eine geplante Änderung korrigiert: Bis dahin gilt der alte Betrag weiter.
  const planned = await card('set_recurring_payment', { amount: '54', valid_from: '2027-05-01' }, { split: false, first_due: '2027-05-01' }, { ...extra, asked_from: '2027-05-01', is_first: false });
  assert.match(planned, /54,00\s€ \(ab 01\.05\.2027, bis dahin gilt der alte Betrag\)/);
  // Betrag und Tag ohne Datum: Der neue Tag beginnt erst im nächsten Monat, bis dahin bleibt der alte Betrag.
  const both = await card('set_recurring_payment', { amount: '15', schedule_day_of_month: '1' }, { split: true, first_due: '2027-02-01' }, { ...extra, is_first: false });
  assert.match(both, /15,00\s€ \(ab 01\.02\.2027, bis dahin gilt der alte Betrag\)/);
});

test('set_savings_plan: nächste Ausführung nach der Pause; eine geplante Änderung mit ihrem Betrag und Tag, nicht „heute“', async () => {
  const change = (params: JsonObject, preview: JsonObject, now: JsonObject) => card('set_savings_plan', { savings_plan_name: 'Probe', ...params }, preview, { now: { symbol: 'IUSQ', currency: 'EUR', ...now }, dated: false });
  const paused = { current_amount: 200, plan_status: 'paused' };
  const text = await change({ status: 'active' }, { first_due: '2027-02-01', first_due_amount: 150, card_lines: [from('recurring_change_dropped', '2027-05-01', 150)] }, paused);
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Ausführung: 150,00\s€ am 01\.02\.2027/);
  assert.match(text, /Die geplante Änderung ab 01\.05\.2027 entfällt\. Es gilt 150,00\s€\./);
  assert.doesNotMatch(text, /200,00/);
  assert.doesNotMatch(await change({ notes: 'x' }, {}, paused), /Nächste Ausführung/);
  const running = { current_amount: 250, plan_status: 'active' };
  const fixed = await change({ new_amount: '180' }, { split: false, planned_from: '2027-05-01', previous_amount: 200, effective: { valid_from: '2027-05-01' } }, running);
  assert.match(fixed, /200,00\s€ \(geplant\) → 180,00\s€/);
  assert.match(fixed, /01\.05\.2027/);
  assert.doesNotMatch(fixed, /heute|250,00|alte Zahlung/);
  const usual = await change({ new_amount: '180' }, { split: true, effective: { valid_from: '2026-12-02' } }, running);
  assert.match(usual, /250,00\s€ → 180,00\s€ \(ab heute/);
  assert.match(usual, /alte Zahlung endet/);
});

// ---- Plan-Eintrag, Abgleich, Kapitalmaßnahme ----------------------------------------------------------------------
test('cancel_handoff_task: „Abhaken“ und „Offen lassen“ nur, wenn es anderswo erledigt ist; der Status steht übersetzt da', async () => {
  const keys = async (card_title_key: string) => { const { approve_key, keep_key } = await summaryOf('cancel_handoff_task', { reason: 'done_elsewhere' }, { card_title_key }); return [approve_key, keep_key]; };
  assert.deepEqual(await keys('finance.hitl.cancel_handoff_task_done_elsewhere'), ['finance.hitl.btn_tick_off', 'finance.hitl.btn_leave_open']);
  assert.deepEqual(await keys('finance.hitl.cancel_handoff_task_dropped'), [undefined, undefined]);
  assert.match(await card('cancel_handoff_task', { reason: 'dropped' }, { card_lines: [{ label: 'core.label.status', kind: 'enum', enum: 'finance.enum.status', value: 'paused' }] }), /Pausiert/);
});

test('reconcile_accounts_batch: die Karte nennt die Zahlungen, die sie abhakt, beim Namen', async () => {
  const row = { label: null, name: 'Girokonto', currency: 'EUR', db_balance: 100, diff: -10, confirmed_value: '90', skip_count: 2, skip_until: '2026-11-23', skip_names: ['Streaming', { kind: 'key', value: 'finance.label.interest' }] };
  assert.match(await card('reconcile_accounts_batch', {}, {}, [row]), /Girokonto: Diese geplanten Zahlungen bis [^:]*2026 hake ich als bezahlt ab: Streaming, Zinsen\./);
});

test('Monats-Check: adjust_key hängt an der Lage, nicht am neu gelesenen Text; „Anpassen“ und dieselbe Karte nennen die erkannten Zahlungen', async () => {
  const match = (amount: number, more: JsonObject = {}): JsonObject => ({ kind: 'recurring', recurring_payment_id: 4, due_date: '2026-11-03', amount, ...more });
  const key = (matched: JsonObject[], more: JsonObject = {}) => statementCard('x', { account_id: 1, cut: '2026-11-30', period_end: '2026-11-30', drift: 0, closing_balance: 3510, matched, fingerprint: 'a', card_lines: [], ...more }).adjust_key;
  const base = key([match(-40)]);
  assert.ok(base);
  assert.equal(key([match(-40, { name: 'anders gelesen', line_idx: 7 })], { fingerprint: 'b', learn: [{ mandate: 'x' }] }), base);
  const others = [key([match(-80)]), key([]), key([match(-40), match(-80, { recurring_payment_id: 5 })]), key([match(-40)], { closing_balance: 3500 }), key([match(-40, { other_account_id: 3 })]),
    // Gleicher Betrag, andere Zahlung des Auszugs.
    key([match(-40, { line_date: '2026-11-05' })]),
    // Erkannt, aber nicht gebucht: Auch das kann der Nutzer ändern.
    key([], { blocked: [match(-40)] }), key([], { savings_plan_pending: [match(-40)] })];
  assert.equal(new Set([base, ...others]).size, others.length + 1);

  const recognised = [{ name: 'Fitness', amount: -80, payment_date: '2026-11-03' }];
  const params = { report: { recognised, unbooked: {} } } as unknown as Parameters<typeof statementCancel.extra>[0]['params'];
  for (const [outcome, want] of [['adjust', recognised], ['unchanged', recognised], ['declined', []]] as const) assert.deepEqual(statementCancel.extra({ params, outcome }).recognised_payments, want, outcome);
  assert.match((await load('import_bank_export')).cancel!.adjustAskMore!, /current balance/);
});

test('book_corporate_action: welches Kurs-Kürzel gebucht wird und wann die Karte warnt', async () => {
  const tool = await load('book_corporate_action');
  for (const [what, input, quotes, symbol, warns] of [
    ['geprüfter Treffer zur neuen ISIN', { kind: 'isin_change', new_isin: 'DE000TESTBB9' }, ['NMUS.DE'], 'NMUS.DE', false],
    ['kein sicherer Treffer', { kind: 'isin_change', new_isin: 'DE000TESTBB9' }, [], undefined, true],
    ['genanntes Kürzel, nicht bestätigt', { kind: 'isin_change', new_isin: 'DE000TESTBB9', new_symbol: 'ALT' }, [], 'ALT', true],
    ['Split ohne neue Kennung', { kind: 'split' }, [], undefined, false],
    ['Abspaltung: der Vorschlag ist nicht das Symbol der Position', { kind: 'spin_off', new_isin: 'DE000TESTBB9' }, ['NMUS.DE'], undefined, false],
  ] as const) {
    const db = { fn: async () => ({ ok: true, holding_id: 1, name: 'Muster AG', symbol: 'MUSA', isin: 'DE000TESTAA1', holding_currency: 'EUR' }),
      one: async () => ({ ref: { price: 100, price_currency: 'EUR', avg: null, currency: null }, fx: {} }) };
    const reply = (url: string) => (url.includes('/search?') ? { quotes: quotes.map((s) => ({ symbol: s })) } : url.includes('NMUS.DE') ? { chart: { result: [{ meta: { currency: 'EUR', regularMarketPrice: 101 } }] } } : {});
    const ctx = { db: { as: () => db }, http: { request: async ({ url }: { url: string }) => ({ status: 200, json: () => reply(url) }) }, signal: new AbortController().signal } as unknown as ReadContext;
    const { params, card: extra } = await tool.params({ depot_name: 'Depot', position: 'MUSA', action_date: 'today', ...input }, ctx) as { params: JsonObject; card: unknown };
    assert.equal(params.new_symbol, symbol, what);
    const { lines } = tool.card(params, { ok: true, effective: {}, card_lines: [] }, extra)!;
    assert.equal(lines.some((l) => l.value === 'finance.note.quote_symbol_unverified'), warns, what);
  }
});

test('question_open: genau die Anlässe der einen Rückfrage, und jeder steht als Feld im Ergebnis', async () => {
  const ctx = { chatId: '1', db: { as: () => ({ one: async () => ({ say: 'Girokonto ist auf dem neuesten Stand.', say_en: null }) }) } } as unknown as ReadContext;
  const at = async (report: JsonObject, r: JsonObject): Promise<[unknown, JsonObject]> => {
    const p = { report: { reply: { user_also_asked: false, user_language: '' }, booked: {}, ...report } } as unknown as Parameters<typeof sayBooked>[0];
    return [(await sayBooked(p, r, ctx)).question_open, statementResult(r, p)];
  };
  for (const [report, r, field] of [
    [{}, { unknown_mandates: [1] }, 'unknown_direct_debits'], [{ iban_ambiguous: [1] }, {}, 'iban_ambiguous'], [{ pool_unassigned: 1 }, {}, 'provider_payments_unassigned'],
    [{ open_difference: 5 }, { difference_candidates: [1] }, 'difference_candidates'], [{}, { drift_amount: 5, difference_candidates: [1] }, 'difference_candidates'],
    [{ plan_suggestions: [1] }, {}, 'plan_suggestions'],
  ] as const) {
    const [open, result] = await at(report as unknown as JsonObject, r as unknown as JsonObject);
    assert.deepEqual([open, [result[field]].flat()], [true, [1]], JSON.stringify([report, r]));
  }
  for (const [report, r] of [[{}, {}], [{ open_difference: 5 }, { difference_candidates: [] }], [{}, { difference_candidates: [1] }]]) assert.equal((await at(report as JsonObject, r as JsonObject))[0], false, JSON.stringify([report, r]));
});
