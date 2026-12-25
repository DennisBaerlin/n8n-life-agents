import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a special-case stub from the register (e.g. the vehicle was sold). Identify it by description (add asset_type to disambiguate).',
  fields: {
    description: { type: 'string', required: true, description: 'Description to identify the asset' },
    asset_type: { type: 'string', description: 'Optional type filter to disambiguate' },
  },
  action: 'the delete_special_asset action',
  write: { fn: 'estate.fn_delete_special_asset', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOne(ctx, 'special_asset', i.description, i.asset_type, { what: 'special asset', ask: 'Ask which one (add the type), or check the description.' });
    if ('ok' in hit) return hit;
    return { chat_id: ctx.chatId, description: i.description, asset_type: i.asset_type };
  },
  card: (p) => ({
    title: 'estate.hitl.delete_special_asset', card_kind: 'delete',
    lines: [
      textLine('core.label.description', p.description),
      enumLine('core.label.type', 'estate.enum.asset_type', p.asset_type, true),
      { kind: 'note', value: 'estate.note.special_asset_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, special_asset_id: r.special_asset_id }),
});
