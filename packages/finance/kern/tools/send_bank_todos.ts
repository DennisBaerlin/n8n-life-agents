// Was noch bei der Bank einzustellen ist, eine Nachricht je Bank. Zwilling von packages/finance/build/workflows/tools/send_bank_todos.ps1.
import { defineSendNowTool } from '../../../../provisioning/kern/src/types.ts';
import { bankTodoMessage, BankTodoTextKeys, type BankGroup } from '../lib/bank_todo.ts';

export default defineSendNowTool({
  description: 'SHOW WHAT IS STILL TO SET UP AT THE BANK. Use when the user asks what they have to set up at their bank, or says they finished it without tapping the button (the list comes back with the button). Sends one message per bank, reads only, shows only what this user may see. Do not repeat the list afterwards.',
  fields: {},
  noCard: 'zeigt nur, was offen ist; erledigt wird erst mit dem Tipp',
  async run(_input, ctx) {
    const groups = (await ctx.db.as('host').one<{ g: BankGroup[] | null }>('SELECT finance.fn_bank_todo_groups($1) AS g', [ctx.chatId]))?.g ?? [];
    if (!groups.length) return { ok: true, sent: false, note: 'Nothing is open at the bank. Tell the user in one short sentence.' };
    const r = await ctx.texts({ chatId: ctx.chatId, keys: BankTodoTextKeys, doc: groups });
    let n = 0;
    for (const g of groups) {
      const { text, done } = bankTodoMessage(r, g, true);
      // telegram_error steht schon im Protokoll; dem Modell reicht die Zahl.
      await ctx.tg.sendText(ctx.chatId, text, { buttons: [[done]] }).then(() => { n += 1; }, () => {});
    }
    const note = n === 0 ? 'The list could not be delivered to Telegram. Tell the user in one short sentence and offer to try again.'
      : n < groups.length ? `Only ${n} of ${groups.length} messages (one per bank) were delivered. Tell the user that part of the list is missing and offer to send it again.`
      : 'The list per bank was already sent as separate messages with a done button. Do not repeat it; reply with at most one short sentence.';
    return { ok: true, sent: n > 0, delivered: n, total: groups.length, note };
  },
});
