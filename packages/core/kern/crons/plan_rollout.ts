// Täglicher Nachzügler der geführten Abfolge: Wer zu seinem Plan noch einen Schritt offen hat, bekommt höchstens einen am Tag angeboten.
// Zwilling von packages/core/build/workflows/cron.advisor_plan_rollout.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'plan_rollout',
  enableKey: 'plan_rollout',
  timeoutS: 600,
  async run(ctx) {
    const row = await ctx.db.as('host').one<{ r: { chats: string[] } }>('SELECT core.fn_plan_rollout_lagging() AS r');
    const chats = row?.r.chats ?? [];
    for (const chat of chats) await ctx.rolloutNext(String(chat));
    return { chats: chats.length };
  },
});
