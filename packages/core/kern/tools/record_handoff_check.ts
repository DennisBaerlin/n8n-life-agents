// „Eintrag prüfen“: Diese alten Einträge passen zum Plan. Zwilling von agent.tool_record_handoff_check.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  noCard: 'nur ein Merker am geprüften Eintrag; Plan und Daten bleiben, wie sie sind',
  description: 'Entry check only: record that entries from the entry-check task match the published plan - all matching ones in one call, in the same reply as any corrections. It changes neither the plan nor the data and shows no card; it only marks those entries as checked, so the next step can follow. Never for an entry you correct with tool_record_handoff_correction.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    handoff_task_ids: { type: 'string', required: true, description: 'Comma separated ids of the matching old entries from the entry-check task data' },
  },
  write: { fn: 'agent.fn_record_handoff_check', role: 'host' },
  params: (i, ctx) => ({ ...i, chat_id: ctx.chatId, outcome: 'matches' }),
  result: (r) => ({ recorded: r.recorded }),
  rejected: (r) => ({ ok: false, error: `Not recorded (${r.code || 'error'}): ${r.reason || ''}` }),
});
