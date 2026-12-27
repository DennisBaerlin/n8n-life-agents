// Erinnert daran, einen ausgelaufenen Dauerauftrag oder Sparplan auch bei der Bank zu beenden: je Empfänger eine Nachricht. Zwilling von
// packages/finance/build/workflows/cron.remind_bank_end.ps1.
import { defineCron, type Renderer } from '../../../../provisioning/kern/src/types.ts';
import { addressOf, anySwitchOn, type Recipient } from '../lib/bank_todo.ts';

const D = 'finance.dialog.';
const KEYS = ['finance.dialog.bank_end_intro', 'finance.dialog.bank_end_howto', 'finance.dialog.bank_end_goal', 'core.reminders.btn_off',
  ...['standing_order', 'standing_order_unsure', 'savings_plan'].flatMap((k) => [`${D}bank_end_line_${k}`, `${D}bank_end_line_${k}_generic`])];

// Rückgabe von finance.fn_bank_end_claim.
interface Ended { kind: string; execution: string | null; name: string; holder_name: string | null; goal: string | null; bank: string | null; to_label: string; amount: number; currency: string; last_due: string }

function lineOf(r: Renderer, e: Ended, isOwner: boolean): string {
  const kind = e.kind === 'savings_plan' ? 'savings_plan' : e.execution === 'unknown' ? 'standing_order_unsure' : 'standing_order';
  const extra = [isOwner && e.holder_name, e.goal && r.fill('finance.dialog.bank_end_goal', { goal: e.goal })].filter(Boolean).join(', ');
  return r.fill(`${D}bank_end_line_${kind}${e.bank ? '' : '_generic'}`, { name: e.name, extra: extra && ` (${extra})`, to: e.to_label, bank: e.bank,
    amount: { kind: 'money', value: e.amount, currency: e.currency }, date: { kind: 'date', value: e.last_due } });
}

export default defineCron({
  scheduleKey: 'remind_bank_end',
  enableKey: null,
  timeoutS: 120,
  async run(ctx) {
    if (!await anySwitchOn(ctx, 'remind_bank_end')) return { recipients: 0, messages: 0 };
    // Der Merker steht vor dem Senden: lieber eine Nachricht zu wenig als täglich dieselbe.
    const due = (await ctx.db.as('finance_rw').one<{ due: (Recipient & { items: Ended[] })[] | null }>('SELECT finance.fn_bank_end_claim() AS due'))?.due ?? [];
    let messages = 0;
    for (const m of due) {
      const { chatId, isOwner, off } = addressOf(ctx, m, 'remind_bank_end');
      const r = await ctx.texts({ ...(m.chat_id ? { chatId: m.chat_id } : {}), keys: KEYS });
      const text = [r.text('finance.dialog.bank_end_intro'), ...m.items.map((e) => lineOf(r, e, isOwner)), r.text('finance.dialog.bank_end_howto')].join('\n\n');
      await ctx.tg.sendText(chatId, text, { buttons: [[off(r)]] }).then(() => { messages += 1; }, () => {});
    }
    return { recipients: due.length, messages };
  },
});
