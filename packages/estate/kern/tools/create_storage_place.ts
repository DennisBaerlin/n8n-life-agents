import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { find, ownerPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Add a NEW storage place (safe, bank deposit box, folder, digital or other). access_hint says HOW to get in (e.g. key in the desk) - NEVER a code or PIN.',
  fields: {
    name: { type: 'string', required: true, description: 'Name of the storage place' },
    kind: { type: 'string', required: true, description: 'safe, bank_deposit_box, folder, digital or other' },
    owner_person: { type: 'string', description: 'Household member it belongs to; empty for a household place' },
    location: { type: 'string', description: 'Where it is (room/branch/path)' },
    access_hint: { type: 'string', description: 'How to access it (a hint/reference), NEVER codes or PINs' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the create_storage_place action',
  write: { fn: 'estate.fn_create_storage_place', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    if ((await find(ctx, 'storage_place', entry.name)).hits >= 1) {
      return refuse(`A storage place named '${entry.name}' already exists. I will NOT create a duplicate. Use the update tool to change it, or a different name.`);
    }
    const who = await ownerPerson(ctx, owner_person, 'a household place');
    if ('ok' in who) return who;
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.create_storage_place', card_kind: 'create',
    lines: [
      textLine('core.label.name', p.name),
      enumLine('estate.label.kind', 'estate.enum.storage_kind', p.kind),
      personLine('core.label.person', person, 'estate.value.household'),
      textLine('estate.label.location', p.location, true),
      textLine('estate.label.access_hint', p.access_hint, true),
      textLine('estate.label.notes', p.notes, true),
    ],
  }),
  result: (r) => ({ storage_place_id: r.storage_place_id }),
});
