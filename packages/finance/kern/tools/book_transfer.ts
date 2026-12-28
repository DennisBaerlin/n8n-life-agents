import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { oneAccount } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Move money between TWO of the user\'s OWN accounts. Creates two transactions (debit + credit). ONLY for own-account-to-own-account moves - for money going to or coming from an EXTERNAL party that is not one of the user\'s accounts, use tool_book_transaction instead. CROSS-CURRENCY: if the two accounts use DIFFERENT currencies (e.g. a EUR account and a USD account), the legs have different native amounts - you MUST also pass to_amount (the exact amount that ARRIVES in the destination account, in the destination currency). The user states/confirms BOTH amounts; never invent a rate. For same-currency transfers omit to_amount. Inputs: from_account_name, to_account_name, amount (amount LEAVING the source, in the source currency, positive), to_amount (only for cross-currency: amount ARRIVING in the destination currency), transaction_date (optional, see its parameter), purpose (optional). A rejection whose reason says the date lies in the starting balance of an account: nothing was booked; tell the user the account, its date and the next step the reason names, and never retry with another date on your own.',
  fields: {
    from_account_name: { type: 'string', required: true, description: 'Source account name (exact)' },
    to_account_name: { type: 'string', required: true, description: 'Destination account name (exact)' },
    amount: { type: 'number', required: true, description: 'Amount leaving the source account, in the SOURCE currency (positive)' },
    to_amount: { type: 'string', description: 'ONLY for cross-currency transfers: amount arriving in the destination account, in the DESTINATION currency (positive). Omit when both accounts use the same currency.' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
    purpose: { type: 'string', description: 'Optional Verwendungszweck / free-text note; leave empty for an auto-generated description' },
  },
  action: 'the book_transfer action',
  write: { fn: 'finance.fn_book_transfer', role: 'finance_rw' },
  async params(entry, ctx) {
    const ask = 'Ask the user which exact account.';
    const from = await oneAccount(ctx, entry.from_account_name, { what: 'Source account', ask });
    if ('ok' in from) return from;
    const to = await oneAccount(ctx, entry.to_account_name, { what: 'Target account', ask });
    if ('ok' in to) return to;
    return withCard({ ...entry, chat_id: ctx.chatId, from_account_id: from.id, to_account_id: to.id }, { from, to });
  },
  card: (p, preview, { from, to }) => {
    // Nicht p.to_amount: Bei gleicher Währung darf das Modell ihn nennen, gutgeschrieben wird trotzdem amount.
    const arrives = (preview.effective as JsonObject).to_amount;
    return {
      title: 'finance.hitl.book_transfer', card_kind: 'book',
      lines: lines(
        text('finance.label.from', from.label),
        text('finance.label.to', to.label),
        { label: 'finance.label.amount_from', kind: 'money', value: p.amount, currency: from.currency ?? undefined },
        !!arrives && { label: 'finance.label.target_amount_after', kind: 'money', value: arrives, currency: to.currency ?? undefined },
        text('finance.label.purpose', p.purpose),
        { label: 'core.label.date', kind: 'date', value: p.transaction_date },
        { kind: 'note', value: 'finance.note.transfer_entered_only' },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    debit_tx_id: r.debit_tx_id, credit_tx_id: r.credit_tx_id, from_balance: r.from_balance, to_balance: r.to_balance, fx_rate: r.fx_rate,
    reserve_breach: (r.reserve_breach as JsonObject | undefined)?.note ?? '',
  }),
});
