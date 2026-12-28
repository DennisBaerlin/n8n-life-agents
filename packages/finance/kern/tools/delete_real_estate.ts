import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, owner, text } from '../lib/card_lines.ts';
import { findProperty } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Delete a real-estate asset that was created BY MISTAKE. Hard-DELETE only when it has NO linked loans; if a loan references the property the tool returns ok:false (pay off / unlink the loan first) - relay that to the user and do NOT retry. There is no soft-close here: to record an actual SALE use tool_sell_real_estate instead. Call this tool directly - it shows an approve/decline summary (incl. the linked-loan count) first. Input: real_estate_name.',
  fields: {
    real_estate_name: { type: 'string', required: true, description: 'Exact name of the property to delete' },
  },
  action: 'the delete_real_estate action',
  write: { fn: 'finance.fn_delete_real_estate', role: 'finance_rw' },
  async params(i, ctx) {
    const property = await findProperty(ctx, i.real_estate_name);
    return 'ok' in property ? property : withCard({ real_estate_name: i.real_estate_name }, property);
  },
  card: (p, v, property) => ({
    title: 'finance.hitl.delete_real_estate', card_kind: 'delete',
    lines: lines(
      text('finance.label.real_estate', p.real_estate_name),
      { label: 'finance.label.value', ...eur(property.current_value) },
      owner('finance.label.owner', property.owner),
      { label: 'core.label.status', kind: 'enum', value: property.re_status, enum: 'finance.enum.status' },
      { kind: 'note', value: 'finance.note.delete_re_hard' },
      dbLines(v)),
  }),
  result: (r) => ({ action: r.action, real_estate_id: r.real_estate_id }),
});
