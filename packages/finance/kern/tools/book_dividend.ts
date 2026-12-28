import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Book a dividend payment. The dividend is credited to the depot settlement account; the holding is auto-resolved from depot_name + isin (stocks/ETFs) or symbol (crypto, isin empty). Inputs: isin (ISIN for stocks/ETFs, empty for crypto), symbol (ticker or crypto symbol), depot_name, amount (positive, after withholding tax, in the settlement account currency), transaction_date (optional, see its parameter).',
  fields: {
    isin: { type: 'string', description: 'ISIN of the holding (stocks/ETFs). Leave empty for crypto.' },
    symbol: { type: 'string', description: 'Ticker or crypto symbol (e.g. VWCE, BTC). Crypto: always provide. Stock/ETF: leave empty if no ticker is known (the ISIN identifies the position) - never guess one.' },
    depot_name: { type: 'string', required: true, description: 'Exact name of the depot account' },
    amount: { type: 'number', required: true, description: 'Dividend amount in the settlement account currency (positive, net of withholding tax)' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
  },
  action: 'the book_dividend action',
  write: { fn: 'finance.fn_book_dividend', role: 'finance_rw' },
  async params({ isin, symbol, depot_name, amount, transaction_date }, ctx) {
    const depot = await oneAccount(ctx, depot_name, { what: 'Depot', ask: 'Ask the user which exact depot to use.' }, ['stocks_depot', 'crypto_depot']);
    if ('ok' in depot) return depot;
    const db = ctx.db.as('finance_rw');
    const settlement = (await db.one<{ settlement_account_id: number | null; settlement_currency: string | null }>(
      `SELECT d.settlement_account_id, sa.currency AS settlement_currency FROM finance.accounts d
         LEFT JOIN finance.accounts sa ON sa.id = d.settlement_account_id WHERE d.id = $1`, [depot.id]))!;
    const security = isin ?? symbol ?? '';
    const holding = await db.fn<{ ok: boolean; holding_id: number }>('finance.fn_find_holding', { depot_name, isin, symbol });
    if (!holding.ok) return refuse(`No holding for '${security}' in depot '${depot_name}'. Create a position first via tool_book_stock_buy.`);
    return withCard(
      { account_id: settlement.settlement_account_id, amount, transaction_date, holding_id: holding.holding_id, description: `Dividende ${isin ? 'ISIN ' : ''}${security}` },
      { security, depot: depot.label, currency: settlement.settlement_currency ?? undefined });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.book_dividend', card_kind: 'book',
    lines: lines(
      text('finance.label.security', c.security),
      text('finance.label.depot', c.depot),
      { label: 'finance.label.amount_net_of_tax', kind: 'money', value: p.amount, currency: c.currency },
      { label: 'core.label.date', kind: 'date', value: p.transaction_date },
      dbLines(preview),
    ),
  }),
  result: (r, p) => ({ transaction_id: r.transaction_id, holding_id: p.holding_id, account_balance: r.account_balance }),
});
