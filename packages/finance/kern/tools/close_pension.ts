import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Pension { hits: number | null; pension_type: string; provider: string | null; status: string; statements: number }

export default defineWriteTool({
  description: 'Close/remove a retirement provision (Altersvorsorge). Smart-close guard: NO contributions booked and no statements stored -> Hard-DELETE (provision + any linked recurring contribution removed completely); contributions or statements exist -> Soft-Close (status=paused, the linked monthly contribution ended, history preserved). Use to remove a wrongly-created provision OR wind down a real one. To only change its value/status/details WITHOUT removing it, use tool_set_pension. Call this tool directly - it shows an approve/decline summary first. Input: pension_name.',
  fields: {
    pension_name: { type: 'string', required: true, description: 'Exact name of the pension/provision to close/remove' },
  },
  action: 'the close_pension action',
  write: { fn: 'finance.fn_close_pension', role: 'finance_rw' },
  async params({ pension_name }, ctx) {
    // Mehrdeutige Namen meldet der Probelauf, mit Kandidaten.
    const pension = (await ctx.db.as('finance_rw').one<Pension>(
      `SELECT CASE WHEN r.hit_count > 0 THEN r.hit_count END AS hits, p.pension_type::text AS pension_type, p.provider, p.status::text AS status,
              (SELECT COUNT(*)::int FROM finance.pension_statements s WHERE s.pension_id = p.id) AS statements
         FROM finance.fn_resolve_pension($1, FALSE) r LEFT JOIN finance.pension p ON p.id = r.id`, [pension_name]))!;
    return pension.hits !== null ? withCard({ pension_name }, pension)
      : refuse(`No pension named '${pension_name}' exists. List the pensions via postgres_select on finance.pension and ask the user which one to close.`);
  },
  card(p, preview, pension) {
    // Mit gebuchten Beiträgen oder Bescheiden beendet die fn, sonst löscht sie.
    const kept = preview.action === 'closed';
    return {
      title: 'finance.hitl.close_pension', card_kind: kept ? 'end' : 'delete',
      title_params: { title: { kind: 'key', value: kept ? 'finance.hitl.close_pension_close' : 'finance.hitl.close_pension_delete' } },
      lines: lines(
        text('finance.label.provision', p.pension_name),
        { label: 'core.label.type', kind: 'enum', value: pension.pension_type, enum: 'finance.enum.pension_type' },
        text('finance.label.provider', pension.provider),
        { label: 'core.label.status', kind: 'enum', value: pension.status, enum: 'finance.enum.status' },
        text('finance.label.booked_contributions', preview.tx_count as number),
        pension.statements > 0 && text('finance.label.pension_statements', pension.statements),
        { kind: 'note', value: kept ? 'finance.note.close_pension_soft' : 'finance.note.close_pension_hard' },
        dbLines(preview)),
    };
  },
  result: (r) => ({ action: r.action, tx_count: r.tx_count }),
});
