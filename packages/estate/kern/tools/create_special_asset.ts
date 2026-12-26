import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { isDuplicate, ownerPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Add a NEW special-case stub (vehicle, business interest, firearm or pet) that needs dedicated handling in an event. Recording it does not replace legal advice - you refer to a notary/lawyer/tax advisor when the case arises.',
  fields: {
    asset_type: { type: 'string', required: true, description: 'vehicle, business_interest, firearm or pet' },
    description: { type: 'string', required: true, description: 'Short description (e.g. VW Golf, plate MU-ST 123)' },
    owner_person: { type: 'string', description: 'Household member it belongs to; empty for a household asset' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the create_special_asset action',
  write: { fn: 'estate.fn_create_special_asset', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    const who = await ownerPerson(ctx, owner_person, 'a household asset');
    if ('ok' in who) return who;
    if (await isDuplicate(ctx, 'special_asset', entry.description, entry.asset_type, who)) {
      return refuse(`A special asset with this description already exists for ${who.name || 'the household'}. I will NOT create a duplicate. If it belongs to another member, pass that person as owner_person. Use the delete tool to remove it if it no longer applies, or a distinct description.`);
    }
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.create_special_asset', card_kind: 'create',
    lines: [
      enumLine('core.label.type', 'estate.enum.asset_type', p.asset_type),
      textLine('core.label.description', p.description),
      personLine('core.label.person', person, 'estate.value.household'),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'estate.note.special_asset_legal' },
    ],
  }),
  result: (r) => ({ special_asset_id: r.special_asset_id }),
});
