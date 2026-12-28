// Stündliche Warnung „Konto wird knapp“ als offene Frage, je Lauf höchstens ein Konto und jede Lage nur einmal: Das entscheidet und merkt allein
// die fn. Zwilling von packages/finance/build/workflows/cron.remind_account_short.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'remind_account_short',
  enableKey: 'remind_account_short',
  timeoutS: 120,
  async run(ctx) {
    const { due } = (await ctx.db.as('finance_rw').one<{ due: { items: { chat_id: string }[] } }>(
      "SELECT finance.fn_account_short_due(jsonb_build_object('footer_key', 'core.reminders.card_footer')) AS due"))!;
    let sent = 0;
    for (const { chat_id } of due.items) if ((await ctx.duePrompt(String(chat_id))).sent) sent += 1;
    return { queued: due.items.length, sent };
  },
});
