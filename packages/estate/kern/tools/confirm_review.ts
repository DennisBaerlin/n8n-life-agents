import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import { findPerson, refuse } from '../lib/register.ts';

export default defineActionTool({
  description: 'Confirm that the register was reviewed and is current for ONE household member (stamps the review date, re-arming the yearly review). Use this when the user says they went through the register and everything is up to date. No confirmation button.',
  fields: {
    person: { type: 'string', required: true, description: 'Household member whose register review is confirmed' },
  },
  noCard: 'setzt nur „Register geprüft am“, keine Daten',
  write: { fn: 'estate.fn_confirm_review', role: 'estate_rw' },
  async params(i, ctx) {
    const who = await findPerson(ctx, i.person);
    if (who.hits !== 1) return refuse(`The person '${i.person}' could not be uniquely resolved (${who.hits} match(es)). Name the household member clearly.`);
    return { chat_id: ctx.chatId, person_id: who.id };
  },
  result: (r) => ({ person_id: r.person_id, last_reviewed_at: r.last_reviewed_at }),
});
