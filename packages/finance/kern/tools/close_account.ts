import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, lines, opt, text } from '../lib/card_lines.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Close an account permanently — sets status to \'closed\'. After closing the DB trigger blocks any new transactions on this account forever. Call this tool directly — do NOT ask the user for text confirmation yourself first. The tool internally reads the current balance and presents a full approval summary (balance, account type, closure date, ACHTUNG irreversibility warning) to the user via approve/decline buttons. The user confirms or declines via button — no free-text round-trip needed. BLOCKER CHECK: the tool checks before the approval card whether the account can be closed and returns ok:false with a reason if it still holds a balance, is the settlement account of an active depot, holds depot positions or an active savings plan, is used by a loan, or still has running/paused recurring payments as source or target. Relay the reason and the concrete next step (transfer the balance out, end or move the recurring payments, close/re-link the depot) - do not retry. Inputs: account_name; optional closure_date (empty = today) and notes (reason for closing).',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account to close' },
    closure_date: { type: 'string', description: `Closing date (${DATE_HINT}), only if the user names a date (empty = today)` },
    notes: { type: 'string', description: 'Optional reason for closing (e.g. "switched to Testbroker")' },
  },
  action: 'the close_account action',
  write: { fn: 'finance.fn_close_account', role: 'finance_rw' },
  async params({ account_name, closure_date, notes }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    // Dieselbe Prüfung macht die fn; hier steht sie, damit die Absage wie in n8n ohne Code und Kandidaten kommt.
    const now = (await ctx.db.as('finance_rw').one<{ blocked: string | null; account_type: string; balance: string | null }>(
      `SELECT finance.fn_get_account_close_blockers(a.id)->>'reason' AS blocked, a.account_type::text AS account_type, b.balance
         FROM finance.accounts a LEFT JOIN finance.account_balances b ON b.account_id = a.id WHERE a.id = $1`, [account.id]))!;
    if (now.blocked) return refuse(now.blocked);
    return withCard({ account_id: account.id, closure_date, notes }, { label: account.label, currency: account.currency, ...now });
  },
  card(p, preview, c) {
    const fee = preview.fee_ended as JsonObject | undefined;
    return {
      title: 'finance.hitl.close_account', card_kind: 'end',
      lines: lines(
        text('finance.label.account', c.label),
        { label: 'core.label.type', kind: 'enum', value: c.account_type, enum: 'finance.enum.account_type' },
        { label: 'finance.label.current_balance', kind: 'money', value: c.balance, currency: c.currency ?? undefined },
        { label: 'finance.label.closing_date', kind: 'date', value: p.closure_date },
        opt('core.label.note', p.notes),
        { kind: 'note', value: 'finance.note.close_account_warning' },
        fee && { kind: 'note', value: 'finance.hitl.line.close_fee_ends', params: { name: fee.name as string, date: { kind: 'date', value: p.closure_date } } },
        dbLines(preview)),
    };
  },
  result: (r) => ({ account_id: r.account_id, status: r.status }),
});
