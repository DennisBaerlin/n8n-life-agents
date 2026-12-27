// Zeitplan, der die Meldung einer Auswahl-fn als offene Frage sendet. Was fällig ist, entscheidet und merkt allein die fn.
// Zwilling von New-FinancePromptCron in packages/finance/build/workflows/cron.remind_price_up.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export const promptCron = (key: string, dueFn: `finance.fn_${string}_due`) => defineCron({
  scheduleKey: key,
  enableKey: key,
  timeoutS: 120,
  async run(ctx) {
    const { due } = (await ctx.db.as('finance_rw').one<{ due: { items: { chat_id: string }[] } }>(
      `SELECT ${dueFn}(jsonb_build_object('footer_key', 'core.reminders.card_footer')) AS due`))!;
    let sent = 0;
    for (const { chat_id } of due.items) if ((await ctx.duePrompt(String(chat_id))).sent) sent += 1;
    return { queued: due.items.length, sent };
  },
});
