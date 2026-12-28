import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findOwned, OWNER_PERSON } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Change an existing key contact (partial update). Identify it by name (+ role/owner_person if ambiguous). Rename via new_name.',
  fields: {
    name: { type: 'string', required: true, description: 'Current contact name to identify it' },
    role: { type: 'string', description: 'Optional role filter to disambiguate' },
    owner_person: { type: 'string', description: OWNER_PERSON },
    new_name: { type: 'string', description: 'New name (rename)' },
    new_role: { type: 'string', description: 'New role' },
    organization: { type: 'string', description: 'Firm/organisation' },
    phone: { type: 'string', description: 'Phone number' },
    email: { type: 'string', description: 'E-mail address' },
    address: { type: 'string', description: 'Postal address' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the set_contact action',
  write: { fn: 'estate.fn_set_contact', role: 'estate_rw' },
  async params({ name, role, owner_person, ...change }, ctx) {
    const hit = await findOwned(ctx, 'contact', name, role, owner_person, { what: 'contact', ask: 'Ask which one (add the role or whose it is as owner_person), or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, contact_id: hit.id, ...change }, { name, owner: hit.ownerName });
  },
  card: (p, _preview, { name, owner }) => ({
    title: 'estate.hitl.set_contact', card_kind: 'change',
    lines: [
      textLine('estate.label.contact', name),
      personLine('core.label.person', owner, 'estate.value.household'),
      textLine('estate.label.new_name', p.new_name, true),
      enumLine('estate.label.new_role', 'estate.enum.contact_role', p.new_role, true),
      textLine('estate.label.organization', p.organization, true),
      textLine('estate.label.phone', p.phone, true),
      textLine('estate.label.email', p.email, true),
      textLine('estate.label.address', p.address, true),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ contact_id: r.contact_id }),
});
