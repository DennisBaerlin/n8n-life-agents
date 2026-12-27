// Karten-Zeilen einer Import-Mappe, je Art dieselben Angaben wie die Einzel-Karte. Zwilling von Get-FinanceHitlLines -Import und
// $FIN_IMPORT_CARD (packages/finance/build/workflows/hitl_lines.ps1).
import type { CardLine, Json } from '../../../../provisioning/kern/src/types.ts';
import { domKey, eur, interestSchedule, isSet, lines, opt, owner, rhythm, text, tpl } from './card_lines.ts';

type Bag = Record<string, any>;
// Eine Zeile aus finance.fn_import_card_rows: p = Angaben der Mappe, x = daraus von der Datenbank abgeleitete Werte.
export interface ImportRow { entity_type: string; name: Json; p: Bag; x: Bag }

const date = (label: string, value: Json | undefined): CardLine => ({ label, kind: 'date', value });
const optional = (line: CardLine): CardLine => ({ ...line, omit_empty: true });
const money = (label: string, value: Json | undefined): CardLine => ({ label, ...eur(value) });
const note = (value: string, params?: CardLine['params']): CardLine => ({ kind: 'note', value, params });
const debitDay = (label: string, s: Bag): CardLine => tpl(label, domKey(s.schedule_day_of_month, 'finance.value.relative_to_start'), { day: s.schedule_day_of_month });
// Mit Herkunft: Ein bloßer Name läse sich wie ein neues Konto.
const settlement = (label: Json | undefined, ref: Json | undefined): CardLine =>
  tpl('finance.label.settlement_account', !label ? null : ref === 'db' ? 'finance.tpl.account_existing' : ref === 'batch' ? 'finance.tpl.account_created_with' : 'finance.tpl.plain', { value: label });

function account(s: Bag, x: Bag): CardLine[] {
  const depot = s.account_type === 'stocks_depot' || s.account_type === 'crypto_depot';
  const rate = isSet(s.interest_rate);
  const fixed = s.account_type === 'fixed_deposit' || !!s.fixed_deposit_maturity_date || (s.fixed_deposit_auto_renew ?? '') !== '';
  return lines(
    text('core.label.name', x.label || s.name),
    { label: 'core.label.type', kind: 'enum', value: s.account_type, enum: 'finance.enum.account_type' },
    opt('finance.label.bank', s.bank),
    opt('finance.label.iban_number', s.account_number),
    owner('finance.label.owner_person', x.person),
    !depot && { label: 'finance.label.balance', ...x.balance_value },
    !!s.opening_balance_date && !s.opening_balance_origin && date('finance.label.statement_date', s.opening_balance_date),
    (depot || !!s.settlement_account) && settlement(x.settlement_account_label || s.settlement_account, x.settlement_ref),
    ((!depot && s.account_type !== 'wallet') || rate) && tpl('finance.label.interest', rate ? 'finance.tpl.percent_pa' : 'finance.value.none', { value: s.interest_rate }),
    rate && interestSchedule({ unit: s.interest_credit_unit, interval: s.interest_credit_interval, dom: s.interest_credit_day_of_month, pdom: s.interest_posting_day_of_month,
      firstCredit: x.interest.first_credit_date, conv: x.interest.conv, convReason: x.interest.conv_reason }),
    rate && { label: 'finance.label.auto_post', kind: 'key', value: x.interest.auto_post ? 'finance.value.auto_post_yes' : 'finance.value.auto_post_no' },
    rate && { ...date('finance.label.interest_valid_from', x.interest.valid_from), is_default: !s.interest_valid_from },
    fixed && date('finance.label.maturity', s.fixed_deposit_maturity_date),
    fixed && { label: 'finance.label.auto_renew', kind: 'bool', value: s.fixed_deposit_auto_renew },
    { ...text('core.label.currency', x.ccy), is_default: !s.currency },
  );
}

// Übernahme eines Bestands: Das Verrechnungskonto bleibt, wie es ist.
function stockBuy(s: Bag, x: Bag): CardLine[] {
  const hints = (s.setup_hints || []) as string[];
  const splits = hints.filter((h) => h.startsWith('split ')).map((h) => h.slice(6));
  const depot = x.depot_label || s.depot;
  return lines(
    tpl('finance.label.security', s.isin && x.symbol !== s.isin ? 'finance.tpl.symbol_isin' : 'finance.tpl.plain', { symbol: x.symbol, isin: s.isin, value: x.symbol }),
    text('finance.label.designation', s.name || x.symbol),
    text('finance.label.depot', depot),
    settlement(x.settlement_label, x.settlement_ref),
    { label: 'finance.label.pieces', kind: 'number', value: s.shares, digits: -1 },
    { label: 'finance.label.price', kind: 'money', value: s.price_per_share, currency: x.ccy, unit: true },
    { label: 'finance.label.order_fee', kind: 'money', value: s.order_fee || 0, currency: x.ccy },
    s.asset_class && text('finance.label.asset_class', s.asset_class),
    s.provider_symbol && text('finance.label.quote_symbol', s.provider_symbol),
    s.provider_currency && note('finance.note.quote_symbol_foreign', { currency: s.provider_currency }),
    s.depot_number && text('finance.label.depot_number', s.depot_number),
    x.depot_number_to_store && note('finance.note.depot_number_stored', { number: x.depot_number_to_store, depot }),
    x.lots_count && text('finance.label.setup_lots_count', x.lots_count),
    hints.includes('merger') && note('finance.note.setup_merger'),
    splits.length > 0 && note('finance.note.setup_split', { ratio: splits.join(', ') }),
    hints.includes('buy_without_amount') && note('finance.note.setup_buy_without_amount'),
    s.cost_origin === 'estimated' && note('finance.note.setup_estimated'),
    { label: 'finance.label.booking', kind: 'key', value: 'finance.value.position_takeover' },
    date('core.label.date', x.transaction_date),
  );
}

const reward = (s: Bag, x: Bag): CardLine[] => [
  text('finance.label.security', x.symbol),
  text('finance.label.designation', s.name || x.symbol),
  text('finance.label.depot', x.depot_label || s.depot),
  { label: 'finance.label.pieces', kind: 'number', value: s.shares, digits: -1 },
  tpl('finance.label.setup_rewards', 'finance.tpl.setup_rewards_period', { count: { kind: 'number', value: x.rewards_count, digits: 0 }, from: { kind: 'date', value: x.date_from }, to: { kind: 'date', value: x.date_to } }),
  { label: 'finance.label.booking', kind: 'key', value: 'finance.value.staking_reward' },
  note('finance.note.setup_reward_cost_zero'),
];

function insurance(s: Bag, x: Bag): CardLine[] {
  const premium = isSet(x.period_amount);
  return lines(
    text('core.label.name', s.name),
    opt('finance.label.company', s.insurance_company),
    opt('finance.label.policy_number', s.policy_number),
    owner('finance.label.policyholder_person', x.person),
    tpl('finance.label.rate_per_debit', premium ? 'finance.tpl.plain' : 'finance.value.premium_missing', { value: eur(x.period_amount) }),
    premium && [
      rhythm('finance.label.payment_mode', s.schedule_interval, s.schedule_unit || 'year'),
      money('finance.label.annual_contribution', x.annual_premium),
      debitDay('finance.label.debit_day', s),
      text('finance.label.debit_account', x.debit_account_label || s.debit_account),
    ],
    date('finance.label.valid_from_contract', x.valid_from),
    premium && date('finance.label.first_debit', s.first_payment_date),
    { label: 'finance.label.insurance_type', kind: 'enum', value: s.insurance_type, enum: 'finance.enum.insurance_type', omit_empty: true },
    optional(money('finance.label.coverage_amount', s.coverage_amount)),
    opt('finance.label.beneficiary', s.beneficiary),
    optional(tpl('finance.label.claim_deadline', s.claim_deadline_hours ? 'finance.tpl.hours' : null, { value: s.claim_deadline_hours })),
    opt('core.label.note', s.notes),
  );
}

function pension(s: Bag, x: Bag): CardLine[] {
  const contribution = isSet(s.contribution_amount);
  return lines(
    text('core.label.name', s.name),
    { label: 'finance.label.kind', kind: 'enum', value: s.pension_type, enum: 'finance.enum.pension_type' },
    opt('finance.label.provider', s.provider),
    opt('finance.label.contract_number', s.contract_number),
    owner('finance.label.owner_person', x.person),
    tpl('finance.label.current_value', s.current_value ? 'finance.tpl.plain' : 'finance.value.unknown', { value: eur(s.current_value) }),
    optional(date('finance.label.valuation_date', s.value_updated_at)),
    optional(money('finance.label.guaranteed_monthly_pension', s.guaranteed_monthly_pension)),
    optional(date('finance.label.retirement_start', s.retirement_start_date)),
    tpl('finance.label.rate_per_debit', contribution ? 'finance.tpl.plain' : 'finance.value.none_parens', { value: eur(s.contribution_amount) }),
    contribution && [
      rhythm('finance.label.payment_mode', s.schedule_interval, s.schedule_unit || 'month'),
      text('finance.label.debit_account', x.debit_account_label || s.debit_account),
      date('finance.label.first_debit', s.first_payment_date),
      debitDay('finance.label.debit_day', s),
    ],
    opt('finance.label.notes', s.notes),
  );
}

const pensionStatement = (s: Bag): CardLine[] => [
  text('finance.label.pension', s.pension),
  date('finance.label.statement_date', s.statement_date),
  ...['reached_claim', 'projection', 'scenario_1pct', 'scenario_2pct', 'em_monthly'].map((field) => optional(money(`finance.label.${field}`, s[field]))),
  { label: 'finance.label.earning_points', kind: 'number', value: s.earning_points, digits: -1, omit_empty: true },
  optional(date('finance.label.regular_retirement_date', s.regular_retirement_date)),
  opt('finance.label.notes', s.notes),
];

const recurringPayment = (s: Bag, x: Bag): CardLine[] => [
  text('core.label.name', s.name),
  text('finance.label.account', x.account_label || s.account),
  { label: 'finance.label.direction', kind: 'enum', value: s.direction === 'expense' ? 'outflow' : 'inflow', enum: 'finance.enum.direction' },
  { label: 'core.label.amount', kind: 'money', value: s.amount, currency: x.ccy },
  rhythm('finance.label.cycle', s.schedule_interval, s.schedule_unit),
  debitDay(s.direction === 'expense' ? 'finance.label.debit_day' : 'finance.label.credit_day', s),
  date('finance.label.first_payment', s.first_payment_date),
  date('finance.label.valid_from', s.valid_from || s.first_payment_date),
  tpl('finance.label.valid_to', s.valid_to ? 'finance.tpl.plain' : 'finance.value.unlimited', { value: { kind: 'date', value: s.valid_to } }),
  opt('core.label.note', s.notes),
];

const realEstate = (s: Bag, x: Bag): CardLine[] => [
  text('core.label.name', s.name),
  optional(money('finance.label.current_value', s.current_value || null)),
  optional(date('finance.label.valuation_date', s.value_updated_at)),
  optional(tpl('finance.label.living_area', s.living_area_m2 ? 'finance.tpl.area_m2' : null, { value: s.living_area_m2 })),
  opt('finance.label.year_built', s.year_built ? String(s.year_built) : null),
  owner('finance.label.owner_person', x.person),
  { label: 'core.label.status', kind: 'enum', value: s.status || 'active', enum: 'finance.enum.status', is_default: !s.status },
  opt('finance.label.notes', s.notes),
];

function savingsGoal(s: Bag, x: Bag): CardLine[] {
  const plan: Bag = x.schedule || {};
  const rate = Number(plan.monthly_rate) > 0 && !s.savings_plan;
  const pot = x.reserve_account_label || s.reserve_account;
  const day = domKey(s.schedule_day_of_month, 'finance.value.relative_to_start');
  const replace = String(s.replace_transfer);
  return lines(
    text('core.label.name', s.name),
    opt('finance.label.goal_type', s.goal_type),
    money('finance.label.target_amount', s.target_amount),
    date('finance.label.target_date', plan.target_date),
    optional(money('finance.label.already_saved', s.already_saved || null)),
    rate && tpl('finance.label.monthly_savings_rate', 'finance.tpl.rate_computed', { value: eur(plan.monthly_rate), months: plan.months }),
    !rate && !s.savings_plan && money('finance.label.monthly_savings_rate', 0),
    opt('finance.label.link_savings_plan', s.savings_plan),
    { label: 'finance.label.standing_transfer', kind: 'key', omit_empty: true, value: replace === 'true' ? 'finance.value.transfer_continued' : replace === 'false' ? 'finance.value.transfer_additional' : null },
    rate ? [
      text('finance.label.debit_account', x.account_label || s.account),
      tpl('finance.label.reserve_pot', 'finance.tpl.reserve_pot', { name: pot }),
      tpl('finance.label.debit_day', day === 'finance.tpl.day_of_month' ? 'finance.tpl.day_ordinal' : day, { day: s.schedule_day_of_month }),
      { ...date('finance.label.first_booking', s.first_payment_date || plan.first_payment_date), is_default: !s.first_payment_date },
    ] : text('finance.label.reserve_pot', pot),
    owner('finance.label.beneficiary_person', x.person),
    optional(tpl('finance.label.priority', s.priority ? 'finance.tpl.priority_hint' : null, { value: s.priority })),
    opt('core.label.note', s.notes),
  );
}

function loan(s: Bag, x: Bag): CardLine[] {
  const rate = isSet(s.monthly_annuity);
  return lines(
    text('core.label.name', s.name),
    opt('finance.label.lender', s.lender),
    owner('finance.label.borrower_person', x.person),
    optional(money('finance.label.loan_amount_original', s.original_amount)),
    tpl('finance.label.remaining_debt_current', x.running ? 'finance.tpl.amount_running_loan' : 'finance.tpl.plain', { value: eur(s.current_balance || s.original_amount) }),
    optional(date('finance.label.disbursement_date', s.disbursement_date)),
    tpl('finance.label.interest_rate', 'finance.tpl.percent_pa', { value: s.interest_rate }),
    optional(date('finance.label.fixed_until', s.interest_rate_fixed_until)),
    optional(date('finance.label.term_end', s.term_end_date)),
    tpl('finance.label.monthly_instalment', rate ? 'finance.tpl.plain' : 'finance.value.no_instalment', { value: eur(s.monthly_annuity) }),
    rate && [
      tpl('finance.label.first_rate_split', 'finance.tpl.rate_split', { interest: eur(x.rate_split?.interest), principal: eur(x.rate_split?.principal) }),
      date('finance.label.first_instalment', s.first_payment_date),
      tpl('finance.label.debit_day', domKey(s.schedule_day_of_month, null), { day: s.schedule_day_of_month }),
    ],
    text('finance.label.debit_account_instalment', x.debit_account_label || s.debit_account),
    tpl('finance.label.disbursed_to_own', s.disbursement_account ? 'finance.tpl.disbursed_to_account' : 'finance.value.disbursed_no', { account: x.disbursement_account_label || s.disbursement_account }),
    opt('finance.label.real_estate', s.real_estate),
    opt('core.label.note', s.notes),
  );
}

// Art -> Überschrift und Zeilen. Eine Art, die hier fehlt, wirft: Lieber keine Karte als ein Eintrag, den sie verschweigt.
const ENTITIES: Record<string, [heading: string, lines: (s: Bag, x: Bag) => CardLine[]]> = {
  account: ['finance.label.account', account],
  stock_buy: ['finance.label.holding_position', stockBuy],
  reward: ['finance.label.staking_rewards', reward],
  insurance: ['finance.label.insurance', insurance],
  pension: ['finance.label.pension', pension],
  pension_statement: ['finance.label.pension_statement', pensionStatement],
  recurring_payment: ['finance.label.recurring_payment', recurringPayment],
  real_estate: ['finance.label.real_estate', realEstate],
  savings_goal: ['finance.label.savings_goal', savingsGoal],
  loan: ['finance.label.loan', loan],
};
// Ohne Zeilennummer: Sie ist ein Griff des Agenten und läse sich als Anzahl.
export const importLines = (rows: ImportRow[]): CardLine[] => rows.flatMap(({ entity_type, name, p, x }) => {
  const [label, build] = ENTITIES[entity_type]!;
  return [{ kind: 'heading', label, value: name }, ...build(p, x)];
});
