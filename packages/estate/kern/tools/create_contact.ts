import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { isDuplicate, ownerPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Add a NEW key contact to the register (notary, tax advisor, lawyer, physician, undertaker, employer HR, landlord, trusted person). Several contacts of the same role are fine.',
  fields: {
    name: { type: 'string', required: true, description: 'Contact name' },
    role: { type: 'string', required: true, description: 'notary, tax_advisor, lawyer, physician, undertaker, employer_hr, landlord or trusted_person' },
    owner_person: { type: 'string', description: 'Household member this contact is for; empty for a household contact' },
    organization: { type: 'string', description: 'Firm/organisation' },
    phone: { type: 'string', description: 'Phone number' },
    email: { type: 'string', description: 'E-mail address' },
    address: { type: 'string', description: 'Postal address' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the create_contact action',
  write: { fn: 'estate.fn_create_contact', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    const who = await ownerPerson(ctx, owner_person, 'a household contact');
    if ('ok' in who) return who;
    if (await isDuplicate(ctx, 'contact', entry.name, entry.role, who)) {
      return refuse(`A contact named '${entry.name}' with this role already exists for ${who.name || 'the household'}. I will NOT create a duplicate. Use the update tool to change it. If it belongs to another member, pass that person as owner_person.`);
    }
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.create_contact', card_kind: 'create',
    lines: [
      enumLine('estate.label.role', 'estate.enum.contact_role', p.role),
      textLine('core.label.name', p.name),
      textLine('estate.label.organization', p.organization, true),
      personLine('estate.label.for_person', person, 'estate.value.household'),
      textLine('estate.label.phone', p.phone, true),
      textLine('estate.label.email', p.email, true),
      textLine('estate.label.address', p.address, true),
      textLine('estate.label.notes', p.notes, true),
    ],
  }),
  result: (r) => ({ contact_id: r.contact_id }),
});
