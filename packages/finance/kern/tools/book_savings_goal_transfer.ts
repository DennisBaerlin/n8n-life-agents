import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, text } from '../lib/card_lines.ts';
import { ambiguous } from '../lib/resolve.ts';
import type { Hit } from '../lib/resolve.ts';

// Konten, Währungen und Tag setzt die fn ein; reassign bucht nichts und nennt darum keinen Tag.
interface Effective {
  from_currency?: string; to_currency?: string; from_account_label?: string; to_account_label?: string; to_amount?: number; transaction_date?: string; rate_pot_name?: string; rate_pot_label?: string;
}

export default defineWriteTool({
  description: 'Move money in relation to a savings goal — the ONE tool for an EXTRA one-off deposit into a goal, a withdrawal from it ("used the savings elsewhere"), or relocating a goal\'s reserve between the user\'s own accounts. This is NOT the monthly savings rate (that is created with tool_create_savings_goal). Every movement is physically a transfer between two of the user\'s cash/Tagesgeld, fixed-deposit or P2P accounts (money already earmarked for the goal on an account counts as the goal\'s money there); the direction decides which leg(s) get tagged to the goal, so the goal progress moves correctly. Pass only the accounts the user names: the tool fills the rest from the goal\'s reserve account (deposit: to = reserve, from = the savings-rate funding account; withdrawal/relocate: from = reserve) and the approval card shows both. Required: savings_goal_name, amount, direction. Rejections (no card, reason tells the next step): not_reserve = neither account belongs to the goal\'s reserve; insufficient_share = less of the goal\'s money on the source account than the amount; use_relocate = deposit: the source account already holds money of the goal, say how much is free (available) and ask whether to deposit at most that, use another account or relocate, never relocate on your own; withdrawal: the target account belongs to the goal, so it is a relocate; missing_from/missing_to/no_reserve = ask the user for that account; depot_not_allowed = into a depot only with direction reassign; not_found/ambiguous = ask which account (candidates). MOVE A SAVINGS GOAL ("I want to move my savings goal", "move goal X to my depot"): direction reassign moves only the goal\'s ASSIGNMENT to another account, no money is transferred - also into a depot (its market value covers it; a shortfall shows on the card). amount may stay empty = the whole share on the source account, and the source may stay empty when the money lies on one account (several -> missing_from with candidates). A goal needed within 5 years may go into a depot too: the card itself shows the price risk with a Take the risk button - do not argue beforehand, just call the tool. If the user cancels such a card (outcome declined, not expired), offer ONCE exactly the amount headroom_eur_whole from SELECT headroom_eur_whole FROM finance.fn_savings_goal_derisk_status() WHERE name = (the goal name) as the part that fits the advice, or ask whether everything stays where it is (never compute it, never offer headroom_eur; source account in a foreign currency: only ask whether everything stays there); an expired card (outcome expired): offer nothing. Rejections: no_price = the depot lacks a price; insufficient_free_balance = the destination cash account has too little unassigned money. Undo = reassign back. A rejection whose reason says the date lies in the starting balance of an account: nothing was booked; tell the user the account, its date and the next step the reason names, and never retry with another date on your own.',
  fields: {
    savings_goal_name: { type: 'string', required: true, description: 'Name of the savings goal this movement belongs to, as the user says it' },
    from_account_name: { type: 'string', description: 'SOURCE account (money leaves here), only if the user names it (empty = derived from the goal)' },
    to_account_name: { type: 'string', description: 'DESTINATION account (money arrives here), only if the user names it (empty = derived from the goal; required for a withdrawal, relocate or reassign the user describes)' },
    amount: { type: 'string', description: 'Amount moved, in the source account currency (positive magnitude). Required except for reassign, where empty = the whole share on the source account' },
    direction: { type: 'string', required: true, description: 'One of: deposit (put money INTO the goal), withdrawal (take money OUT of the goal), relocate (move money of the goal from one own account to another - total progress stays the same; moving all of it makes the new account the reserve of the goal), reassign (move only the assignment of the goal to another account incl. a depot, no money is transferred)' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
    purpose: { type: 'string', description: 'Optional free-text note for the booking' },
    to_amount: { type: 'string', description: 'Only for a cross-currency move: the amount that ARRIVES in the destination account, in its currency' },
  },
  action: 'the book_savings_goal_transfer action',
  write: { fn: 'finance.fn_book_savings_goal_transfer', role: 'finance_rw' },
  async params({ savings_goal_name, ...entry }, ctx) {
    const goal = (await ctx.db.as('finance_rw').one<Hit>('SELECT id, hit_count, candidates FROM finance.fn_resolve_savings_goal($1, TRUE)', [savings_goal_name]))!;
    if (goal.hit_count !== 1) return ambiguous('Savings goal', savings_goal_name, goal, 'Ask the user which exact goal.');
    return withCard({ ...entry, chat_id: ctx.chatId, savings_goal_id: goal.id }, savings_goal_name);
  },
  card: (p, preview, goal) => {
    const effective = preview.effective as Effective;
    const booked = p.direction !== 'reassign';
    return {
      title: 'finance.hitl.book_savings_goal_transfer', card_kind: 'book', approve_key: preview.card_approve_key as string | undefined,
      lines: lines(
        text('finance.label.savings_goal', goal),
        { label: 'finance.label.kind', kind: 'enum', value: p.direction, enum: 'finance.enum.savings_move' },
        { label: 'core.label.amount', kind: 'money', value: preview.amount || p.amount, currency: effective.from_currency },
        booked && !!effective.to_amount && { label: 'finance.label.target_amount_after', kind: 'money', value: effective.to_amount, currency: effective.to_currency },
        text('finance.label.from', effective.from_account_label),
        text('finance.label.to', effective.to_account_label),
        booked && { label: 'core.label.date', kind: 'date', value: effective.transaction_date },
        !!p.purpose && text('finance.label.purpose', p.purpose),
        Number(preview.shortfall) > 0 && { kind: 'note', value: 'finance.note.depot_shortfall', params: { amount: eur(preview.shortfall) } },
        !booked && { kind: 'note', value: 'finance.note.reassign_no_money' },
        !!effective.rate_pot_name && { kind: 'note', value: 'finance.note.rate_continues', params: { pot: effective.rate_pot_label } },
        dbLines(preview),
      ),
    };
  },
  result: (r) => {
    const risk = r.depot_risk as { reminder_month?: string | null } | undefined;
    return {
      depot_risk_recorded: !!risk, depot_risk_reminder_month: risk?.reminder_month || '', debit_tx_id: r.debit_tx_id, credit_tx_id: r.credit_tx_id, current_amount: r.current_amount, from_balance: r.from_balance,
      to_balance: r.to_balance, from_share: r.from_share, to_share: r.to_share, shortfall: r.shortfall, savings_goal_reached: (r.savings_goal_reached as JsonObject | undefined)?.note ?? '',
    };
  },
});
