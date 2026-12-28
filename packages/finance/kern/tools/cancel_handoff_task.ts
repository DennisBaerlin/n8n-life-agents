// Vereinbarten Plan-Eintrag ohne Buchung schließen (abhaken, streichen) oder überspringen. Zwilling von agent.finance.tool_cancel_handoff_task.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { dbLines } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';

// Überspringen ändert nichts Dauerhaftes und braucht kein Ja. Nur Leerraum zählt mit, sonst käme dafür die Streich-Karte.
const isSkip = (reason: string): boolean => ['', 'skipped'].includes(reason.trim().toLowerCase());

export default defineWriteTool({
  description: 'HANDOFF MODE ONLY: an agreed plan entry without a booking. reason skipped = the user wants to leave it for now ("later", "next one", "skip"): no card, the entry stays open on the list, nothing is deleted. reason done_elsewhere = it already exists in the data (e.g. an entry of kind other the user handled outside): name that thing with ref_type and ref_name (its name as the user or the entry says it); card "already entered - tick off?" shows what is in the system. Nothing found -> ok:false nothing_to_tick, several found -> candidates: ask which one. reason dropped = the user says plainly it shall not be entered at all: card, then the entry is gone for good - never use dropped for "later" or "next". Never use it for an entry you just booked with handoff_task_id - that booking already closed it, and never for an entry that cannot be entered yet (tool_defer_handoff_task). ok:false with a reason -> tell the user in one plain sentence and go on with the next entry.',
  fields: {
    handoff_task_id: { type: 'string', required: true, description: 'The id of the agreed plan entry (from the entry list of your task)' },
    reason: { type: 'string', default: 'skipped', description: 'skipped, done_elsewhere or dropped' },
    ref_type: { type: 'string', description: 'ONLY with done_elsewhere: the kind of thing that already exists - account, savings_goal, savings_plan, recurring_payment, pension, insurance or loan. Empty otherwise.' },
    ref_name: { type: 'string', description: 'ONLY with done_elsewhere: the name of that thing. Empty otherwise.' },
  },
  action: 'the cancel_handoff_task action',
  write: { fn: 'finance.fn_cancel_handoff_task', role: 'finance_rw' },
  cancel: handoffCancel,
  params: (i, ctx) => ({ ...i, chat_id: ctx.chatId }),
  card(p, v) {
    if (isSkip(p.reason)) return null;
    const elsewhere = v.card_title_key === 'finance.hitl.cancel_handoff_task_done_elsewhere';
    return {
      title: elsewhere ? 'finance.hitl.cancel_handoff_task_done_elsewhere' : 'finance.hitl.cancel_handoff_task_dropped', card_kind: 'end',
      ...(elsewhere ? { approve_key: 'finance.hitl.btn_tick_off', keep_key: 'finance.hitl.btn_leave_open' } : {}),
      lines: dbLines(v),
    };
  },
  result: (r, p) => ({
    handoff_task_id: r.task_id, status: r.status,
    ...(isSkip(p.reason) ? { note: 'Skipped: the entry stays open on the list of agreed entries, nothing was deleted. Go on with the next entry.' } : {}),
  }),
});
