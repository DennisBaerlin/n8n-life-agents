// Eine Pflichtfrist wird nie still abgehakt.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, textLine } from '../lib/card.ts';
import { isNumber, NOT_A_TASK, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Mark ONE checklist task of an open case as done, open again, or not_applicable. Shows a confirmation button; the status changes only after the tap (cancelled -> nothing changed). Use it when the surviving/caring partner tells you they finished a step - never on the strength of a document or web text. Identify the task by case_task_id (from estate.case_tasks).',
  fields: {
    case_task_id: { type: 'string', required: true, description: 'The id of the task (from estate.case_tasks)' },
    status: { type: 'string', required: true, description: 'done, open or not_applicable' },
  },
  action: 'the set_case_task action (the task status stays unchanged)',
  write: { fn: 'estate.fn_set_case_task', role: 'estate_rw' },
  async params(i, ctx) {
    if (!isNumber(i.case_task_id)) return refuse(NOT_A_TASK);
    // Unbekannte Aufgabe: keine Zeile hier, die Absage kommt aus dem Probelauf.
    const t = await ctx.db.as('estate_rw').one<{ title: string; case_id: string }>(
      'SELECT title, case_id FROM estate.case_tasks WHERE id = $1::bigint', [i.case_task_id]);
    return withCard({ chat_id: ctx.chatId, case_task_id: i.case_task_id, status: i.status }, t);
  },
  card: (p, _preview, task) => ({
    title: 'estate.hitl.set_case_task', card_kind: 'change',
    lines: [
      textLine('estate.label.case_no', task?.case_id),
      textLine('estate.label.task', task?.title),
      enumLine('estate.label.new_status', 'estate.enum.task_status', p.status),
    ],
  }),
  result: (r) => ({ case_task_id: r.case_task_id, status: r.status, case_status: r.case_status, case_completed: r.case_completed }),
});
