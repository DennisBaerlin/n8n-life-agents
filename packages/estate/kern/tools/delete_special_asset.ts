import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findOwned, OWNER_PERSON } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a special-case stub from the register (e.g. the vehicle was sold). Identify it by description (+ asset_type/owner_person if ambiguous).',
  fields: {
    description: { type: 'string', required: true, description: 'Description to identify the asset' },
    asset_type: { type: 'string', description: 'Optional type filter to disambiguate' },
    owner_person: { type: 'string', description: OWNER_PERSON },
  },
  action: 'the delete_special_asset action',
  write: { fn: 'estate.fn_delete_special_asset', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOwned(ctx, 'special_asset', i.description, i.asset_type, i.owner_person, { what: 'special asset', ask: 'Ask which one (add the type or whose it is as owner_person), or check the description.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, description: i.description, asset_type: i.asset_type, owner_person_id: hit.ownerId }, hit.ownerName);
  },
  card: (p, _preview, owner) => ({
    title: 'estate.hitl.delete_special_asset', card_kind: 'delete',
    lines: [
      textLine('core.label.description', p.description),
      personLine('core.label.person', owner, 'estate.value.household'),
      enumLine('core.label.type', 'estate.enum.asset_type', p.asset_type, true),
      { kind: 'note', value: 'estate.note.special_asset_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, special_asset_id: r.special_asset_id }),
});
