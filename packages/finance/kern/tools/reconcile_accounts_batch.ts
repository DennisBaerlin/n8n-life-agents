import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, CardValue, Json } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, tpl } from '../lib/card_lines.ts';
import { parseJson, refuse } from '../lib/resolve.ts';

interface Row { label: string | null; name: string; currency: string; db_balance: Json; confirmed_value: CardValue; diff: number; skip_count: number; skip_until: string | null; skip_names: Json }

export default defineWriteTool({
  description: 'Reconcile SEVERAL accounts in one go (the monthly Saldo-Abgleich reminder path). Use this when the user sends multiple account balances in one message. One combined approval covers the whole batch and all corrections are booked atomically. Each balance is in that account own currency. Pass accounts as a JSON array string; each item is {"account_name": exact name, "confirmed_balance": signed number, "reconciliation_date": date string (optional, defaults to today; forms as described in the accounts parameter), "notes": optional}. Example: [{"account_name":"Girokonto","confirmed_balance":5230.11},{"account_name":"Bargeld","confirmed_balance":80}].',
  fields: {
    accounts: { type: 'string', required: true, description: 'JSON array string of accounts to reconcile, each {account_name, confirmed_balance (as written in the CURRENT message or from a balances[] entry a tool read from a file, then with its balance_date), reconciliation_date? (YYYY-MM-DD or relative to today exactly as: today, yesterday, tomorrow, in 2 weeks, -3 days, 2 months ago, next friday, last monday (counts as digits: in 1 week, not in a week) - never compute a date yourself), notes?}' },
  },
  action: 'the reconcile_accounts_batch action',
  write: { fn: 'finance.fn_reconcile_accounts', role: 'finance_rw' },
  async params({ accounts }, ctx) {
    const params = { accounts: parseJson(accounts), user_message: ctx.task, chat_id: ctx.chatId };
    const read = await ctx.db.as('finance_rw').fn<{ ok: true; rows: Row[] } | { ok: false; reason: string }>('finance.fn_reconcile_accounts_preview', params);
    return read.ok ? withCard(params, read.rows) : refuse(read.reason);
  },
  card: (_, preview, rows) => ({
    title: 'finance.hitl.reconcile_accounts_batch', card_kind: 'book',
    lines: lines(
      rows.map((r) => tpl(r.label || r.name, Number(r.diff) !== 0 ? 'finance.tpl.reconcile_row_correction' : 'finance.tpl.reconcile_row_nochange', {
        db: { kind: 'money', value: r.db_balance, currency: r.currency }, confirmed: r.confirmed_value, diff: { kind: 'money', value: r.diff, currency: r.currency },
      })),
      rows.filter((r) => Number(r.skip_count) > 0).map((r): CardLine => (
        { kind: 'note', value: 'finance.note.reconcile_closes_due_account', params: { name: r.label || r.name, names: r.skip_names, date: { kind: 'date', value: r.skip_until } } })),
      dbLines(preview),
    ),
  }),
  result: (r) => ({ count: r.count, results: r.results }),
});
