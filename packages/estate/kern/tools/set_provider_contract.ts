import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Change an existing provider contract (partial update: only send what changes). Identify it by provider (add category to disambiguate). Rename via new_provider.',
  fields: {
    provider: { type: 'string', required: true, description: 'Current provider name to identify the contract' },
    category: { type: 'string', description: 'Optional category filter to disambiguate' },
    new_provider: { type: 'string', description: 'New provider name (rename)' },
    new_category: { type: 'string', description: 'New category' },
    customer_no: { type: 'string', description: 'Customer number' },
    contract_no: { type: 'string', description: 'Contract number' },
    contact_info: { type: 'string', description: 'Provider contact' },
    death_action: { type: 'string', description: 'cancel, transfer or keep' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the set_provider_contract action',
  write: { fn: 'estate.fn_set_provider_contract', role: 'estate_rw' },
  async params({ provider, category, ...change }, ctx) {
    const hit = await findOne(ctx, 'provider_contract', provider, category, { what: 'contract', ask: 'Ask the user which one (add the category), or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, provider_contract_id: hit.id, ...change }, provider);
  },
  card: (p, _preview, provider) => ({
    title: 'estate.hitl.set_provider_contract', card_kind: 'change',
    lines: [
      textLine('estate.label.contract', provider),
      textLine('estate.label.new_provider', p.new_provider, true),
      enumLine('estate.label.new_category', 'estate.enum.contract_category', p.new_category, true),
      textLine('estate.label.customer_no', p.customer_no, true),
      textLine('estate.label.contract_no', p.contract_no, true),
      textLine('estate.label.contact', p.contact_info, true),
      enumLine('estate.label.death_action', 'estate.enum.contract_action', p.death_action, true),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ provider_contract_id: r.provider_contract_id }),
});
