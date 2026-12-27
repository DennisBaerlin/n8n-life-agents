// Kontohinweis stilllegen, bis er sich in den Daten erledigt, höchstens 30 Tage. Zwilling von agent.tool_defer_hint.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  noCard: 'ändert keine Daten, nur ob ein Hinweis noch angesprochen wird',
  description: 'Silence ONE account hint until it resolves itself in the data (at most until the next monthly check): call it when the user says to stop asking about it ("bitte nicht mehr danach fragen", "später"). key = the key of that entry in the snapshot warnings list, never invented. Changes no data and shows no card; after ok:true say in one short sentence that it waits and continue with the plan. ok:false unknown_hint lists the valid keys - pick the right one or say nothing about it.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    key: { type: 'string', required: true, description: 'The key of the warnings entry from the snapshot, e.g. account_coverage:12' },
  },
  write: { fn: 'agent.fn_advisor_defer_hint', role: 'host' },
  params: (i, ctx) => ({ ...i, chat_id: ctx.chatId }),
  result: (r) => ({ key: r.key }),
  // Die gültigen Schlüssel gehören dazu: Damit wählt der Berater den richtigen.
  rejected(r) {
    const keys = (r.keys ?? []) as string[];
    return { ok: false, error: `Not deferred (${r.code || 'error'})${keys.length ? `, known keys: ${keys.join(', ')}` : ''}` };
  },
});
