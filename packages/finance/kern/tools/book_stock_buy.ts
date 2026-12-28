import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { priceStatusAfter } from '../lib/market_prices.ts';
import { oneAccount } from '../lib/resolve.ts';
import { resolveYahooSymbol } from '../lib/yahoo.ts';

interface Depot { settlement_account_id: number | null; currency: string; settlement: string | null; derived_price: string | null }

export default defineWriteTool({
  description: 'Book a stock, ETF, or crypto purchase. Updates average_purchase_price; holding is auto-created if new. ISIN RULE: stocks/ETFs always have an ISIN - provide it; if no ticker is known, leave symbol empty (the ISIN then identifies the position - never guess a ticker). Crypto has no ISIN - leave isin empty and use symbol as the sole identifier. The tool checks the depot type (a stock/ETF with ISIN needs a stocks_depot, crypto without ISIN a crypto_depot) and positive values before the approval card; on ok:false relay the reason - for a wrong depot type offer the matching depot (or tool_create_account if none exists). EXISTING POSITION: when the user reports units they ALREADY HOLD (onboarding, "I have 10 VWCE", a depot statement) set existing_position=true and use their purchase price (Einstand) as price_per_share - or, when they only know the total they paid, pass it as cost_basis_total and leave price_per_share empty (the database computes the price per unit; never divide yourself) - never the current market price. The position is recorded without debiting the settlement account (its balance is already today\'s). Several purchases of a position the depot does not hold yet (a list of dated buys or savings-plan executions) go through tool_import_stage_rows as one stock_buy row per purchase with its date, never as separate normal buys. To correct or replace the units or the individual purchases of a position that was ALREADY taken over, use tool_replace_holding_lots (never void it and re-enter). A real new purchase leaves existing_position empty. BALANCE: the result carries settlement_balance and settlement_change (computed by the database; 0 for a takeover or when the confirmed balance already contains the purchase) - state only these numbers, never infer a debit or credit. ORDER FEE: only if the user mentions one (empty = 0); empty for an existing position. ASSET CLASS: if the user has a published target allocation (financial_planning plan), propose the matching allocation block key as asset_class so the position counts toward rebalancing (a short lowercase key like sp500/world/commodities/bonds/cash; lowercase letters, digits and underscores only). Only set it for the FIRST buy of a new position; leave empty if unsure - it can be assigned later with tool_set_asset_classes. PRICE: the result carries price_status {status ok|stale|missing, price, price_currency, price_as_of, feed_symbol}, read right after the immediate price fetch - always tell the user in one short line whether a current price was found (price and date) or not; if not, offer to find the listing with tool_verify_price_symbol.',
  fields: {
    isin: { type: 'string', description: 'ISIN of the security (stocks/ETFs). Leave empty for crypto - crypto has no ISIN.' },
    symbol: { type: 'string', description: 'Ticker or crypto symbol (e.g. VWCE, BTC). Crypto: always provide. Stock/ETF: leave empty if no ticker is known (the ISIN identifies the position) - never guess one.' },
    name: { type: 'string', description: 'Display name of the security. Only needed if this is the first buy (new holding).' },
    shares: { type: 'number', required: true, description: 'Number of shares or units purchased (positive)' },
    price_per_share: { type: 'number', default: 0, description: 'Price per share or unit as the user states it, with its currency in quote_currency. Never convert or estimate. A price in another currency than the settlement account is rejected by the database: then ask how much was actually debited and call again with cost_basis_total. With cost_basis_total leave it at 0 (= not given).' },
    order_fee: { type: 'string', description: 'Order fee in the same currency as price_per_share (with cost_basis_total: in the currency of the settlement account), only if the user mentions one (empty = 0; the card shows it)' },
    depot_name: { type: 'string', required: true, description: 'Exact name of the depot account (must match the correct type for the asset)' },
    transaction_date: { type: 'string', description: `Booking date (${DATE_HINT}), only if the user names a date (empty = today)` },
    asset_class: { type: 'string', description: 'Optional allocation block key for rebalancing (lowercase letters/digits/underscore, e.g. sp500). Match a target_allocation block key from the financial plan; leave empty if unsure.' },
    provider_symbol: { type: 'string', description: 'Optional Yahoo Finance feed symbol override. Stocks/ETFs: ticker with exchange suffix (VWCE.DE for Xetra / AAPL for US / VWRL.L for London). Crypto: Yahoo TICKER-FIAT (e.g. BTC-EUR; for an ambiguous ticker give the exact one, e.g. UNI7083-USD for Uniswap). Only if the raw ticker is not found by the price feed; leave empty otherwise.' },
    quote_currency: { type: 'string', description: 'Currency of the purchase price (ISO 4217, uppercase). Take it from the currency the user states with the price (e.g. EUR for "165 EUR", USD for "293 dollars"). It picks the right Yahoo listing for the live price and is stored as the position quote currency. Required for a real purchase with price_per_share: if the user named no currency, ask. Leave it empty on a real purchase given with cost_basis_total.' },
    existing_position: { type: 'string', description: 'true when the user already holds these units (taking over an existing position, settlement account NOT debited); leave empty for a real new purchase' },
    cost_basis_total: { type: 'string', description: 'Total amount in the currency of the settlement account; the database derives the price per unit. Real purchase: the amount actually debited, including the order fee, needed when the price is in another currency (leave price_per_share and quote_currency empty). With existing_position: the total paid for these units, when no price per unit is known.' },
  },
  action: 'the book_stock_buy action',
  write: { fn: 'finance.fn_book_stock_buy', role: 'finance_rw' },
  async params({ depot_name, provider_symbol, ...entry }, ctx) {
    const depot = await oneAccount(ctx, depot_name, { what: 'Depot', ask: 'Ask the user which exact depot.' }, ['stocks_depot', 'crypto_depot']);
    if ('ok' in depot) return depot;
    const { cost_basis_total, shares, order_fee, existing_position } = entry;
    const d = (await ctx.db.as('finance_rw').one<Depot>(
      `SELECT d.settlement_account_id, d.currency, finance.fn_account_label(s.emoji, s.account_type, s.name) AS settlement,
              finance.fn_unit_price_from_total(finance.fn_parse_numeric_or_null($2::jsonb, 'cost_basis_total', true)
                - CASE WHEN NULLIF(($2::jsonb)->>'existing_position', '')::boolean IS TRUE THEN 0 ELSE COALESCE(finance.fn_parse_numeric_or_null($2::jsonb, 'order_fee', true), 0) END,
                finance.fn_parse_numeric_or_null($2::jsonb, 'shares', false)) AS derived_price
         FROM finance.accounts d LEFT JOIN finance.accounts s ON s.id = d.settlement_account_id WHERE d.id = $1`,
      [depot.id, JSON.stringify({ cost_basis_total, shares, order_fee, existing_position })]))!;
    const currency = cost_basis_total && existing_position !== 'true' ? d.currency : entry.quote_currency || d.currency;
    const quote = await resolveYahooSymbol(ctx, { isin: entry.isin, raw_symbol: entry.symbol, price_currency: currency, price_per_share: entry.price_per_share || d.derived_price || '', provider_symbol });
    // Ein Gesamtbetrag ist immer in der Währung des Depots, auch bei einer Übernahme; die genannte Währung wählt dann nur die Notierung.
    return withCard({
      ...entry, depot_id: depot.id, settlement_id: d.settlement_account_id, provider_symbol: (quote.adoptable ? quote.provider_symbol : provider_symbol) || undefined,
      listing_currency: quote.foreign_listing ? quote.currency : null,
    }, { depot: depot.label, settlement: d.settlement, currency: cost_basis_total ? d.currency : currency, quote });
  },
  card: (p, preview, { quote, currency, ...c }) => {
    const symbol = p.symbol || p.isin;
    // Kurs und Börse nur, wenn sie zu genau dem Symbol gehören, das gespeichert wird.
    const priced = !!p.provider_symbol && p.provider_symbol === quote.provider_symbol && !!quote.market_price;
    const debited = (preview.effective as { total_debited?: number }).total_debited;
    return {
      title: 'finance.hitl.book_stock_buy', card_kind: 'book',
      lines: lines(
        tpl('finance.label.security', p.isin && symbol !== p.isin ? 'finance.tpl.symbol_isin' : 'finance.tpl.plain', { symbol, isin: p.isin, value: symbol }),
        text('finance.label.designation', p.name || symbol),
        text('finance.label.depot', c.depot),
        text('finance.label.settlement_account', c.settlement),
        { label: 'finance.label.pieces', kind: 'number', value: p.shares, digits: -1 },
        { label: 'finance.label.price', kind: 'money', value: p.price_per_share, currency, unit: true },
        { label: 'finance.label.order_fee', kind: 'money', value: p.order_fee || 0, currency },
        { label: 'finance.label.total_cost', kind: 'money', value: debited ?? Number(p.shares) * Number(p.price_per_share) + Number(p.order_fee || 0), currency },
        text('finance.label.asset_class', p.asset_class),
        tpl('finance.label.quote_symbol', !priced ? 'finance.tpl.quote_symbol_plain' : quote.exchange ? 'finance.tpl.quote_symbol_price_exchange' : 'finance.tpl.quote_symbol_price', {
          symbol: p.provider_symbol || symbol, price: { kind: 'money', value: quote.market_price, currency: quote.currency || currency, unit: true }, exchange: quote.exchange }),
        { label: 'core.label.date', kind: 'date', value: p.transaction_date },
        !quote.adoptable && { kind: 'note', value: 'finance.note.quote_symbol_unverified' },
        quote.foreign_listing && quote.plausible && { kind: 'note', value: 'finance.note.quote_symbol_foreign', params: { currency: quote.currency } },
        p.existing_position === 'true' && { kind: 'note', value: 'finance.note.existing_position' },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    holding_id: r.holding_id, buy_tx_id: r.buy_tx_id, settlement_balance: r.settlement_balance, settlement_change: r.settlement_change, total_shares: r.total_shares, avg_purchase_price: r.avg_purchase_price,
    null_tag: (r.null_tag as { note?: string } | undefined)?.note ?? '',
  }),
  after: (_p, r, ctx) => priceStatusAfter(ctx, 'book_stock_buy', r.holding_id),
});
