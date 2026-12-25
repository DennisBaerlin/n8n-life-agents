import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Change or repurpose an existing storage place (partial update). Identify it by name; rename via new_name. There is no delete for storage places (they are referenced by documents) - rename/repurpose instead. access_hint is never a code.',
  fields: {
    name: { type: 'string', required: true, description: 'Current name to identify the place' },
    new_name: { type: 'string', description: 'New name (rename)' },
    new_kind: { type: 'string', description: 'safe, bank_deposit_box, folder, digital or other' },
    location: { type: 'string', description: 'Where it is' },
    access_hint: { type: 'string', description: 'Access hint (never codes/PINs)' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the set_storage_place action',
  write: { fn: 'estate.fn_set_storage_place', role: 'estate_rw' },
  async params({ name, ...change }, ctx) {
    const hit = await findOne(ctx, 'storage_place', name, undefined, { what: 'storage place', ask: 'Ask which one, or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, storage_place_id: hit.id, ...change }, name);
  },
  card: (p, _preview, name) => ({
    title: 'estate.hitl.set_storage_place', card_kind: 'change',
    lines: [
      textLine('estate.label.storage_site', name),
      textLine('estate.label.new_name', p.new_name, true),
      enumLine('estate.label.new_kind', 'estate.enum.storage_kind', p.new_kind, true),
      textLine('estate.label.location', p.location, true),
      textLine('estate.label.access_hint', p.access_hint, true),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ storage_place_id: r.storage_place_id }),
});
