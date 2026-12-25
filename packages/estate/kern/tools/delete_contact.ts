import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a key contact from the register. Identify it by name (add role to disambiguate).',
  fields: {
    name: { type: 'string', required: true, description: 'Contact name to identify it' },
    role: { type: 'string', description: 'Optional role filter to disambiguate' },
  },
  action: 'the delete_contact action',
  write: { fn: 'estate.fn_delete_contact', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOne(ctx, 'contact', i.name, i.role, { what: 'contact', ask: 'Ask which one (add the role), or check the name.' });
    if ('ok' in hit) return hit;
    return { chat_id: ctx.chatId, name: i.name, role: i.role };
  },
  card: (p) => ({
    title: 'estate.hitl.delete_contact', card_kind: 'delete',
    lines: [
      textLine('estate.label.contact', p.name),
      enumLine('estate.label.role', 'estate.enum.contact_role', p.role, true),
      { kind: 'note', value: 'estate.note.entry_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, contact_id: r.contact_id }),
});
