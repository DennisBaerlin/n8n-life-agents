import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findOwned, OWNER_PERSON } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Change an existing provider contract (partial update: only send what changes). Identify it by provider (+ category/owner_person if ambiguous). Rename via new_provider.',
  fields: {
    provider: { type: 'string', required: true, description: 'Current provider name to identify the contract' },
    category: { type: 'string', description: 'Optional category filter to disambiguate' },
    owner_person: { type: 'string', description: OWNER_PERSON },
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
  async params({ provider, category, owner_person, ...change }, ctx) {
    const hit = await findOwned(ctx, 'provider_contract', provider, category, owner_person, { what: 'contract', ask: 'Ask the user which one (add the category or whose it is as owner_person), or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, provider_contract_id: hit.id, ...change }, { provider, owner: hit.ownerName });
  },
  card: (p, _preview, { provider, owner }) => ({
    title: 'estate.hitl.set_provider_contract', card_kind: 'change',
    lines: [
      textLine('estate.label.contract', provider),
      personLine('core.label.person', owner, 'estate.value.household'),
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
