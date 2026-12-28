// Erinnerungen des gültigen Plans mit dem Bestand abgleichen, ohne neue Version. Zwilling von agent.tool_sync_plan. Prüfen, Einordnen und
// Zählen übernimmt allein die fn.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';

export default defineWriteTool({
  action: 'the sync_plan action',
  description: 'Compare the reminders of the ALREADY PUBLISHED plan with what exists (no new plan version): pass the same lists as for publishing. Also takes accepted and unaccept. Shows one confirmation card when something changes, otherwise it only stores the stamp. skipped lists every entry left out with its reason, use it to explain what you did not add.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    reminders: { type: 'string', required: true, description: 'JSON array string, same shape as in tool_publish_plan; [] when there are none' },
    declined: { type: 'string', description: 'Optional JSON array string, same shape as in tool_publish_plan' },
    retire: { type: 'string', description: 'Optional JSON array string, same shape as in tool_publish_plan' },
    watch_candidates: { type: 'string', description: 'Optional JSON array string, same shape as in tool_publish_plan' },
    accepted: { type: 'string', description: 'Optional, as in tool_publish_plan' },
    unaccept: { type: 'string', description: 'Optional, as in tool_publish_plan' },
  },
  write: { fn: 'core.fn_plan_sync', role: 'host' },
  // Eine zweite Karte im selben Lauf hält die Sperre je domain auf, darum nach „Anpassen“ erst fragen.
  cancel: { adjustAsks: true },
  params: (input, ctx) => ({ ...input, chat_id: ctx.chatId }),
  // Ohne Änderung bleibt nur der Stempel des Durchlaufs (und watch_candidates): nichts, was der Nutzer bestätigen könnte.
  card: (params, preview) => (Number(preview.changes) > 0 ? {
    title: 'core.hitl.sync_plan', card_kind: 'change', approve_key: 'core.hitl.btn_sync', repeat_key: params.domain,
    lines: (preview.card_lines ?? []) as unknown as CardLine[],
  } : null),
  result: (r) => ({
    plan_id: r.plan_id, synced_at: r.synced_at, created: r.created, moved: r.moved, retired: r.retired, skipped: r.skipped,
    accepted: r.accepted, unaccepted: r.unaccepted, changes: r.changes,
  }),
});
