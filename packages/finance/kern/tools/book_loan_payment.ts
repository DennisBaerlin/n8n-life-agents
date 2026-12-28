// Kreditrate oder Sondertilgung buchen. Zwilling von packages/finance/build/workflows/tools/book_loan_payment.ps1.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { ambiguous, refuse, type Hit } from '../lib/resolve.ts';

interface OpenLoan extends Hit { loan_id: number; loan_account_id: number; debit_account_id: number; name: string; currency: string }
type Split = { ok: true; payment_amount: number; remaining_debt: number; interest_portion: number; principal_amount: number; booking_date: string } | { ok: false; reason: string };

export default defineWriteTool({
  description: 'Book a loan payment (Kreditrate) — two transactions atomically: full rate debit on the cash account + principal credit on the loan account. If principal_amount is omitted the tool derives it from the current Restschuld. Use this for both regular monthly rates (leave principal_amount empty) AND Sondertilgung (provide explicit principal_amount). A regular rate (amount = the planned monthly rate) is matched to its open due date from the recurring reminder and booked on that due date, so the reminder will not ask for it again. AMOUNT CHECK: the tool itself checks the amount before the approval card - if it returns ok:false because the rate would overpay (reason names the payoff amount = Restschuld + interest), ask whether to book the payoff via tool_settle_loan instead; if the rate does not even cover the interest, ask for a higher rate. Do not work out interest or principal yourself. If the user does not name an amount, leave payment_amount empty - the tool takes the installment that is due (the planned rate, or the payoff amount for the last rate) and shows it on the card. Inputs: loan_name, payment_amount (only if the user names one, positive), payment_date (see its parameter), principal_amount (optional Tilgungsanteil; omit for normal rates).',
  fields: {
    loan_name: { type: 'string', required: true, description: 'Name of the loan (resolved to loan_id; use exact name from finance.loans)' },
    payment_amount: { type: 'string', description: 'Total payment amount in EUR (positive, Zins + Tilgung) - only if the user names an amount; empty = the installment that is due.' },
    payment_date: { type: 'string', description: `Payment date (${DATE_HINT}), only if the user names a date (empty = today)` },
    principal_amount: { type: 'string', description: 'Optional explicit Tilgungsanteil in EUR (positive). Omit for normal rates - the tool derives it from the Restschuld. Set only for Sondertilgung.' },
  },
  action: 'the book_loan_payment action',
  write: { fn: 'finance.fn_book_loan_payment', role: 'finance_rw' },
  async params({ loan_name, payment_amount, payment_date, principal_amount }, ctx) {
    const db = ctx.db.as('finance_rw');
    const loan = (await db.one<OpenLoan>(
      `SELECT r.loan_id, r.loan_account_id, r.debit_account_id, r.hit_count, r.candidates, o.name, o.currency
         FROM finance.fn_resolve_open_loan($1) r LEFT JOIN finance.loan_overview o ON o.id = r.loan_id`, [loan_name]))!;
    if (loan.hit_count !== 1) return ambiguous('Loan', loan_name, loan, 'Ask the user which exact loan.');
    const split = await db.fn<Split>('finance.fn_get_loan_payment_split', { loan_id: loan.loan_id, payment_amount, payment_date, principal_amount });
    if (!split.ok) return refuse(split.reason);
    // Der Betrag aus der Aufteilung, nicht der genannte: Wechselt zwischen Karte und Tipp der Tag, gilt weiter die gezeigte Rate.
    return withCard({ loan_id: loan.loan_id, loan_account_id: loan.loan_account_id, debit_account_id: loan.debit_account_id, payment_amount: split.payment_amount, payment_date, principal_amount },
      { loan, split, due: !payment_amount });
  },
  card(_p, preview, { loan, split, due }) {
    const money = (value: number) => ({ kind: 'money' as const, value, currency: loan.currency });
    return {
      title: 'finance.hitl.book_loan_payment', card_kind: 'book',
      lines: lines(
        text('finance.label.loan', loan.name),
        { label: 'finance.label.remaining_debt_current', ...money(split.remaining_debt) },
        { label: 'finance.label.rate_total', ...money(split.payment_amount), is_default: due },
        { label: 'finance.label.principal_part', ...money(split.principal_amount) },
        { label: 'finance.label.interest_part', ...money(split.interest_portion) },
        { label: 'core.label.date', kind: 'date', value: split.booking_date },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    loan_payment_tx_id: r.loan_payment_tx_id, principal_tx_id: r.principal_tx_id, interest_portion: r.interest_portion, principal_amount: r.principal_amount,
    remaining_debt: r.remaining_debt, matched_due_date: r.matched_due_date,
  }),
});
