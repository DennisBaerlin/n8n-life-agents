// UPSERT je (Person, Dokument-Art); leere Felder lassen Bestehendes stehen.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { findPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Record or update ONE Vorsorge document in the register (idempotent UPSERT per person+type - re-recording the same type updates it). METADATA ONLY, never the document content or any secret. A joint household document (Berliner Testament) uses an empty owner_person. To mark a document as deliberately absent use doc_status=does_not_exist (there is no delete for directives).',
  fields: {
    doc_type: { type: 'string', required: true, description: 'Document type (German legal key): testament, vorsorgevollmacht, patientenverfuegung, bankvollmacht_transmortal, betreuungsverfuegung, erbvertrag, bestattungsverfuegung, sorgerechtsverfuegung, organspendeausweis' },
    doc_status: { type: 'string', required: true, description: 'exists (in place), does_not_exist (deliberately recorded as absent), or planned (in progress)' },
    owner_person: { type: 'string', description: 'Household member the document belongs to (a first name is fine); leave empty for a joint household document' },
    form: { type: 'string', description: 'privat, notariell or amtlich' },
    registry: { type: 'string', description: 'ztr or zvr; empty if not registered' },
    storage_place_name: { type: 'string', description: 'Name of an existing storage place where the document is kept' },
    location_note: { type: 'string', description: 'Free-text location if there is no dedicated storage place' },
    authorized_person: { type: 'string', description: 'Authorised/appointed person, may be outside the household' },
    notes: { type: 'string', description: 'Free-text notes (metadata only)' },
  },
  action: 'the record_directive action',
  write: { fn: 'estate.fn_record_directive', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    const who = await findPerson(ctx, owner_person);
    if (owner_person && who.hits !== 1) {
      return refuse(`The person '${owner_person}' could not be uniquely resolved (${who.hits} match(es)). Candidates: ${JSON.stringify(who.candidates)}. Ask which household member, or leave empty for a joint/household document (Berliner Testament).`);
    }
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.record_directive', card_kind: 'create',
    lines: [
      personLine('core.label.person', person, 'estate.value.household_joint'),
      enumLine('estate.label.document', 'estate.enum.doc_type', p.doc_type),
      enumLine('core.label.status', 'estate.enum.doc_status', p.doc_status),
      enumLine('estate.label.form', 'estate.enum.doc_form', p.form, true),
      textLine('estate.label.registry', p.registry?.toUpperCase(), true),
      textLine('estate.label.storage_place', [p.storage_place_name, p.location_note].filter(Boolean).join(' · '), true),
      textLine('estate.label.authorized_person', p.authorized_person, true),
      textLine('estate.label.notes', p.notes, true),
    ],
  }),
  result: (r) => ({ directive_id: r.directive_id, created: r.created, doc_status: r.doc_status }),
});
