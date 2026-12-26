import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, eur, lines, text, tpl } from '../lib/card_lines.ts';
import { findLoan, oneAccount } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Close a loan before its last rate. PAID OFF: debit_account_name = cash account the money came from; settlement_amount only if more than the remaining debt was paid (the rest is recorded as interest). REFINANCED (Umschuldung, a new loan took over the debt): record the new loan first with tool_create_loan, then pass new_loan_name and no account. Ends the rate. For a normal instalment use tool_book_loan_payment. The tool shows an approve/decline summary first.',
  fields: {
    loan_name: { type: 'string', required: true, description: 'Exact name of the loan to settle' },
    debit_account_name: { type: 'string', description: 'Exact name of the cash account the payoff is debited from' },
    new_loan_name: { type: 'string', description: 'Refinancing only: exact name of the new loan' },
    settlement_date: { type: 'string', description: `Settlement date (${DATE_HINT}) (default today)` },
    settlement_amount: { type: 'string', description: 'Total amount paid (EUR). Omit = exactly the remaining debt.' },
  },
  action: 'the settle_loan action',
  write: { fn: 'finance.fn_settle_loan', role: 'finance_rw' },
  async params({ loan_name, debit_account_name, settlement_date, settlement_amount, ...i }, ctx) {
    const new_loan_name = i.new_loan_name?.trim() || undefined;
    // Bei einer Umschuldung geht vom Geldkonto nichts ab: Ein genanntes zählt nicht.
    const debit = new_loan_name ? null : await oneAccount(ctx, debit_account_name ?? '', { what: 'Debit account', ask: 'Ask the user which exact account to use.' }, ['cash']);
    if (debit && 'ok' in debit) return debit;
    const loan = await findLoan(ctx, loan_name);
    if ('ok' in loan) return loan;
    return withCard({ loan_name, ...(debit && { debit_account_id: debit.id }), new_loan_name, settlement_date, settlement_amount }, { lender: loan.lender, debit: debit?.label });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.settle_loan', card_kind: 'book',
    lines: lines(
      text('finance.label.loan', p.loan_name),
      text('finance.label.lender', c.lender),
      { label: 'finance.label.remaining_debt_current', ...eur(preview.remaining_debt) },
      // Restschuld und Zins rechnet der Probelauf.
      !p.new_loan_name && tpl('finance.label.settlement_sum', Number(preview.interest) > 0 ? 'finance.tpl.settle_with_interest' : 'finance.tpl.plain',
        { value: eur(p.settlement_amount || preview.remaining_debt), interest: eur(preview.interest) }),
      !p.new_loan_name && text('finance.label.debit_account', c.debit),
      { label: 'core.label.date', kind: 'date', value: p.settlement_date },
      !p.new_loan_name && { kind: 'note', value: 'finance.note.settle_loan_action' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ remaining_debt: r.remaining_debt, interest: r.interest, settlement_tx_id: r.settlement_tx_id }),
});
