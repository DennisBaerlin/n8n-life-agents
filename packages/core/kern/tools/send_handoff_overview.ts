// Übersicht der im Plan-Gespräch vereinbarten, noch offenen Einträge mit [Jetzt eintragen]. Zwilling von agent.tool_send_handoff_overview,
// bisher ohne Bild (lib/send_lists.ts).
import { defineSendNowTool, KernError } from '../../../../provisioning/kern/src/types.ts';
import { sendHandoffText } from '../lib/send_lists.ts';

export default defineSendNowTool({
  noCard: 'zeigt nur eine Liste; jeder Eintrag kommt danach mit eigener Karte',
  description: 'Send the user the list of entries agreed in this plan conversation that still need to be entered, with an [Enter now] button; each entry then comes on its own confirmation card. Call it only when the user asks to enter agreed items now, or asks about an account hint that an open entry solves. Never call it on your own, never after tool_publish_plan (the list follows by itself). Returns sent=false with a reason: nothing_open, after_publishing (agreed in this revision, can be entered once it is published) or send_failed. Sends a message only, changes nothing.',
  fields: { domain: { type: 'string', required: true, description: 'Advisor domain of the plan' } },
  async run({ domain }, ctx) {
    const { max_task_id, ...reply } = await sendHandoffText({ domain, chatId: ctx.chatId }, ctx);
    if (!reply.sent) return reply;
    // Der Nutzer hat die Liste. Ohne Merker zeigt die Abfolge sie nach dem Veröffentlichen noch einmal; write_unknown klärt der Lauf selbst.
    try { await ctx.write({ fn: 'core.fn_handoff_overview_mark', role: 'host' }, { domain, chat_id: ctx.chatId, max_task_id }); } catch (err) {
      if (!(err instanceof KernError && err.code === 'write_failed')) throw err;
      ctx.log('tool_error', { run_id: ctx.runId, tool: 'core:send_handoff_overview', code: err.code });
    }
    return reply;
  },
});
