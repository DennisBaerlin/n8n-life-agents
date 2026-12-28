// Bar bezahlt: Das Konto wählt die Datenbank, nie das Modell. Führt der Haushalt kein Bargeld, geht statt einer Karte die Frage danach hinaus;
// den Tipp darauf beantwortet finance.fn_handle_cash_cb.
import { defineWriteTool, instead, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

type Route = { ok: false; reason: string } | { ok: true; mode: 'ask'; text: string; buttons: { text: string; data: string }[] } | { ok: true; mode: 'book'; account_name: string | null };

export default defineWriteTool({
  description: 'Book a SINGLE transaction on ONE of the user\'s own accounts against an EXTERNAL party that is NOT one of their accounts - money going OUT (insurance debit, rent, an external fee, any expense) or coming IN (salary, refund, a received payment). This is NOT a transfer (only one leg, no counter-account); for moving money between two own accounts use tool_book_transfer instead. The direction sets the sign (the tool computes it - always pass a positive amount). Inputs: account_name, direction, amount, transaction_date, description, category, paid_in_cash. PAID IN CASH: paid_in_cash true, account_name empty - the database picks the cash wallet or asks the user (nothing booked).',
  fields: {
    account_name: { type: 'string', description: 'Exact name of the own account on which the transaction is booked' },
    direction: { type: 'string', required: true, description: 'Either "outflow" (money leaves the account) or "inflow" (money arrives)' },
    amount: { type: 'number', required: true, description: 'Amount in the account currency, always positive - the direction sets the sign' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
    description: { type: 'string', description: 'Optional Verwendungszweck / counterparty note; leave empty for an auto description' },
    category: { type: 'string', description: 'Optional: other (default), fee (external fee, outflow only), interest (interest received)' },
    paid_in_cash: { type: 'string', description: 'true when paid or received in cash' },
  },
  action: 'the book_transaction action',
  write: { fn: 'finance.fn_book_transaction', role: 'finance_rw' },
  async params({ account_name, paid_in_cash, ...entry }, ctx) {
    // Haupt-Rolle: Die Funktion liest den Absender und die Einstellung des Haushalts.
    const route = await ctx.db.as('host').fn<Route>('finance.fn_cash_route',
      { chat_id: ctx.chatId, paid_in_cash, account_name, direction: entry.direction, amount: entry.amount, description: entry.description });
    if (!route.ok) return refuse(route.reason);
    if (route.mode === 'ask') {
      return instead(async ({ tg, chatId }) => {
        await tg.sendText(chatId, route.text, { buttons: [route.buttons] });
        return { ok: true, booked: false, note: 'Nothing was booked: the question whether to track cash was already sent with two buttons. Reply with at most one short sentence, do not ask which account and do not offer to create one.' };
      });
    }
    const account = await oneAccount(ctx, route.account_name ?? '', { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    return withCard({ ...entry, chat_id: ctx.chatId, account_id: account.id }, { account: account.label, currency: account.currency ?? undefined });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.book_transaction', card_kind: 'book',
    lines: lines(
      text('finance.label.account', c.account),
      { label: 'finance.label.direction', kind: 'enum', value: p.direction, enum: 'finance.enum.direction' },
      { label: 'core.label.amount', kind: 'money', value: p.amount, currency: c.currency },
      text('finance.label.purpose', p.description),
      { label: 'core.label.date', kind: 'date', value: p.transaction_date },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ tx_id: r.tx_id, amount: r.amount, account_balance: r.account_balance, reserve_breach: (r.reserve_breach as JsonObject | undefined)?.note ?? '' }),
});
