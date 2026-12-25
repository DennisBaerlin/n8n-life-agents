import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Account { hits: number | null; label: string; account_type: string; bank: string | null; currency: string; status: string; balance: string }

export default defineWriteTool({
  description: 'Delete an account that was created BY MISTAKE. Hard-DELETE only when it is completely unused; if ANY transaction, holding, recurring payment, insurance, savings-goal allocation, savings plan, loan or depot-settlement link references it the tool returns ok:false (relay that and do NOT retry). For a real account that simply should no longer be used, use tool_close_account instead (soft-close). Call this tool directly - it shows an approve/decline summary first. Input: account_name.',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account to delete' },
  },
  action: 'the delete_account action',
  write: { fn: 'finance.fn_delete_account', role: 'finance_rw' },
  async params(i, ctx) {
    // Derselbe Auflöser wie die fn, auch geschlossene Konten. Mehrdeutige Namen meldet der Probelauf, mit Kandidaten.
    const account = (await ctx.db.as('finance_rw').one<Account>(
      `SELECT CASE WHEN r.hit_count > 0 THEN r.hit_count END AS hits, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label, a.account_type::text AS account_type,
              a.bank, a.currency, a.status::text AS status, COALESCE(bal.balance,0) AS balance
         FROM finance.fn_resolve_account($1, NULL, FALSE) r
         LEFT JOIN finance.accounts a ON a.id = r.id LEFT JOIN finance.account_balances bal ON bal.account_id = a.id`, [i.account_name]))!;
    if (account.hits === null) return refuse(`No account named '${i.account_name}' exists. List them via postgres_select on finance.account_overview and ask the user which one is meant.`);
    return withCard({ account_name: i.account_name }, account);
  },
  card: (_p, v, account) => ({
    title: 'finance.hitl.delete_account', card_kind: 'delete',
    lines: lines(
      text('finance.label.account', account.label),
      { label: 'core.label.type', kind: 'enum', value: account.account_type, enum: 'finance.enum.account_type' },
      text('finance.label.bank', account.bank),
      { label: 'finance.label.balance', kind: 'money', value: account.balance, currency: account.currency },
      { label: 'core.label.status', kind: 'enum', value: account.status, enum: 'finance.enum.status' },
      { kind: 'note', value: 'finance.note.delete_account_hard' },
      dbLines(v)),
  }),
  result: (r) => ({ action: r.action, account_id: r.account_id }),
});
