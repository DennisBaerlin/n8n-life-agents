// „Eintrag prüfen“: Ein alter Eintrag passt nicht zum Plan und bekommt eine neue Vormerkung. Zwilling von agent.tool_record_handoff_correction.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';

export default defineWriteTool({
  description: 'Entry check only: when an entry from the entry-check task does not match the published plan, record the entry that is still needed as a new agreed entry linked to the old one (the old one stays as it is). Same fields as an agreed entry in handoff_tasks: kind, payload in tool form, text, why, option. The tool runs the entry check first: ok:false with candidates or options means ask the user with them as buttons, recommended first, then call again. A confirmation card follows; after the tap the entry comes on the list to enter. Do not call it for an entry that matches the plan.',
  fields: {
    handoff_task_id: { type: 'string', required: true, description: 'id of the old entry from the entry-check task data' },
    kind: { type: 'string', required: true, description: 'savings_goal, savings_plan, recurring_payment, recurring_transfer or other' },
    payload: { type: 'string', description: 'JSON object string with the tool input of the entry, names not ids, raw figures' },
    text: { type: 'string', required: true, description: 'One plain sentence with the figures, as the user will see it on the card' },
    why: { type: 'string', description: 'One sentence why this entry is needed for the plan, at most 160 characters' },
    option: { type: 'string', description: 'Key of the option the user chose after an ok:false with options, else empty' },
  },
  action: 'the record_handoff_correction action',
  write: { fn: 'agent.fn_record_handoff_correction', role: 'host' },
  cancel: {
    handoff: () => true,
    handoffMore: true,
    // Nur ein Tipp ist eine Entscheidung: Dann bleibt der alte Eintrag, und die Abfolge wartet nicht länger auf ihn. Eine abgelaufene Karte ist keine.
    release: ({ params, chatId, outcome }) => (outcome === 'declined'
      ? { call: { fn: 'agent.fn_record_handoff_check', role: 'host' }, params: { chat_id: chatId, domain: params.domain, handoff_task_ids: params.handoff_task_id, outcome: 'kept' } } : null),
  },
  async params(i, ctx) {
    // Nur für release, das selbst nicht lesen kann; die Schreib-fn übergeht den Schlüssel.
    const task = await ctx.db.as('host').one<{ domain: string }>('SELECT h.domain FROM agent.handoff_tasks h WHERE h.id::text = $1', [i.handoff_task_id]);
    // withCard ohne Karten-Werte: kind kommt vom Modell und dürfte sonst nicht 'with_card' heißen.
    return withCard({ ...i, domain: task?.domain, chat_id: ctx.chatId }, null);
  },
  card: (_p, v) => ({ title: 'core.hitl.record_handoff_correction', card_kind: 'create', approve_key: 'core.hitl.btn_catch_up', lines: (v.card_lines ?? []) as unknown as CardLine[] }),
  result: (r) => ({
    handoff_task_id: r.task_id, status: r.status, blocked_code: r.blocked_code || '',
    note: 'Recorded: the entry comes on the list to enter. Your whole written reply, counting any text before the cards, is exactly one short sentence in the user language that it is noted; do not repeat the comparison or what the card shows.',
  }),
});
