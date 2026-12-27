import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';

interface Found { ok: true; holding_id: number; settlement_account_id: number; symbol: string; depot_label: string; currency: string; available_shares: number }

export default defineWriteTool({
  description: 'Book a stock, ETF, or crypto sale. Call it directly with depot name and position (symbol or ISIN) as the user names them; the tool finds and checks everything itself before the card. Sells reduce the position and credit the settlement account; the average purchase price does not change. Results: ok:false code=depot_not_found/depot_ambiguous/holding_not_found/holding_ambiguous -> ask the user which one, naming the candidates; ok:false card_sent:false with a reason such as more shares than held -> tell the user the reason (it names the available shares) and ask how many to sell; ok:true -> report proceeds and remaining shares; settlement_change 0 = the confirmed balance already contained the sale. SAVINGS GOAL: if the user sells to secure money for a savings goal (e.g. after the advisor suggested shifting depot money to cash before the target date: "verkauf 5 VWCE fuer die Weltreise"), pass savings_goal_name - the proceeds then stay the goal money on the settlement account (the tool moves the goal share from the depot, up to the proceeds; the card shows the amount; derisk_amount in the result).',
  fields: {
    depot_name: { type: 'string', required: true, description: 'Name of the depot holding the position (e.g. "Testbroker Depot")' },
    symbol: { type: 'string', required: true, description: 'Ticker or crypto symbol of the position as the user names it (e.g. VWCE, BTC)' },
    isin: { type: 'string', description: 'ISIN of the position, only if the user gives it' },
    shares: { type: 'number', required: true, description: 'Number of shares or units to sell (positive)' },
    price_per_share: { type: 'number', default: 0, description: 'Sale price per share or unit as the user states it, with its currency in quote_currency. Never convert or estimate. A price in another currency than the settlement account is rejected by the database: then ask how much was actually credited and call again with total_credited. With total_credited leave it at 0 (= not given).' },
    quote_currency: { type: 'string', description: 'Currency of the sale price (ISO 4217, uppercase), as the user states it. Required with price_per_share: if the user named no currency, ask. Leave it empty with total_credited.' },
    total_credited: { type: 'string', description: 'Net amount actually credited to the settlement account after the order fee, in its currency; the database derives the price per unit. Needed when the sale price is in another currency.' },
    order_fee: { type: 'string', description: 'Order fee in the currency of the settlement account, only if the user mentions one (empty = 0; the card shows it)' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
    savings_goal_name: { type: 'string', description: 'OPTIONAL: name of the savings goal the sale secures money for (the proceeds stay assigned to that goal). Leave EMPTY for a normal sale.' },
  },
  action: 'the book_stock_sell action',
  write: { fn: 'finance.fn_book_stock_sell', role: 'finance_rw' },
  async params({ depot_name, isin, symbol, ...entry }, ctx) {
    const held = await ctx.db.as('finance_rw').fn<Found | { ok: false; reason: string; code: string; candidates?: Json }>('finance.fn_find_holding', { depot_name, isin, symbol });
    if (!held.ok) return { ok: false, error: held.reason, code: held.code, candidates: held.candidates ?? [] };
    // Das gespeicherte Symbol: So heißt die Position auf der Karte und im Buchungstext.
    return withCard({ ...entry, settlement_id: held.settlement_account_id, holding_id: held.holding_id, symbol: held.symbol }, { depot: held.depot_label, currency: held.currency, available: held.available_shares });
  },
  card: (p, preview, { depot, currency, available }) => {
    const pieces = (label: string, value: number) => tpl(label, 'finance.tpl.pieces', { count: { kind: 'number', value, digits: -1 } });
    return {
      title: 'finance.hitl.book_stock_sell', card_kind: 'book',
      lines: lines(
        text('finance.label.symbol', p.symbol),
        text('finance.label.depot', depot),
        pieces('finance.label.available', available),
        pieces('finance.label.sell', p.shares),
        { label: 'finance.label.price', kind: 'money', value: p.price_per_share, currency, unit: true },
        { label: 'finance.label.order_fee', kind: 'money', value: p.order_fee, currency },
        { label: 'finance.label.proceeds_net', kind: 'money', value: preview.proceeds, currency },
        { label: 'core.label.date', kind: 'date', value: p.transaction_date },
        !!p.savings_goal_name && tpl('finance.label.derisk_goal', 'finance.tpl.derisk_goal', { goal: p.savings_goal_name, amount: { kind: 'money', value: preview.derisk_amount, currency } }),
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    sell_tx_id: r.sell_tx_id, settlement_balance: r.settlement_balance, settlement_change: r.settlement_change, proceeds: r.proceeds, remaining_shares: r.remaining_shares,
    derisk_amount: r.derisk_amount, goal_current_amount: r.current_amount,
  }),
});
