// Die Aufgaben bleiben als Verlauf.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, personLine, textLine } from '../lib/card.ts';
import { isNumber, NOT_A_CASE, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Cancel an OPEN event case (e.g. it was opened by mistake or with wrong facts). The recorded steps are kept as history; afterwards a corrected case can be opened. Identify it by case_id.',
  fields: {
    case_id: { type: 'string', required: true, description: 'The id of the open case to cancel (from estate.cases)' },
  },
  action: 'the cancel_case action (the case stays open)',
  write: { fn: 'estate.fn_cancel_case', role: 'estate_rw' },
  async params(i, ctx) {
    if (!isNumber(i.case_id)) return refuse(NOT_A_CASE);
    const c = await ctx.db.as('estate_rw').one<{ case_type: string; event_date: string; status: string; subject: string | null }>(
      `SELECT c.case_type, c.event_date, c.status, hp.full_name AS subject
         FROM estate.cases c
         LEFT JOIN LATERAL (SELECT full_name FROM core.fn_household_persons() WHERE person_id = c.subject_person_id) hp ON true
        WHERE c.id = $1::bigint`, [i.case_id]);
    if (!c) return refuse(`No case with number ${i.case_id} exists (ask the user for the right number, or look it up via a SELECT on estate.cases). Nothing to cancel.`);
    if (c.status !== 'open') return refuse(`Case ${i.case_id} is not an open case (it is already closed or cancelled). Nothing to cancel.`);
    return withCard({ chat_id: ctx.chatId, case_id: i.case_id }, c);
  },
  card: (p, _preview, c) => ({
    title: 'estate.hitl.cancel_case', card_kind: 'end',
    lines: [
      textLine('estate.label.case_no', p.case_id),
      enumLine('estate.label.case_type', 'estate.enum.case_type', c.case_type),
      personLine('estate.label.affected_person', c.subject, 'estate.value.household'),
      { label: 'estate.label.event_date', kind: 'date', value: c.event_date },
      { kind: 'note', value: 'estate.note.cancel_case_history' },
    ],
  }),
  result: (r) => ({ case_id: r.case_id, status: 'cancelled' }),
});
