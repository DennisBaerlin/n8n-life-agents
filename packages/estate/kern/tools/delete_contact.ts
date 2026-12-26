import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findOwned, OWNER_PERSON } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a key contact from the register. Identify it by name (+ role/owner_person if ambiguous).',
  fields: {
    name: { type: 'string', required: true, description: 'Contact name to identify it' },
    role: { type: 'string', description: 'Optional role filter to disambiguate' },
    owner_person: { type: 'string', description: OWNER_PERSON },
  },
  action: 'the delete_contact action',
  write: { fn: 'estate.fn_delete_contact', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOwned(ctx, 'contact', i.name, i.role, i.owner_person, { what: 'contact', ask: 'Ask which one (add the role or whose it is as owner_person), or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, name: i.name, role: i.role, owner_person_id: hit.ownerId }, hit.ownerName);
  },
  card: (p, _preview, owner) => ({
    title: 'estate.hitl.delete_contact', card_kind: 'delete',
    lines: [
      textLine('estate.label.contact', p.name),
      personLine('core.label.person', owner, 'estate.value.household'),
      enumLine('estate.label.role', 'estate.enum.contact_role', p.role, true),
      { kind: 'note', value: 'estate.note.entry_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, contact_id: r.contact_id }),
});
