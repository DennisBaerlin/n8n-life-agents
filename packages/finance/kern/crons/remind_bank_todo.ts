// Tägliche Erinnerung an das, was der Nutzer selbst bei der Bank einstellen muss: je Empfänger und Bank eine Nachricht. Zwilling von
// packages/finance/build/workflows/cron.remind_bank_todo.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { addressOf, anySwitchOn, bankTodoMessage, BankTodoTextKeys, type BankGroup, type Recipient } from '../lib/bank_todo.ts';

export default defineCron({
  scheduleKey: 'remind_bank_todo',
  enableKey: null,
  timeoutS: 120,
  async run(ctx) {
    if (!await anySwitchOn(ctx, 'remind_bank_todo')) return { recipients: 0, messages: 0 };
    // Der Merker steht vor dem Senden: lieber eine Nachricht zu wenig als täglich dieselbe.
    const due = (await ctx.db.as('finance_rw').one<{ due: (Recipient & { groups: BankGroup[] })[] | null }>('SELECT finance.fn_bank_todo_claim() AS due'))?.due ?? [];
    let messages = 0;
    for (const m of due) {
      const { chatId, isOwner, off } = addressOf(ctx, m, 'remind_bank_todo');
      const r = await ctx.texts({ ...(m.chat_id ? { chatId: m.chat_id } : {}), keys: BankTodoTextKeys, doc: m.groups });
      for (const g of m.groups) {
        const { text, done } = bankTodoMessage(r, g, isOwner);
        await ctx.tg.sendText(chatId, text, { buttons: [[done, off(r)]] }).then(() => { messages += 1; }, () => {});
      }
    }
    return { recipients: due.length, messages };
  },
});
