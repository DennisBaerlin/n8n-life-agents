import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { isNumber, NOT_A_CASE, refuse } from '../lib/register.ts';

export default defineActionTool({
  description: 'Add a MANUAL task to an open case for a household-specific step the template checklist does not cover (e.g. "collect the car from the workshop"). No confirmation button. Identify the case by case_id.',
  fields: {
    case_id: { type: 'string', required: true, description: 'The id of the open case (from estate.cases)' },
    title: { type: 'string', required: true, description: 'Short task title (German, shown to the user)' },
    phase: { type: 'string', description: 'immediate, first_week, first_month or later (default first_week)' },
    detail: { type: 'string', description: 'Optional detail/explanation' },
    due_date: { type: 'string', description: `Optional due date: ${DATE_HINT}` },
  },
  noCard: 'eigene Zusatz-Aufgabe in einem offenen Fall; ändert keine Frist',
  write: { fn: 'estate.fn_create_case_task', role: 'estate_rw' },
  params: (i, ctx) => (isNumber(i.case_id)
    ? { chat_id: ctx.chatId, case_id: i.case_id, title: i.title, phase: i.phase, detail: i.detail, due_date: i.due_date }
    : refuse(NOT_A_CASE)),
  result: (r) => ({ case_task_id: r.case_task_id, case_id: r.case_id }),
});
