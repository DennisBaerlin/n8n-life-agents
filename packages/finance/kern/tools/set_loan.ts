// Konditionen und Status eines Kredits ändern. Zwilling von packages/finance/build/workflows/tools/set_loan.ps1.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard, type CardValue } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, lines, text, tpl } from '../lib/card_lines.ts';
import { change, changePlanned, nextDue } from '../lib/change_lines.ts';
import { ambiguous, householdPerson, type Hit } from '../lib/resolve.ts';

const status = (value: CardValue) => ({ kind: 'enum', value, enum: 'finance.enum.status' });

interface Stored extends Hit { interest_rate: number | null; monthly_annuity: number | null; status: string | null }

export default defineWriteTool({
  description: 'Update the terms or status of an EXISTING loan, e.g. when the Zinsbindung ends (new interest_rate / monthly_annuity), or add the original amount / payout date. A new monthly_annuity or debit day takes effect from effective_from (the first debit with the new rate, if the user names it) or else from the next due rate - the old rate stays in the history. To correct or take back a planned change, pass the amount that should apply instead, without a date. Code planned_change: ask which one, then effective_from = its date, one call per change. Say from which day it applies (effective_from) and what earlier_planned (still before it) and later_planned bring. For a loan without a rate (family loan), monthly_annuity needs effective_from (its first debit). original_amount and disbursement_date can only be added to a loan that was recorded with its remaining debt (otherwise ok:false - relay the reason). term_end_date = Laufzeitende (date of the last rate; for a balloon the date of the final payment). NEW INTEREST: pass effective_from = the day it starts whenever the user names one, in a call of its own: a new rate, debit day or status first, then the interest (code interest_alone). An interest that starts later is not saved: code interest_not_yet. Say so and end with the reminder question from the text (loan, percent, day). A yes to that question in your previous reply -> HANDOVER: monitor; if anything came between, ask it again first. Renaming includes rate and account. Setting status to paused pauses the rate; active resumes it today without the rates of the pause (say next_due; bank interest of the pause is not in the debt); paid_off with debt left (code use_settle_tool): tool_settle_loan. Only passed fields change; a field cannot be cleared here (also not the borrower back to household). Resolve by exact name across ALL statuses (ambiguity -> candidates). Refinancing: tool_settle_loan with new_loan_name. ok:false: relay the reason; no_change = the loan already has exactly these values, say so, never call again.',
  fields: {
    loan_name: { type: 'string', required: true, description: 'Exact name of the loan to update' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    lender: { type: 'string', description: 'New lender' },
    borrower_person: { type: 'string', description: 'Assign the single household member who is the borrower (as the user names them - a first name is enough; never ask for a surname). Omit to leave unchanged.' },
    interest_rate: { type: 'string', description: 'New annual interest rate in percent (e.g. 3.5)' },
    interest_rate_fixed_until: { type: 'string', description: `New Zinsbindungsende (${DATE_HINT})` },
    term_end_date: { type: 'string', description: `Laufzeitende (${DATE_HINT}) = date of the last rate` },
    monthly_annuity: { type: 'string', description: 'New monthly rate in EUR (Zins + Tilgung) as the user states it' },
    schedule_day_of_month: { type: 'string', description: 'New debit day 1-28, -1 for last day or -2 for second-to-last day' },
    effective_from: { type: 'string', description: `First debit with the new rate/day, or start of the new interest (${DATE_HINT}) - only if the user names it (empty = planned change, else next due rate; several planned: leave it empty too, never pick one yourself); required when the loan has no rate yet` },
    original_amount: { type: 'string', description: 'Original loan sum in EUR - only to add it to a loan recorded with its remaining debt' },
    disbursement_date: { type: 'string', description: `Payout date (${DATE_HINT}) - only to add it to a loan recorded with its remaining debt` },
    status: { type: 'string', description: 'active or paused (paid off / refinanced: tool_settle_loan)' },
    notes: { type: 'string', description: 'New free-text notes' },
  },
  action: 'the set_loan action',
  write: { fn: 'finance.fn_set_loan', role: 'finance_rw' },
  async params({ loan_name, new_name, borrower_person, ...facts }, ctx) {
    // Über alle Zustände, anders als die Suche der Datenbank: Auch ein pausierter Kredit ist änderbar.
    const cur = (await ctx.db.as('finance_rw').one<Stored>(
      `SELECT h.*, o.interest_rate, o.monthly_annuity, o.status::text AS status
         FROM (SELECT (CASE WHEN count(*) = 1 THEN min(id) END)::int AS id, count(*)::int AS hit_count,
                      COALESCE(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'lender', lender, 'status', status) ORDER BY id), '[]'::jsonb) AS candidates
                 FROM finance.loans WHERE name = $1) h
         LEFT JOIN finance.loan_overview o ON o.id = h.id`, [loan_name]))!;
    if (cur.hit_count !== 1) return ambiguous('Loan', loan_name, cur, 'Ask the user which exact loan.');
    const person = await householdPerson(ctx, borrower_person, { what: 'borrower', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    return withCard({ ...facts, loan_id: cur.id, name: new_name, borrower_person_id: person.person_id }, { loan: loan_name, cur, borrower: person.full_name });
  },
  card: (p, preview, { loan, cur, borrower }) => ({
    title: 'finance.hitl.set_loan', card_kind: 'change',
    lines: lines(
      text('finance.label.loan', loan),
      !!p.name && text('finance.label.new_name', p.name),
      !!borrower && text('finance.label.borrower_person', borrower),
      !!p.lender && text('finance.label.lender', p.lender),
      // Nach dem Probelauf eine Zahl: Auch 0 Prozent werden gespeichert, also stehen sie auf der Karte.
      p.interest_rate !== undefined && tpl('finance.label.interest_rate', 'finance.tpl.percent_change', { from: cur.interest_rate, to: p.interest_rate }),
      !!p.monthly_annuity && changePlanned('finance.label.monthly_instalment', eur(preview.previous_amount || cur.monthly_annuity), eur(p.monthly_annuity), preview.previous_planned),
      !!p.schedule_day_of_month && tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, null), { day: p.schedule_day_of_month }),
      !!(p.monthly_annuity || p.schedule_day_of_month) && { label: 'finance.label.effective_from', kind: 'date', value: preview.effective_from, omit_empty: true },
      nextDue('finance.label.next_payment', preview.next_due, preview.next_due_amount, { notOn: preview.effective_from }),
      !!p.original_amount && { label: 'finance.label.loan_amount_original', ...eur(p.original_amount) },
      !!p.disbursement_date && { label: 'finance.label.disbursement_date', kind: 'date', value: p.disbursement_date },
      !!p.interest_rate_fixed_until && { label: 'finance.label.fixed_until', kind: 'date', value: p.interest_rate_fixed_until },
      !!p.term_end_date && { label: 'finance.label.term_end', kind: 'date', value: p.term_end_date },
      { label: 'finance.label.balance_projected_fixed_until', ...eur(preview.balance_at_fixed_until), omit_empty: true },
      { label: 'finance.label.balance_projected_term_end', ...eur(preview.balance_at_term_end), omit_empty: true },
      !!p.status && change('core.label.status', status(cur.status), status(p.status)),
      !!p.notes && text('core.label.note', p.notes),
      dbLines(preview),
    ),
  }),
  result: (r) => ({
    loan_id: r.loan_id, recurring_payment_id: r.recurring_payment_id, effective_from: r.effective_from, earlier_planned: r.earlier_planned, later_planned: r.later_planned,
    balance_at_fixed_until: r.balance_at_fixed_until, balance_at_term_end: r.balance_at_term_end, next_due: r.next_due, next_due_amount: r.next_due_amount,
  }),
});
