// Tägliche und wöchentliche Zinsgutschriften bucht der Lauf still; nach allen anderen fragt die Morgen-Nachricht (finance.fn_interest_morning).
// Zwilling von packages/finance/build/workflows/cron.remind_interest.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'remind_interest',
  enableKey: 'remind_interest',
  timeoutS: 120,
  async run(ctx) {
    const due = await ctx.db.as('finance_rw').many<{ account_id: number; value_date: string; period_end: string }>(
      `SELECT q.account_id, q.value_date::text, q.period_end::text
         FROM finance.fn_interest_to_ask(CURRENT_DATE) q WHERE q.auto_post ORDER BY q.period_end, q.account_name`);
    let booked = 0;
    let failure: unknown = null;
    const stuck = new Set<number>();
    // Ein Konto hält die übrigen nicht auf. Seine späteren Perioden warten mit: Wer sie zuerst bucht, verliert die ältere (finance.fn_interest_due_open).
    for (const interest of due) {
      if (stuck.has(interest.account_id)) continue;
      try { if ((await ctx.write({ fn: 'finance.fn_book_interest_occurrence', role: 'finance_rw' }, interest)).ok) booked += 1; } catch (err) {
        ctx.signal.throwIfAborted();
        failure ??= err;
        stuck.add(interest.account_id);
      }
    }
    if (failure) throw failure;
    return { booked };
  },
});
