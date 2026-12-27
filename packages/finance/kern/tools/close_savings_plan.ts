import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Plan { symbol: string; security_name: string; status: string; amount: string; currency: string }

export default defineWriteTool({
  description: 'Close a savings plan permanently. Smart-close guard based on execution history: no executions booked -> Hard-DELETE (plan + recurring payment removed completely, Karteileiche cleanup); executions exist -> Soft-Close (recurring payment ends today, plan status=paused, history preserved). Call this tool directly — the tool reads the execution count and shows the user a precise approval summary before acting. Input: savings_plan_name.',
  fields: {
    savings_plan_name: { type: 'string', required: true, description: 'Exact name of the savings plan to close' },
  },
  action: 'the close_savings_plan action',
  write: { fn: 'finance.fn_close_savings_plan', role: 'finance_rw' },
  async params({ savings_plan_name }, ctx) {
    const plan = await ctx.db.as('finance_rw').one<Plan>(
      `SELECT sp.symbol, sp.security_name, sp.status::text AS status, ABS(rp.amount) AS amount,
              (SELECT a.currency FROM finance.accounts a WHERE a.id = rp.account_id) AS currency
         FROM finance.savings_plans sp JOIN finance.recurring_payments rp ON rp.id = sp.recurring_payment_id
        WHERE sp.name ILIKE $1 LIMIT 1`, [savings_plan_name]);
    return plan ? withCard({ savings_plan_name }, plan)
      : refuse(`No savings plan named '${savings_plan_name}' exists. List them via postgres_select on finance.savings_plans and ask the user which one is meant.`);
  },
  card(p, preview, plan) {
    // Mit gebuchten Ausführungen beendet die fn, sonst löscht sie.
    const kept = preview.action === 'closed';
    return {
      title: 'finance.hitl.close_savings_plan', card_kind: kept ? 'end' : 'delete',
      title_params: { title: { kind: 'key', value: kept ? 'finance.hitl.close_savings_plan_close' : 'finance.hitl.close_savings_plan_delete' } },
      lines: lines(
        text('finance.label.plan', p.savings_plan_name),
        tpl('finance.label.security', plan.security_name ? 'finance.tpl.symbol_name' : 'finance.tpl.plain', { symbol: plan.symbol, name: plan.security_name, value: plan.symbol }),
        { label: 'finance.label.monthly_amount', kind: 'money', value: plan.amount, currency: plan.currency },
        { label: 'core.label.status', kind: 'enum', value: plan.status, enum: 'finance.enum.status' },
        text('finance.label.booked_executions', preview.tx_count as number),
        { kind: 'note', value: kept ? 'finance.note.close_plan_soft' : 'finance.note.close_plan_hard' },
        dbLines(preview)),
    };
  },
  result: (r) => ({ action: r.action, tx_count: r.tx_count }),
});
