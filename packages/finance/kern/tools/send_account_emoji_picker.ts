// Die Zeichen für ein Konto als Knöpfe. Zwilling von packages/finance/build/workflows/tools/send_account_emoji_picker.ps1. Liest nur: Gespeichert
// wird mit dem Tipp in finance.fn_handle_account_emoji_cb, weitere Seiten schickt src/ingress/callbacks/dispatch.ts.
import { defineSendNowTool, type InlineButton } from '../../../../provisioning/kern/src/types.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

type Picker = { ok: true; card: { text: string; options: InlineButton[]; more: InlineButton } } | { ok: false; reason: string };

export default defineSendNowTool({
  description: 'SEND THE LIST OF ACCOUNT SIGNS. Use when the user wants a different sign for an account (words such as Zeichen, Symbol, Emoji, Icon) without naming a specific one, asks which signs exist, or tool_set_account answered invalid_emoji. Sends a message with buttons; further pages come from a button without you. Never write a list of emojis yourself. Inputs: account_name. ok:false -> follow the reason exactly (a household member gets the list as text from the reason).',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account (the name column, never the label)' },
  },
  noCard: 'zeigt nur eine Auswahl; gespeichert wird erst mit dem Tipp',
  async run({ account_name }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    const { r } = (await ctx.db.as('host').one<{ r: Picker }>('SELECT finance.fn_account_emoji_picker($1, $2) AS r', [ctx.chatId, account.id]))!;
    if (!r.ok) return refuse(r.reason);
    const { text, options, more } = r.card;
    const buttons: InlineButton[][] = [];
    for (let i = 0; i < options.length; i += 2) buttons.push(options.slice(i, i + 2));
    await ctx.tg.sendText(ctx.chatId, text, { buttons: [...buttons, [more]] });
    return { ok: true, sent: true, note: 'The list of signs was already sent as a message with buttons. Do not list signs yourself; reply with at most one short sentence.' };
  },
});
