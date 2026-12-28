// Was noch bei der Bank einzustellen ist, eine Nachricht je Bank. Zwilling von packages/finance/build/workflows/tools/send_bank_todos.ps1.
import { defineSendNowTool, type InlineButton, type Json, type Renderer } from '../../../../provisioning/kern/src/types.ts';

const KEYS = ['intro', 'intro_generic', 'howto', 'btn_done', 'btn_done_generic'].map((k) => `finance.bank_todo.${k}`);
// Eine Nachricht je Bank und Inhaber, aus finance.fn_bank_todo_groups.
type BankGroup = { bank: string | null; holder_name: string | null; items: { line: Json }[]; first_id: number; max_id: number };

function messageOf(r: Renderer, g: BankGroup): { text: string; done: InlineButton } {
  const generic = g.bank ? '' : '_generic';
  const bank = g.bank ?? '';
  const head = r.fill(`finance.bank_todo.intro${generic}`, { bank, holder: g.holder_name ? ` (${g.holder_name})` : '' });
  return {
    text: [head, '', ...g.items.map((it, i) => `${i + 1}. ${r.msg(it.line)}`), '', r.text('finance.bank_todo.howto')].join('\n'),
    done: { text: r.fill(`finance.bank_todo.btn_done${generic}`, { bank }), data: `btodo:${g.first_id}:${g.max_id}` },
  };
}

export default defineSendNowTool({
  description: 'SHOW WHAT IS STILL TO SET UP AT THE BANK. Use when the user asks what they have to set up at their bank, or says they finished it without tapping the button (the list comes back with the button). Sends one message per bank, reads only, shows only what this user may see. Do not repeat the list afterwards.',
  fields: {},
  noCard: 'zeigt nur, was offen ist; erledigt wird erst mit dem Tipp',
  async run(_input, ctx) {
    const groups = (await ctx.db.as('host').one<{ g: BankGroup[] | null }>('SELECT finance.fn_bank_todo_groups($1) AS g', [ctx.chatId]))?.g ?? [];
    if (!groups.length) return { ok: true, sent: false, note: 'Nothing is open at the bank. Tell the user in one short sentence.' };
    const r = await ctx.texts({ chatId: ctx.chatId, keys: KEYS, doc: groups });
    let n = 0;
    for (const g of groups) {
      const { text, done } = messageOf(r, g);
      // telegram_error steht schon im Protokoll; dem Modell reicht die Zahl.
      await ctx.tg.sendText(ctx.chatId, text, { buttons: [[done]] }).then(() => { n += 1; }, () => {});
    }
    const note = n === 0 ? 'The list could not be delivered to Telegram. Tell the user in one short sentence and offer to try again.'
      : n < groups.length ? `Only ${n} of ${groups.length} messages (one per bank) were delivered. Tell the user that part of the list is missing and offer to send it again.`
      : 'The list per bank was already sent as separate messages with a done button. Do not repeat it; reply with at most one short sentence.';
    return { ok: true, sent: n > 0, delivered: n, total: groups.length, note };
  },
});
