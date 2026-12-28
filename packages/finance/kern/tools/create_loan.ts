// Beim Ratenkauf setzt die fn Rate, Laufzeitende und Anzahl selbst; sie kommen über effective in die Karte und ins Ergebnis.
import { DATE_HINT, DATE_HINT_PAYDAY } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, isSet, lines, opt, owner, text, tpl } from '../lib/card_lines.ts';
import { householdPerson, oneAccount, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Create a loan atomically (loan account with the remaining debt, loan record, the monthly rate as a recurring payment, a disbursement booking only if the money went into one of YOUR accounts). Handles BOTH fresh and already-running loans - when unclear, ASK whether the loan is already being repaid. RUNNING LOAN (already being repaid): required are current_balance (the remaining debt TODAY), interest_rate, monthly_annuity (the rate actually debited - the rate is the truth), first_payment_date (the NEXT upcoming rate) and debit_account_name. original_amount and disbursement_date are OPTIONAL history: pass them only if the user states them, never ask for them; they can be added later with tool_set_loan. The database derives interest, principal and the projected remaining debt. FRESH LOAN (nothing repaid yet): original_amount is required and current_balance stays empty; pass disbursement_date if the user names it (without it the loan is opened as of today). Was the money paid into one of your own accounts (typical consumer loan)? Then pass disbursement_account_name and disbursement_date (books the disbursement there); for a mortgage paid to the seller / a third party, and for every running loan, leave it empty. TERM: interest_rate_fixed_until (Zinsbindung) and term_end_date (Laufzeitende = date of the last rate) - pass them if the user states them; if you have to ask for another missing value anyway, ask for these two in the same question, but never ask an extra question only for them (empty = unknown, can be added later with tool_set_loan). A final balloon payment (Schlussrate): term_end_date = the date of that last payment, its amount goes into notes. Repayment-free phase (tilgungsfrei): enter the rate paid NOW (interest only); when it ends, change the rate with tool_set_loan. INSTALLMENT PURCHASE (Ratenkauf: total + number of rates, also 0 %): a fresh loan with original_amount and installment_count; the tool derives the rate (only at 0 % with an even split) and term_end_date - on code rate_needed ask for the rate from the contract. BORROWER: optionally assign the single household member who is the borrower (borrower_person) as the user names them (a first name is enough); leave empty for a joint/household loan.',
  fields: {
    name: { type: 'string', required: true, description: 'Loan display name (e.g. "Baufi Buchenbank")' },
    lender: { type: 'string', required: true, description: 'Lender (bank or person)' },
    borrower_person: { type: 'string', description: 'OPTIONAL: the single household member who is the borrower (as the user names them - a first name is enough; never ask for a surname). Leave EMPTY for a joint/household loan.' },
    original_amount: { type: 'string', description: 'ORIGINAL loan sum in EUR (positive) - REQUIRED for a fresh loan, OPTIONAL info for a running loan (only if the user states it). Loans are kept in EUR, debit and payout accounts must be EUR accounts.' },
    current_balance: { type: 'string', description: 'Remaining debt (Restschuld) TODAY in EUR - REQUIRED for an already-running loan, leave empty for a fresh loan. Above 0 and not above original_amount (if given). Becomes the loan account balance as of today.' },
    disbursement_date: { type: 'string', description: `Payout date (${DATE_HINT}) - for a fresh loan if the user names it (empty = opened as of today), required with disbursement_account_name; OPTIONAL info for a running loan. Never in the future.` },
    interest_rate: { type: 'number', required: true, description: 'Annual interest rate in percent (e.g. 3.5) exactly as the user or the contract states it (0 for an interest-free Ratenkauf) - never guess it; ask if it is not known' },
    interest_rate_fixed_until: { type: 'string', description: `Zinsbindungsende (${DATE_HINT}) if the user states it (ask only together with another missing value, never on its own); empty if unknown.` },
    term_end_date: { type: 'string', description: `Laufzeitende (${DATE_HINT}) = date of the last rate (for a balloon payment the date of that final payment). Ask only together with another missing value, never on its own; empty if unknown.` },
    monthly_annuity: { type: 'string', description: 'Monthly rate in EUR (Zins + Tilgung) - the amount actually debited; leave empty only for a paused/family loan without a rate or for installment_count. If given, first_payment_date is required.' },
    installment_count: { type: 'string', description: 'Number of rates in total of a FRESH installment purchase, exactly as the user states it. Never compute a rate or the last date yourself.' },
    schedule_day_of_month: { type: 'string', description: 'Day of month 1-28, -1 for last day or -2 for second-to-last day; leave empty to use the day of first_payment_date' },
    first_payment_date: { type: 'string', description: `First/NEXT actual rate debit date (${DATE_HINT_PAYDAY}) (for running loans the next upcoming rate). REQUIRED when monthly_annuity is given; ask when neither a date nor the payday of a monthly rate is known; empty only for a loan without a rate.` },
    disbursement_account_name: { type: 'string', description: 'Exact name of the cash account the loan was paid INTO, if it went to one of your OWN accounts (fresh loan) -> books +original_amount there and links it. Leave EMPTY for a mortgage paid to the seller / a third party, or an already-running loan (no disbursement booking, link stays NULL). Ask the user if unclear.' },
    debit_account_name: { type: 'string', required: true, description: 'Exact name of cash account from which the monthly rate is debited' },
    real_estate_id: { type: 'string', description: 'finance.real_estate.id if loan is mortgage (optional; lookup via postgres_select first)' },
    notes: { type: 'string', description: 'Free-text notes (optional), e.g. the amount of a final balloon payment (Schlussrate)' },
  },
  action: 'the create_loan action',
  write: { fn: 'finance.fn_create_loan', role: 'finance_rw' },
  async params({ debit_account_name, disbursement_account_name, borrower_person, ...entry }, ctx) {
    const known = (await ctx.db.as('finance_rw').one<{ n: number; real_estate: string | null }>(
      `SELECT COUNT(*)::int AS n, (SELECT r.name FROM finance.real_estate r WHERE r.id::text = btrim($2, ' ''"')) AS real_estate
         FROM finance.loans WHERE name = $1 AND status = 'active'`, [entry.name, entry.real_estate_id ?? null]))!;
    if (known.n >= 1) {
      return refuse(`An active loan named '${entry.name}' already exists. I will NOT create a duplicate. To change it use the appropriate update tool; or choose a different name.`);
    }
    const debit = await oneAccount(ctx, debit_account_name, { what: 'Debit account', ask: 'Ask the user which exact account to use.' }, ['cash']);
    if ('ok' in debit) return debit;
    const payout = disbursement_account_name ? await oneAccount(ctx, disbursement_account_name,
      { what: 'Disbursement account', ask: 'Ask the user the exact account (or confirm the loan was NOT paid into one of their own accounts).' }, ['cash']) : null;
    if (payout && 'ok' in payout) return payout;
    const person = await householdPerson(ctx, borrower_person, { what: 'borrower', ask: 'Ask which household member, or leave empty for a joint/household loan.' });
    if ('ok' in person) return person;
    return withCard(
      { ...entry, debit_account_id: debit.id, disbursement_account_id: payout?.id, borrower_person_id: person.person_id },
      { borrower: person.full_name, debit: debit.label, payout: payout?.label, real_estate: known.real_estate });
  },
  card: (p, preview, c) => {
    const rate = isSet(p.monthly_annuity);
    return {
      title: 'finance.hitl.create_loan', card_kind: 'create',
      lines: lines(
        text('core.label.name', p.name),
        opt('finance.label.lender', p.lender),
        owner('finance.label.borrower_person', c.borrower),
        { label: 'finance.label.loan_amount_original', ...eur(p.original_amount), omit_empty: true },
        tpl('finance.label.remaining_debt_current', preview.opening_balance_date ? 'finance.tpl.amount_running_loan' : 'finance.tpl.plain', { value: eur(p.current_balance || p.original_amount) }),
        { label: 'finance.label.disbursement_date', kind: 'date', value: p.disbursement_date, omit_empty: true },
        tpl('finance.label.interest_rate', 'finance.tpl.percent_pa', { value: p.interest_rate }),
        { label: 'finance.label.fixed_until', kind: 'date', value: p.interest_rate_fixed_until, omit_empty: true },
        { label: 'finance.label.term_end', kind: 'date', value: p.term_end_date, omit_empty: true },
        { label: 'finance.label.balance_projected_fixed_until', ...eur(preview.balance_at_fixed_until), omit_empty: true },
        { label: 'finance.label.balance_projected_term_end', ...eur(preview.balance_at_term_end), omit_empty: true },
        tpl('finance.label.monthly_instalment', rate ? 'finance.tpl.plain' : 'finance.value.no_instalment', { value: eur(p.monthly_annuity) }),
        rate && tpl('finance.label.first_rate_split', 'finance.tpl.rate_split', { interest: eur(preview.first_rate_interest), principal: eur(preview.first_rate_principal) }),
        rate && { label: 'finance.label.first_instalment', kind: 'date', value: p.first_payment_date },
        rate && tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, null), { day: p.schedule_day_of_month }),
        text('finance.label.debit_account_instalment', c.debit),
        tpl('finance.label.disbursed_to_own', c.payout ? 'finance.tpl.disbursed_to_account' : 'finance.value.disbursed_no', { account: c.payout }),
        opt('finance.label.real_estate', c.real_estate),
        opt('core.label.note', p.notes),
        dbLines(preview),
      ),
    };
  },
  result: (r) => {
    const { monthly_annuity = null, term_end_date = null, installment_count = null } = (r.effective ?? {}) as JsonObject;
    return {
      loan_id: r.loan_id, loan_account_id: r.loan_account_id, debit_account_id: r.debit_account_id, recurring_payment_id: r.recurring_payment_id,
      balance_at_fixed_until: r.balance_at_fixed_until, balance_at_term_end: r.balance_at_term_end, remaining_debt: r.remaining_debt, disbursement_balance: r.disbursement_balance,
      monthly_annuity, term_end_date, installment_count,
    };
  },
});
