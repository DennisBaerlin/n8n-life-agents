// Meldet dem Owner einmal je Kredit, dass er bald abbezahlt ist: als Bild, sonst als Text. Zwilling von
// packages/finance/build/workflows/cron.remind_loan_end.ps1.
import { defineCron, type CardValue, type Json, type PictureSpec, type Renderer } from '../../../../provisioning/kern/src/types.ts';
import { noteProactiveTurn } from '../../../core/kern/lib/proactive_note.ts';

const D = 'finance.dialog.';
const KEYS = ['core.list.stamp', 'core.list.show_text', ...['lender', 'pic_title', 'pic_more', 'pic_rates', 'pic_rate_one', 'pic_rates_short', 'pic_rate_one_short', 'pic_final',
  'pic_covered', 'pic_missing', 'pic_flag_missing', 'cap_full', 'cap_final', 'cap_final_covered', 'cap_final_missing'].map((k) => `${D}loan_end_${k}`)];

// finance.fn_loan_runoff. free_eur null = ohne Kurs nicht zu sagen, ob das Geld für die letzte Rate reicht; fields null = keine Feld-Reihe.
interface Runoff {
  name: string; account_label?: string | null; lender: string | null; currency: string; end_kind: 'full' | 'final'; remaining: number; fields: number | null; filled: number | null;
  field_dates?: string[] | null; last_due: string; last_amount: number; monthly_freed: number; free_from: string; free_eur?: number | null; final_missing_eur?: number | null;
}
interface Message { ok: boolean; text: string; ask_label: string; ask_data: string; off_label: string; note_msg: Json }

export function loanPicture(r: Renderer, o: Runoff, today: string): PictureSpec {
  const say = (key: string, params?: Record<string, CardValue>): string => r.fill(`${D}loan_end_${key}`, params);
  // Kurzer Monatsname ohne Schlusspunkt; das Jahr steht im Kopf.
  const month = (day: string): string => new Date(`${day.slice(0, 7)}-01T00:00:00Z`).toLocaleDateString(r.locale, { timeZone: 'UTC', month: 'short' }).replace(/\.$/, '');
  const money = (value: number, currency = o.currency): CardValue => ({ kind: 'money', value, currency });
  const final = o.end_kind === 'final';
  const name = o.account_label || o.name;
  const date = { kind: 'date', value: o.last_due };
  const freeFrom = { kind: 'month', value: o.free_from, style: 'long' };
  const known = typeof o.free_eur === 'number';
  const short = known && Number(o.final_missing_eur) > 0;
  const missing = money(Number(o.final_missing_eur), 'EUR');
  const one = o.remaining === 1;
  return {
    template: 'progress',
    caption: say(!final ? 'cap_full' : !known ? 'cap_final' : short ? 'cap_final_missing' : 'cap_final_covered',
      { name, month: freeFrom, date, amount: money(final ? o.last_amount : o.monthly_freed), missing }),
    data: {
      title: say('pic_title', { name, lender: o.lender ? say('lender', { lender: o.lender }) : '' }),
      headline: r.val(money(o.monthly_freed)), headline_note: say('pic_more', { month: freeFrom }),
      cells: o.fields ?? 0, filled: o.fields ? o.filled ?? 0 : 0,
      cell_labels: o.fields && o.field_dates?.length === o.fields ? o.field_dates.map(month) : null,
      bar_note: say(`pic_rate${one ? '_one' : 's'}${final ? '_short' : ''}`, { count: o.remaining, date }),
      rows: final ? [{ symbol: '💶', name: say('pic_final', { date }), value: r.val(money(o.last_amount)), detail: !known ? '' : short ? say('pic_missing', { missing }) : say('pic_covered'),
        flag: short ? { text: say('pic_flag_missing'), tone: 'alert' } : null }] : [],
      stamp: r.fill('core.list.stamp', { date: { kind: 'date', value: today } }),
    },
  };
}

export default defineCron({
  scheduleKey: 'remind_loan_end',
  enableKey: 'remind_loan_end',
  timeoutS: 180,
  async run(ctx) {
    // Der Merker steht vor dem Senden: lieber eine Nachricht zu wenig als täglich dieselbe.
    const { due, today } = (await ctx.db.as('finance_rw').one<{ due: { chat_id: number; loan_id: number; runoff: Runoff }[]; today: string }>(
      'SELECT finance.fn_loan_end_claim() AS due, core.fn_today()::text AS today'))!;
    let messages = 0;
    for (const { chat_id, loan_id, runoff } of due) {
      const chatId = String(chat_id);
      const r = await ctx.texts({ chatId, keys: KEYS });
      const m = await ctx.db.as('host').fn<Message>('finance.fn_loan_runoff_message', { loan_id, lang: r.lang });
      if (!m.ok) continue;
      const ask = [{ text: m.ask_label, data: m.ask_data }];
      const off = [{ text: m.off_label, data: 'cron_off:remind_loan_end' }];
      const shown = await ctx.pictures({ chatId, lang: r.lang, candidates: [[loanPicture(r, runoff, today)]],
        buttons: [ask, [{ text: r.text('core.list.show_text'), data: `loan:text:${loan_id}` }], off] });
      if (shown || await ctx.tg.sendText(chatId, m.text, { buttons: [ask, off] }).then(() => true, () => false)) messages += 1;
      await noteProactiveTurn(ctx, { chatId, agent: 'agent.finance_advisor', msg: m.note_msg });
    }
    return { due: due.length, messages };
  },
});
