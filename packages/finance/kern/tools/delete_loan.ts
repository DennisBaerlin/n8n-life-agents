import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, text } from '../lib/card_lines.ts';
import { findLoan } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Delete a loan that was created BY MISTAKE (the inverse of creating it: removes the loan, its loan account, the opening/disbursement bookings and the rate). Hard-DELETE only when NO repayments have been booked yet; if repayments exist the tool returns ok:false - to pay a real loan off use tool_settle_loan, to mark it refinanced use tool_set_loan. The debit/disbursement accounts are kept. Relay an ok:false and do NOT retry. Call this tool directly - it shows an approve/decline summary first. Input: loan_name.',
  fields: {
    loan_name: { type: 'string', required: true, description: 'Exact name of the loan to delete' },
  },
  action: 'the delete_loan action',
  write: { fn: 'finance.fn_delete_loan', role: 'finance_rw' },
  async params(i, ctx) {
    const loan = await findLoan(ctx, i.loan_name);
    return 'ok' in loan ? loan : withCard({ loan_name: i.loan_name }, loan);
  },
  card: (p, v, loan) => ({
    title: 'finance.hitl.delete_loan', card_kind: 'delete',
    lines: lines(
      text('finance.label.loan', p.loan_name),
      text('finance.label.lender', loan.lender),
      { label: 'core.label.status', kind: 'enum', value: loan.loan_status, enum: 'finance.enum.status' },
      { label: 'finance.label.loan_amount_original', ...eur(loan.original_amount) },
      { label: 'finance.label.remaining_debt_current', ...eur(loan.remaining_debt) },
      text('finance.label.booked_instalments', loan.repayment_count),
      // Mit gebuchten Raten lehnt der Probelauf ab: Dann gibt es keine Karte und nie den Hinweis dazu.
      { kind: 'note', value: 'finance.note.delete_loan_hard' },
      dbLines(v)),
  }),
  result: (r) => ({ action: r.action, loan_id: r.loan_id, loan_account_id: r.loan_account_id }),
});
