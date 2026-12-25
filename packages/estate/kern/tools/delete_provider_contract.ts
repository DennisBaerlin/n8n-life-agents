import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a provider contract from the register (e.g. cancelled/mis-entered). Identify it by provider (add category to disambiguate).',
  fields: {
    provider: { type: 'string', required: true, description: 'Provider name to identify the contract' },
    category: { type: 'string', description: 'Optional category filter to disambiguate' },
  },
  action: 'the delete_provider_contract action',
  write: { fn: 'estate.fn_delete_provider_contract', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOne(ctx, 'provider_contract', i.provider, i.category, { what: 'contract', ask: 'Ask which one (add the category), or check the name.' });
    if ('ok' in hit) return hit;
    return { chat_id: ctx.chatId, provider: i.provider, category: i.category };
  },
  card: (p) => ({
    title: 'estate.hitl.delete_provider_contract', card_kind: 'delete',
    lines: [
      textLine('estate.label.provider', p.provider),
      enumLine('estate.label.category', 'estate.enum.contract_category', p.category, true),
      { kind: 'note', value: 'estate.note.entry_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, provider_contract_id: r.provider_contract_id }),
});
