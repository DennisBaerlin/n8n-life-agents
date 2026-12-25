// Wächter und Erinnerungen eines Bereichs, damit ein Berater nichts doppelt vorschlägt. Zwilling von agent.tool_list_monitor_triggers.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';

export default defineReadTool({
  description: "List the EXISTING monitoring triggers for your domain (label, type, status, a compact spec line). Call this BEFORE proposing reminders or watchers: entries with status disabled or declined must not be offered again, and nothing that already exists. Read-only - changing, repairing or deleting triggers is the monitor agent's job.",
  // Der Agent setzt den Bereich fest; das Modell sieht das Feld dann nicht.
  fields: { domain: { type: 'string', required: true, description: 'Domain bucket of the triggers' } },
  async run(input, ctx) {
    const triggers = await ctx.db.as('host').many<{ label: string; trigger_type: string; status: string; spec: Json }>(
      'SELECT label, trigger_type, status, spec_summary AS spec FROM core.fn_list_monitor_triggers($1)', [input.domain]);
    return { count: triggers.length, triggers };
  },
});
