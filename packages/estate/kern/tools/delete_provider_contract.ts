import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findOwned, OWNER_PERSON } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a provider contract from the register (e.g. cancelled/mis-entered). Identify it by provider (+ category/owner_person if ambiguous).',
  fields: {
    provider: { type: 'string', required: true, description: 'Provider name to identify the contract' },
    category: { type: 'string', description: 'Optional category filter to disambiguate' },
    owner_person: { type: 'string', description: OWNER_PERSON },
  },
  action: 'the delete_provider_contract action',
  write: { fn: 'estate.fn_delete_provider_contract', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOwned(ctx, 'provider_contract', i.provider, i.category, i.owner_person, { what: 'contract', ask: 'Ask which one (add the category or whose it is as owner_person), or check the name.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, provider: i.provider, category: i.category, owner_person_id: hit.ownerId }, hit.ownerName);
  },
  card: (p, _preview, owner) => ({
    title: 'estate.hitl.delete_provider_contract', card_kind: 'delete',
    lines: [
      textLine('estate.label.provider', p.provider),
      personLine('core.label.person', owner, 'estate.value.household'),
      enumLine('estate.label.category', 'estate.enum.contract_category', p.category, true),
      { kind: 'note', value: 'estate.note.entry_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, provider_contract_id: r.provider_contract_id }),
});
