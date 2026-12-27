import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

// Nur das neueste Glied je Name. Mehrdeutige Namen meldet erst der Probelauf.
const CURRENT = `SELECT rp.amount, (SELECT a.currency FROM finance.accounts a WHERE a.id = rp.account_id) AS currency, rp.status::text AS rp_status,
    (SELECT COUNT(*)::int FROM finance.transactions t WHERE t.recurring_payment_id = rp.id) AS tx_count,
    (EXISTS (SELECT 1 FROM finance.insurances WHERE recurring_payment_id=rp.id) OR EXISTS (SELECT 1 FROM finance.loans WHERE recurring_payment_id=rp.id) OR EXISTS (SELECT 1 FROM finance.pension WHERE recurring_payment_id=rp.id)
      OR EXISTS (SELECT 1 FROM finance.savings_goals WHERE recurring_payment_id=rp.id) OR EXISTS (SELECT 1 FROM finance.savings_plans WHERE recurring_payment_id=rp.id)) AS owned
  FROM finance.recurring_payments rp WHERE rp.name = $1 AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = rp.id) ORDER BY rp.id LIMIT 1`;
interface Current { amount: string; currency: string; rp_status: string; tx_count: number; owned: boolean }

export default defineWriteTool({
  description: 'Delete a STANDALONE recurring payment (salary, rent, subscription, pension income) that was created BY MISTAKE, or take back its planned change: then only the latest change goes and the payment continues at the old amount (action planned_change_deleted, planned_from, remaining_amount: say so); call again to delete the payment itself. Owned by an entity (insurance/loan/pension/savings goal/savings plan) -> ok:false: use that entity tool (set_/close_) instead. Booked occurrences -> ok:false (void those first). A standing transfer that fills the settlement account of a savings plan or the account of a savings goal is NOT a duplicate of a goal rate - code feeds_savings: keep it; only if the user explicitly says the transfer itself no longer exists at the bank, call again with confirm_feeds_savings=true (to make it the rate of a goal, use tool_create_savings_goal / tool_set_savings_goal with replace_transfer instead). Otherwise relay an ok:false and do NOT retry. Call this tool directly - it shows an approve/decline summary first.',
  fields: {
    recurring_payment_name: { type: 'string', required: true, description: 'Exact name of the standalone recurring payment to delete' },
    confirm_feeds_savings: { type: 'string', description: 'ONLY after the rejection feeds_savings and only if the user explicitly said the transfer no longer exists at the bank: true. Leave EMPTY otherwise.' },
  },
  action: 'the delete_recurring_payment action',
  write: { fn: 'finance.fn_delete_recurring_payment', role: 'finance_rw' },
  async params(i, ctx) {
    const now = await ctx.db.as('finance_rw').one<Current>(CURRENT, [i.recurring_payment_name]);
    return now ? withCard({ ...i }, now)
      : refuse(`No recurring payment named '${i.recurring_payment_name}' exists. List them via postgres_select on finance.active_recurring_payments and finance.upcoming_recurring_payments and ask the user which one is meant.`);
  },
  card: (p, v, now) => {
    // Ob die ganze Zahlung oder nur ihre geplante Änderung geht, entscheidet der Probelauf.
    const planned = v.action === 'planned_change_deleted';
    const day = Number(v.remaining_day ?? 0);
    return {
      title: planned ? 'finance.hitl.delete_planned_change' : 'finance.hitl.delete_recurring_payment', card_kind: 'delete',
      lines: lines(
        text('finance.label.designation', p.recurring_payment_name),
        { label: planned ? 'finance.label.planned' : 'core.label.amount', kind: 'money', value: now.amount, currency: now.currency },
        { label: 'core.label.status', kind: 'enum', value: planned ? v.status : now.rp_status, enum: 'finance.enum.status' },
        !planned && [
          text('finance.label.booked_occurrences', now.tx_count),
          { kind: 'note', value: now.owned ? 'finance.note.delete_rp_owned' : now.tx_count > 0 ? 'finance.note.delete_rp_booked' : 'finance.note.delete_rp_hard' },
        ],
        planned && { kind: 'note', value: 'finance.note.delete_rp_planned', params: { date: { kind: 'date', value: v.planned_from }, amount: { kind: 'money', value: v.remaining_amount, currency: v.currency } } },
        // Hätte die Änderung auch den Tag verlegt, sähe der Betrag allein unverändert aus.
        planned && !!day && { kind: 'note', value: day < 0 ? 'finance.note.delete_rp_planned_day_end' : 'finance.note.delete_rp_planned_day',
          params: { day, end: { kind: 'key', value: day === -2 ? 'finance.value.second_to_last_day_of_month' : 'finance.value.last_day_of_month' } } },
        planned && v.status === 'paused' && { kind: 'note', value: 'finance.note.delete_rp_planned_paused' },
        planned && !!v.last_valid_day && { kind: 'note', value: 'finance.note.delete_rp_planned_ends', params: { date: { kind: 'date', value: v.last_valid_day } } },
        dbLines(v),
      ),
    };
  },
  result: (r) => ({ action: r.action, recurring_payment_id: r.recurring_payment_id, planned_from: r.planned_from ?? '', remaining_amount: r.remaining_amount ?? '' }),
});
