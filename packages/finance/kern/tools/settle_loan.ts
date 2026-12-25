import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, eur, lines, text, tpl } from '../lib/card_lines.ts';
import { findLoan, oneAccount } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Pay off a loan early (full settlement). Books the payoff in one transaction (debit account out, remaining debt to zero), sets the loan to paid_off and ends the rate. Provide loan_name and debit_account_name (the cash account the money comes from). settlement_amount is optional - default is the exact remaining debt; pass a higher amount only if there is an early-repayment fee/interest (the difference is recorded as interest). For a normal monthly instalment use tool_book_loan_payment instead. The tool shows an approve/decline summary first.',
  fields: {
    loan_name: { type: 'string', required: true, description: 'Exact name of the loan to settle' },
    debit_account_name: { type: 'string', required: true, description: 'Exact name of the cash account the payoff is debited from' },
    settlement_date: { type: 'string', description: `Settlement date (${DATE_HINT}) (default today)` },
    settlement_amount: { type: 'string', description: 'Total amount paid (EUR). Omit to settle exactly the remaining debt; higher = includes early-repayment interest/fee.' },
  },
  action: 'the settle_loan action',
  write: { fn: 'finance.fn_settle_loan', role: 'finance_rw' },
  async params({ loan_name, debit_account_name, settlement_date, settlement_amount }, ctx) {
    const debit = await oneAccount(ctx, debit_account_name, { what: 'Debit account', ask: 'Ask the user which exact account to use.' }, ['cash']);
    if ('ok' in debit) return debit;
    const loan = await findLoan(ctx, loan_name);
    if ('ok' in loan) return loan;
    return withCard({ loan_name, debit_account_id: debit.id, settlement_date, settlement_amount }, { lender: loan.lender, debit: debit.label });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.settle_loan', card_kind: 'book',
    lines: lines(
      text('finance.label.loan', p.loan_name),
      text('finance.label.lender', c.lender),
      { label: 'finance.label.remaining_debt_current', ...eur(preview.remaining_debt) },
      // Restschuld und Zins rechnet der Probelauf.
      tpl('finance.label.settlement_sum', Number(preview.interest) > 0 ? 'finance.tpl.settle_with_interest' : 'finance.tpl.plain',
        { value: eur(p.settlement_amount || preview.remaining_debt), interest: eur(preview.interest) }),
      text('finance.label.debit_account', c.debit),
      { label: 'core.label.date', kind: 'date', value: p.settlement_date },
      { kind: 'note', value: 'finance.note.settle_loan_action' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ remaining_debt: r.remaining_debt, interest: r.interest, settlement_tx_id: r.settlement_tx_id }),
});
