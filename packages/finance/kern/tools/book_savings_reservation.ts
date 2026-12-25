import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { ambiguous, refuse } from '../lib/resolve.ts';
import type { Account, Hit } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Earmark money that ALREADY LIES on an account for a savings goal - no money moves ("the 3000 EUR on my Tagesgeld are for the trip", "reserve 5000 EUR of my depot for the car"). Works on cash/Tagesgeld, fixed-deposit, P2P and depot accounts. This is NOT a movement (an extra deposit/withdrawal between accounts uses tool_book_savings_goal_transfer; the monthly rate comes with tool_create_savings_goal). The amount is the ABSOLUTE total the user wants earmarked on this account for this goal; money already paid into the goal on that account counts toward it, the tool computes the change and appends one journal entry, so the goal progress moves. A goal needed within 5 years with more depot money than advised: the card shows the price risk with a Take the risk button - just call the tool, do not argue beforehand. Amount currency: the account currency for a cash/fixed-deposit/P2P account, EUR for a depot (its market value is only the coverage check). Rejection insufficient_free_balance = the account does not have that much money that is not yet earmarked for goals (the reason names the free amount) - tell the user, do not retry with another number on your own. Required: savings_goal_name, account_name, amount.',
  fields: {
    savings_goal_name: { type: 'string', required: true, description: 'Exact name of the savings goal the money belongs to' },
    account_name: { type: 'string', required: true, description: 'Exact name of the account the money lies on (cash/Tagesgeld, fixed deposit, P2P or depot)' },
    amount: { type: 'number', required: true, description: 'The ABSOLUTE amount earmarked on this account for this goal, exactly as the user states it (0 releases the earmark); the tool derives the change.' },
  },
  action: 'the book_savings_reservation action',
  write: { fn: 'finance.fn_book_savings_reservation', role: 'finance_rw' },
  async params({ savings_goal_name, account_name, amount }, ctx) {
    const db = ctx.db.as('finance_rw');
    const goal = (await db.one<Hit>('SELECT id, hit_count, candidates FROM finance.fn_resolve_savings_goal($1, TRUE)', [savings_goal_name]))!;
    if (goal.hit_count !== 1) return ambiguous('Savings goal', savings_goal_name, goal, 'Ask the user which exact goal.');
    const account = (await db.one<Account & { currency: string | null; is_depot: boolean | null }>(
      `SELECT r.id, r.hit_count, r.candidates, r.label, a.currency, (a.account_type IN ('stocks_depot','crypto_depot')) AS is_depot
         FROM finance.fn_resolve_account($1, finance.fn_goal_earmark_account_types()::text[]) r LEFT JOIN finance.accounts a ON a.id = r.id`, [account_name]))!;
    if (account.hit_count !== 1) {
      return refuse(`Account '${account_name}' resolves to ${account.hit_count} matches among cash, fixed-deposit, P2P and depot accounts. Candidates: ${JSON.stringify(account.candidates)}. Ask the user which exact account.`);
    }
    return withCard({ chat_id: ctx.chatId, savings_goal_id: goal.id, account_id: account.id, amount },
      { goal: savings_goal_name, account: account.label, currency: account.currency, depot: account.is_depot });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.book_savings_reservation', card_kind: 'book', approve_key: preview.card_approve_key as string | undefined,
    lines: lines(
      text('finance.label.savings_goal', c.goal),
      text('finance.label.account', c.account),
      // Im Depot zählt die Zuordnung in Euro, sonst in der Währung des Kontos.
      { label: 'finance.label.reserved_amount', kind: 'money', value: p.amount, currency: c.depot ? 'EUR' : c.currency ?? undefined },
      { kind: 'note', value: c.depot ? 'finance.note.reserve_fixed' : 'finance.note.earmark_balance' },
      dbLines(preview),
    ),
  }),
  result(r) {
    const risk = r.depot_risk as { reminder_month?: string | null } | undefined;
    const reached = r.savings_goal_reached as { note?: string } | undefined;
    return { depot_risk_recorded: !!risk, depot_risk_reminder_month: risk?.reminder_month || '', entry_id: r.entry_id, delta: r.delta, reserved: r.reserved, current_amount: r.current_amount,
      free_balance: r.free_balance, market_value: r.market_value, shortfall: r.shortfall, savings_goal_reached: reached?.note || '' };
  },
});
