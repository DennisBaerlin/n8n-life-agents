// Vereinbarten Plan-Eintrag zurückstellen, den das System so noch nicht eintragen kann. Zwilling von agent.finance.tool_defer_handoff_task.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';

export default defineWriteTool({
  // Die Gründe sind die Katalog-Schlüssel finance.handoff.blocked.<code>. Kommt einer dazu, wird test/finance_lib.test.ts rot.
  description: 'HANDOFF MODE ONLY: put an agreed plan entry back because the system cannot enter it as agreed yet. The entry keeps what was agreed and comes back on its own once an update can enter it; nothing goes into notes. Use it instead of any workaround (a smaller target amount with the real one in the notes, a shorter standing order, a dropped entry with remember to tell me later). blocked_code = the one reason that fits: end_date_future, goal_irregular_payments, pay_until_amount, target_missing, tool_missing. One confirmation card shows the entry and the reason. ok:false with code unknown_blocked_code -> pick a code from the list above; another ok:false -> say the reason in one plain sentence and go on with the next entry.',
  fields: {
    handoff_task_id: { type: 'string', required: true, description: 'The id of the agreed plan entry (from the entry list of your task)' },
    blocked_code: { type: 'string', required: true, description: 'Why the entry cannot be entered yet, one of: end_date_future, goal_irregular_payments, pay_until_amount, target_missing, tool_missing' },
  },
  action: 'the defer_handoff_task action',
  write: { fn: 'finance.fn_defer_handoff_task', role: 'finance_rw' },
  cancel: handoffCancel,
  params: (i, ctx) => ({ ...i, chat_id: ctx.chatId }),
  card: (_p, v) => ({
    title: 'finance.hitl.defer_handoff_task', card_kind: 'change', approve_key: 'finance.hitl.btn_defer',
    lines: lines({ label: 'finance.label.handoff_blocked', kind: 'key', value: `finance.handoff.blocked.${v.blocked_code}` }, dbLines(v)),
  }),
  result: (r) => ({ handoff_task_id: r.task_id, status: r.status, blocked_code: r.blocked_code }),
});
