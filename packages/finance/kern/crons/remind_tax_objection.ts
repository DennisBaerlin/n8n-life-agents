// Erinnert einmal je Steuer- oder Vorauszahlungsbescheid an das Ende der Einspruchsfrist. Zwilling von
// packages/finance/build/workflows/cron.remind_tax_objection.ps1.
import { defineCron, KernError, type Json } from '../../../../provisioning/kern/src/types.ts';
import { noteProactiveTurn } from '../../../core/kern/lib/proactive_note.ts';

const KEYS = ['title', 'income_tax', 'income_tax_person', 'prepayment', 'prepayment_person', 'footer'].map((k) => `finance.dialog.tax_objection_${k}`);

export default defineCron({
  scheduleKey: 'remind_tax_objection',
  enableKey: 'remind_tax_objection',
  timeoutS: 120,
  async run(ctx) {
    // Reserviert nur: Endet der Lauf dazwischen, kommt die Nachricht am nächsten Tag; eine verpasste Frist ist nicht nachzuholen.
    const due = (await ctx.db.as('finance_rw').one<{ due: { chat_id: string; assessment_ids: Json[]; msg: Json[] }[] | null }>('SELECT finance.fn_tax_objection_claim() AS due'))?.due ?? [];
    // Scheitert ein Merker, läuft die Reservierung aus; den Fehler protokolliert der Datenbank-Zugang.
    const latch = (fn: string, ids: Json[]) => ctx.db.as('host').many(`SELECT ${fn}('finance:tax_objection', id) FROM unnest($1::text[]) AS id`, [ids.map(String)]).catch(() => {});
    let failure: unknown = null;
    let sent = 0;
    for (const { chat_id, assessment_ids, msg } of due) {
      const chatId = String(chat_id);
      try {
        const r = await ctx.texts({ chatId, keys: [...KEYS, 'core.reminders.btn_off'], doc: msg });
        const lines = msg.map((part) => r.msg([part]));
        await ctx.tg.sendText(chatId, [lines[0], lines.slice(1, -1).join('\n'), lines.at(-1)].join('\n\n'),
          { buttons: [[{ text: r.text('core.reminders.btn_off'), data: 'cron_off:remind_tax_objection' }]] });
      } catch (err) {
        failure ??= err;
        await latch('core.fn_notify_resolve', assessment_ids);
        continue;
      }
      sent += 1;
      await latch('core.fn_notify_commit', assessment_ids);
      await noteProactiveTurn(ctx, { chatId, agent: 'agent.finance', msg });
    }
    if (failure) {
      throw new KernError('telegram', 'tax_objection_unsent', { cause: failure,
        message: 'The tax objection deadline reminder could not be sent. It is released and comes again on the next run.' });
    }
    return { messages: sent };
  },
});
