// Tägliche Meldung „Preis gestiegen“ als offene Frage, höchstens eine je Empfänger. Zwilling von
// packages/finance/build/workflows/cron.remind_price_up.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'remind_price_up',
  enableKey: 'remind_price_up',
  timeoutS: 120,
  async run(ctx) {
    const { due } = (await ctx.db.as('finance_rw').one<{ due: { items: { chat_id: string }[] } }>(
      "SELECT finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer')) AS due"))!;
    let sent = 0;
    for (const { chat_id } of due.items) if ((await ctx.duePrompt(String(chat_id))).sent) sent += 1;
    return { queued: due.items.length, sent };
  },
});
