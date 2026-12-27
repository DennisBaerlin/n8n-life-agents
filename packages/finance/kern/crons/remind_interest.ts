// Fällige Zinsgutschriften: tägliche und wöchentliche bucht der Lauf still, für alle anderen fragt er je Konto. Zwilling von
// packages/finance/build/workflows/cron.remind_interest.ps1, nur wartet hier kein Lauf: Der Tipp geht an finance.fn_handle_interest_cb.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

const KEYS = ['finance.dialog.interest_ask', 'finance.dialog.btn_book', 'finance.dialog.btn_other', 'core.reminders.card_footer'];

interface Interest { account_id: number; value_date: string; period_end: string; account_label: string; amount: string; auto_post: boolean; currency: string }

export default defineCron({
  scheduleKey: 'remind_interest',
  enableKey: 'remind_interest',
  timeoutS: 120,
  async run(ctx) {
    // Der Betrag bleibt Text: Der Knopf trägt ihn unverändert, und genau der wird gebucht.
    const due = await ctx.db.as('finance_rw').many<Interest>(
      `SELECT q.account_id, q.value_date::text, q.period_end::text, q.account_label, q.amount::text, q.auto_post, q.currency
         FROM finance.fn_interest_to_ask(CURRENT_DATE) q ORDER BY q.period_end, q.account_name`);
    const r = await ctx.texts({ keys: KEYS });
    let [booked, asked] = [0, 0];
    let failure: unknown = null;
    // Ein Konto hält die übrigen nicht auf; was offen bleibt, kommt morgen wieder.
    for (const { account_id, value_date, period_end, account_label, amount, auto_post, currency } of due) {
      try {
        if (auto_post) {
          if ((await ctx.write({ fn: 'finance.fn_book_interest_occurrence', role: 'finance_rw' }, { account_id, value_date, period_end })).ok) booked += 1;
          continue;
        }
        const ask = r.fill('finance.dialog.interest_ask', { amount: { kind: 'money', value: Number(amount), currency }, account: account_label,
          period_end: { kind: 'date', value: period_end }, value_date: { kind: 'date', value: value_date } });
        await ctx.tg.sendText(ctx.ownerChatId, `${ask}\n\n${r.text('core.reminders.card_footer')}`, { buttons: [[
          { text: r.text('finance.dialog.btn_book'), data: `int:book:${account_id}:${period_end}:${value_date}:${amount}` },
          { text: r.text('finance.dialog.btn_other'), data: `int:other:${account_id}:${period_end}` },
        ]] });
        asked += 1;
      } catch (err) {
        ctx.signal.throwIfAborted();
        failure ??= err;
      }
    }
    if (failure) throw failure;
    return { booked, asked };
  },
});
