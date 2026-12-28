// Vertrag, der nicht zu finance gehört.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { isDuplicate, ownerPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Add a NEW non-finance provider contract to the register (utilities, telecom, media, subscription, membership, housing, mobility). Insurance, bank-account and loan MASTER DATA live in the finance package - do NOT use this for those. death_action is what should happen to the contract when the holder dies. Its monthly payment is a finance recurring payment, booked by the bookkeeper.',
  fields: {
    provider: { type: 'string', required: true, description: 'Provider/company name' },
    category: { type: 'string', required: true, description: 'utilities, telecom, media, subscription, membership, housing, mobility or other' },
    owner_person: { type: 'string', description: 'Household member the contract belongs to; empty for a household contract' },
    customer_no: { type: 'string', description: 'Customer number' },
    contract_no: { type: 'string', description: 'Contract number' },
    contact_info: { type: 'string', description: 'Hotline/portal/e-mail of the provider' },
    death_action: { type: 'string', description: 'cancel, transfer or keep; leave empty if undecided (open gap)' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the create_provider_contract action',
  write: { fn: 'estate.fn_create_provider_contract', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    const who = await ownerPerson(ctx, owner_person, 'a household contract');
    if ('ok' in who) return who;
    if (await isDuplicate(ctx, 'provider_contract', entry.provider, entry.category, who)) {
      return refuse(`A provider contract for '${entry.provider}' in this category already exists for ${who.name || 'the household'}. I will NOT create a duplicate. Use the update tool to change it. If it belongs to another member, pass that person as owner_person.`);
    }
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.create_provider_contract', card_kind: 'create',
    lines: [
      textLine('estate.label.provider', p.provider),
      enumLine('estate.label.category', 'estate.enum.contract_category', p.category),
      personLine('core.label.person', person, 'estate.value.household'),
      textLine('estate.label.customer_no', p.customer_no, true),
      textLine('estate.label.contract_no', p.contract_no, true),
      textLine('estate.label.contact', p.contact_info, true),
      enumLine('estate.label.death_action', 'estate.enum.contract_action', p.death_action || 'open'),
      textLine('estate.label.notes', p.notes, true),
    ],
  }),
  result: (r) => ({ provider_contract_id: r.provider_contract_id }),
});
