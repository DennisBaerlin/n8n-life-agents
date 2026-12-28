import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Tx { amount: string; day: string; category: string; description: string | null; account: string; currency: string; leg_count: number }

export default defineWriteTool({
  description: 'Undo/void a wrongly booked transaction by HARD-DELETE (balances, holding shares/avg and the loan Restschuld recompute automatically from the remaining rows). Identify it by transaction_id: if the user names the booking number, call this tool with it directly (an unknown number comes back as ok:false, do not look it up first); otherwise first postgres_select the relevant recent transactions (e.g. SELECT id, transaction_date, amount, category, description FROM finance.transactions WHERE account_id = ... ORDER BY transaction_date DESC, id DESC) and pick the exact id - NEVER guess by description (several can share a Verwendungszweck). For "undo what I just did", read the most recent transaction(s) and void them. MULTI-LEG events (a transfer = two legs, a loan disbursement/payment = pair, a position takeover = buy + counter-booking, an imported purchase history = all its dated purchases) are booked as a GROUP and share a group_id; voiding ANY one leg removes the whole group. Before voiding one purchase of an imported purchase history, tell the user that the whole takeover of that position is removed; to fix one purchase price or the unit count of a taken-over position use tool_replace_holding_lots instead (one approval, atomic; never void first and then re-enter). The holding row stays (shares 0), so later dividends still work. Returns ok:false if voiding would make a depot holding go negative (a later sell depends on this buy) - void the later sell first. A reconciliation correction booking is never voided: code=reconciliation_booking, offer what the reason says. RESULT: accounts[{account_id, name, balance, change}] (change = database delta of that account) and holdings[{holding_id, symbol, shares, avg_purchase_price}] - tell the user only these numbers and never infer a credit or debit yourself (a takeover or a trade with a balance_offset is removed with its counter-booking: change 0). Input: transaction_id (integer, taken from postgres_select).',
  fields: {
    transaction_id: { type: 'string', required: true, description: 'Integer id of the transaction to void (from postgres_select on finance.transactions). Multi-leg events (transfer/loan) are removed as a whole group automatically.' },
  },
  action: 'the void_transaction action',
  write: { fn: 'finance.fn_void_transaction', role: 'finance_rw' },
  async params({ transaction_id }, ctx) {
    // leg_count: Umbuchung, Kreditrate und Übernahme gehen immer als Ganzes; alte Kreditbuchungen ohne Gruppe erkennt die fn am Tag.
    const tx = await ctx.db.as('finance_rw').one<Tx>(
      `SELECT t.amount, t.transaction_date::text AS day, t.category::text AS category, t.description, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account, a.currency,
              (CASE WHEN t.group_id IS NOT NULL THEN (SELECT count(*) FROM finance.transactions x WHERE x.group_id = t.group_id)
                    WHEN t.loan_id IS NOT NULL THEN (SELECT count(*) FROM finance.transactions x WHERE x.loan_id = t.loan_id AND x.transaction_date = t.transaction_date) ELSE 1 END)::int AS leg_count
         FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id WHERE t.id = $1::int`, [transaction_id]);
    if (!tx) return refuse(`Transaction ${transaction_id} does not exist. Look up the transaction id via postgres_select on finance.transactions and ask the user which booking to void.`);
    return withCard({ transaction_id }, tx);
  },
  card: (_p, preview, tx) => ({
    title: 'finance.hitl.void_transaction', card_kind: 'delete',
    lines: lines(
      text('finance.label.account', tx.account),
      { label: 'core.label.date', kind: 'date', value: tx.day },
      { label: 'core.label.amount', kind: 'money', value: tx.amount, currency: tx.currency },
      { label: 'finance.label.category', kind: 'enum', value: tx.category, enum: 'finance.enum.category' },
      text('finance.label.purpose_text', tx.description),
      tx.leg_count > 1 && tpl('finance.label.hint', 'finance.tpl.void_group', { count: tx.leg_count }),
      { kind: 'note', value: 'finance.note.void_warning' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ deleted_count: r.deleted_count, accounts: r.accounts, holdings: r.holdings, reverted_loans: r.reverted_loans, reverted_real_estate: r.reverted_real_estate }),
});
