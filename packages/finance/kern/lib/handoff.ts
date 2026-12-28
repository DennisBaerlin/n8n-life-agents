// Karte eines Werkzeugs, das einen vereinbarten Plan-Eintrag tragen kann (handoff_task_id): Ohne Ja ist der Eintrag sofort wieder offen.
// Zwilling von New-HandoffCancelBranch (packages/finance/build/workflows/hitl_lines.ps1).
import type { JsonObject, WriteCall } from '../../../../provisioning/kern/src/types.ts';

const REOPEN: WriteCall = { fn: 'finance.fn_reopen_handoff_task', role: 'finance_rw' };
interface Input { handoff_task_id?: string }

// Ohne CancelRules als Typ: Sonst verlöre das Werkzeug die Typen seiner eigenen Felder.
export const handoffCancel = {
  handoff: (input: Input): boolean => !!input.handoff_task_id,
  release: ({ input, chatId }: { input: Input; chatId: string }): { call: WriteCall; params: JsonObject } | null =>
    (input.handoff_task_id ? { call: REOPEN, params: { handoff_task_id: input.handoff_task_id, chat_id: chatId } } : null),
};
