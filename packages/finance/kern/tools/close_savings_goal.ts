import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Goal { hit_count: number; target_amount: string | null; target_date: string | null; status: string | null; reserve: string }

export default defineWriteTool({
  description: 'Close a savings goal with a clear OUTCOME (reached is not the same as spent). outcome="completed" = the reserve was SPENT (e.g. the car was bought) and the goal is fulfilled; this is only allowed when the reserve is ~0 (already withdrawn) - otherwise it returns ok:false asking you to withdraw/spend first (set force=true only if the user explicitly confirms closing despite a remaining balance). outcome="cancelled" (the default) = the goal is abandoned; its allocations are freed (the tagged bookings are untagged so the money becomes reassignable, the depot reserve is released, history is kept) - offer to reassign the freed amount to another goal. Smart-close: a goal with NO booked movements is Hard-DELETEd; movements exist -> Soft-Close. The holdings/shares ALWAYS stay (only the goal allocation is released). To only stop contributions while keeping a reached goal full, use tool_set_savings_goal with stop_funders. Call this tool directly - it shows an approve/decline summary first. Required: savings_goal_name. Optional: outcome, force.',
  fields: {
    savings_goal_name: { type: 'string', required: true, description: 'Exact name of the savings goal to close/remove' },
    outcome: { type: 'string', description: 'completed (the reserve was spent, goal fulfilled - only with reserve ~0) or cancelled (the goal is abandoned, allocations freed). Defaults to cancelled.' },
    force: { type: 'string', description: 'Set to true ONLY when the user explicitly confirms completing the goal despite a remaining unspent reserve. Omit otherwise.' },
  },
  action: 'the close_savings_goal action',
  write: { fn: 'finance.fn_close_savings_goal', role: 'finance_rw' },
  async params({ savings_goal_name, outcome, force }, ctx) {
    // Dieselbe Auflösung wie in der fn: das laufende Ziel vor einem alten gleichen Namens. Mehrere Treffer lehnt erst der Probelauf ab, mit den Kandidaten.
    const goal = (await ctx.db.as('finance_rw').one<Goal>(
      `SELECT r.hit_count, g.target_amount, g.target_date::text AS target_date, g.status::text AS status,
              COALESCE((SELECT current_amount FROM finance.savings_goal_progress p WHERE p.id = g.id), 0) AS reserve
         FROM finance.fn_resolve_savings_goal($1, NULL) r LEFT JOIN finance.savings_goals g ON g.id = r.id`, [savings_goal_name]))!;
    return goal.hit_count ? withCard({ savings_goal_name, outcome, force }, goal)
      : refuse(`No savings goal named '${savings_goal_name}' exists. List them via postgres_select on finance.savings_goal_progress and ask the user which one is meant.`);
  },
  card(p, preview, goal) {
    // Beides aus dem Probelauf: Die fn liest auch "Completed" als erledigt.
    const done = preview.status === 'completed';
    const kept = preview.action === 'closed';
    return {
      title: 'finance.hitl.close_savings_goal', card_kind: done || kept ? 'end' : 'delete',
      title_params: { title: { kind: 'key', value: done ? 'finance.hitl.close_savings_goal_completed' : kept ? 'finance.hitl.close_savings_goal_cancelled' : 'finance.hitl.close_savings_goal_deleted' } },
      lines: lines(
        text('finance.label.savings_goal', p.savings_goal_name),
        { label: 'finance.label.target_amount', ...eur(goal.target_amount) },
        { label: 'finance.label.target_date', kind: 'date', value: goal.target_date },
        { label: 'core.label.status', kind: 'enum', value: goal.status, enum: 'finance.enum.status' },
        { label: 'finance.label.reserve_balance', ...eur(goal.reserve) },
        text('finance.label.booked_movements', preview.tx_count as number),
        { kind: 'note', value: done ? (Number(goal.reserve) > 0.01 ? 'finance.note.close_goal_reserve_left' : 'finance.note.close_goal_done') : kept ? 'finance.note.close_goal_cancel' : 'finance.note.close_goal_delete' },
        dbLines(preview)),
    };
  },
  result: (r) => ({ action: r.action, status: r.status, tx_count: r.tx_count }),
});
