import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { findPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Record or update the official personal records of ONE household member (tax ID, pension insurance no, health insurance, employer, document location). Partial update. The database normalises and validates the tax ID and pension number - just pass what the user says.',
  fields: {
    person: { type: 'string', required: true, description: 'Household member whose records these are (a first name is fine)' },
    tax_id: { type: 'string', description: 'Steuer-ID (11 digits)' },
    pension_insurance_no: { type: 'string', description: 'Rentenversicherungsnummer' },
    health_insurance_type: { type: 'string', description: 'gkv (statutory) or pkv (private)' },
    health_insurance_name: { type: 'string', description: 'Name of the health insurer' },
    health_insurance_no: { type: 'string', description: 'Insurance member number' },
    employer: { type: 'string', description: 'Employer' },
    certificates_location: { type: 'string', description: 'Where birth/marriage certificates are kept' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the set_person_record action',
  write: { fn: 'estate.fn_set_person_record', role: 'estate_rw' },
  async params({ person, ...change }, ctx) {
    const who = await findPerson(ctx, person);
    if (who.hits !== 1) return refuse(`The person '${person}' could not be uniquely resolved (${who.hits} match(es)). Candidates: ${JSON.stringify(who.candidates)}. Name the household member clearly.`);
    return withCard({ chat_id: ctx.chatId, person_id: who.id, ...change }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.set_person_record', card_kind: 'change',
    lines: [
      textLine('core.label.person', person),
      textLine('estate.label.tax_id', p.tax_id, true),
      textLine('estate.label.pension_no', p.pension_insurance_no, true),
      enumLine('estate.label.health_insurance', 'estate.enum.health_insurance_type', p.health_insurance_type, true),
      textLine('estate.label.health_fund', p.health_insurance_name, true),
      textLine('estate.label.insured_no', p.health_insurance_no, true),
      textLine('estate.label.employer', p.employer, true),
      textLine('estate.label.certificates_location', p.certificates_location, true),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ person_id: r.person_id, created: r.created }),
});
