// Wächter über Update-Prüfung, Aufträge aus dem Chat und Sicherung. Wann was zu melden ist, entscheidet core.fn_heartbeat_claim.
// Zwilling von packages/core/build/workflows/cron.core_heartbeat_watch.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'heartbeat_watch',
  enableKey: null,
  timeoutS: 120,
  async run(ctx) {
    const { messages = [] } = await ctx.write({ fn: 'core.fn_heartbeat_claim', role: 'host' }, {}) as { messages?: { key: string; chat_id: number; text: string }[] };
    let count = 0;
    for (const m of messages) {
      // Ein Versuch: Den nächsten plant die Datenbank. Ein Alarm ginge über denselben gestörten Weg.
      const sent = await ctx.tg.sendText(String(m.chat_id), m.text, { once: true }).then(() => true, () => false);
      await ctx.write({ fn: 'core.fn_heartbeat_finish', role: 'host' }, { key: m.key, sent });
      if (sent) count++;
    }
    return { due: messages.length, sent: count };
  },
});
