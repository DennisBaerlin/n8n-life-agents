import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { boolLine, enumLine, textLine } from '../lib/card.ts';
import { findPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Record or update the funeral preferences of ONE household member. Partial update. has_prepaid_contract only changes when you explicitly pass true or false (otherwise it stays unknown); a named provider already means there is a prepaid contract - do not ask, the database sets it.',
  fields: {
    person: { type: 'string', required: true, description: 'Household member whose wishes these are' },
    burial_type: { type: 'string', description: 'erdbestattung, feuerbestattung, seebestattung, baumbestattung or sonstige' },
    has_prepaid_contract: { type: 'string', description: 'true or false (a Bestattungsvorsorgevertrag); empty if the user only named the provider' },
    prepaid_contract_provider: { type: 'string', description: 'Provider of the prepaid contract' },
    wishes: { type: 'string', description: 'Free-text wishes' },
  },
  action: 'the set_funeral_preferences action',
  write: { fn: 'estate.fn_set_funeral_preferences', role: 'estate_rw' },
  async params({ person, ...change }, ctx) {
    const who = await findPerson(ctx, person);
    if (who.hits !== 1) return refuse(`The person '${person}' could not be uniquely resolved (${who.hits} match(es)). Name the household member clearly.`);
    return withCard({ chat_id: ctx.chatId, person_id: who.id, ...change }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.set_funeral_preferences', card_kind: 'change',
    lines: [
      textLine('core.label.person', person),
      enumLine('estate.label.burial_type', 'estate.enum.burial_type', p.burial_type, true),
      boolLine('estate.label.prepaid_contract', p.has_prepaid_contract),
      textLine('estate.label.prepaid_provider', p.prepaid_contract_provider, true),
      textLine('estate.label.wishes', p.wishes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ person_id: r.person_id, created: r.created }),
});
