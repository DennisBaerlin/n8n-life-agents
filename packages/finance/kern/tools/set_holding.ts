// Stammdaten einer Depot-Position ändern, dazu Kurs und Wechselkurs von Hand. Zwilling von packages/finance/build/workflows/tools/set_holding.ps1.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, KernError, withCard, type Json, type JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { refreshMarketPrices } from '../lib/market_prices.ts';
import { findHolding } from '../lib/resolve.ts';
import { priceRef, resolveYahooSymbol } from '../lib/yahoo.ts';

// Ergebnis der Yahoo-Suche, soweit die Karte es zeigt.
interface Quote { price: number | null; currency: string | null; unverified: boolean; foreign: boolean }

export default defineWriteTool({
  description: 'Edit the METADATA of an existing depot position (display name, ticker symbol, ISIN, currency, asset_class, provider_symbol, quote_currency) - e.g. to fix a position whose price is not being fetched (stock split, spin-off or a new ISIN given by the company: tool_book_corporate_action). It does NOT change shares or average purchase price (those are derived from the transactions; to replace a taken-over position by its individual purchases or to change its units use tool_replace_holding_lots; to fix real bookings correct the underlying transactions, not here). Identify the position by depot_name + position (its CURRENT symbol or ISIN as the user names it) - the tool finds it itself (no own lookup); unknown/ambiguous -> ok:false with candidates, ask the user which one. Only passed fields change. Required: depot_name, position. Optional (the NEW values): new_name, symbol, isin, currency, asset_class, provider_symbol, quote_currency. asset_class is the allocation block key for rebalancing (lowercase letters/digits/underscore, e.g. sp500); to tag positions to the plan (one or several) use tool_set_asset_classes instead. provider_symbol/quote_currency fix the live price feed when a position shows no current price. Returns ok:false if the change would duplicate another holding identity (ISIN/symbol) in the same depot, or if asset_class/quote_currency has an invalid format. On success price_status {status ok|stale|missing|pending, price, price_currency, price_as_of, feed_symbol} tells whether the position now has a current price - say so in one short line (price and date, or that it is still missing).',
  action: 'the set_holding action',
  fields: {
    depot_name: { type: 'string', required: true, description: 'Name of the depot holding the position (e.g. "Testbroker Depot")' },
    position: { type: 'string', required: true, description: 'The position as it is CURRENTLY stored: its symbol or ISIN as the user names it (e.g. VWCE or IE00BK5BQT80)' },
    new_name: { type: 'string', description: 'New display name' },
    symbol: { type: 'string', description: 'New ticker or crypto symbol' },
    isin: { type: 'string', description: 'New ISIN' },
    currency: { type: 'string', description: 'New ISO 4217 currency code' },
    asset_class: { type: 'string', description: 'Allocation block key for rebalancing (lowercase letters/digits/underscore, e.g. sp500). Match a target_allocation block key from the financial plan.' },
    provider_symbol: { type: 'string', description: 'Yahoo Finance feed symbol override. Stocks/ETFs: ticker with exchange suffix (VWCE.DE for Xetra, AAPL for US (no suffix), VWRL.L for London). Crypto: Yahoo TICKER-FIAT (e.g. BTC-EUR; for an ambiguous ticker give the exact one, e.g. UNI7083-USD for Uniswap). Set this ONLY when a position shows no current price (the raw ticker is not found by the feed). Leave empty otherwise.' },
    quote_currency: { type: 'string', description: 'Currency the live price is quoted in (ISO 4217, uppercase, e.g. EUR or USD). Set it to fix which Yahoo listing/currency the position uses for live prices.' },
    price: { type: 'string', description: 'Price per unit the user names for a position without a feed price, raw (e.g. 12,40); empty = unchanged.' },
    price_date: { type: 'string', description: `Day of the price (${DATE_HINT}); empty = today.` },
    fx_rate: { type: 'string', description: 'Exchange rate the user names for the price currency, raw (e.g. 3,95); empty = unchanged.' },
    fx_rate_unit: { type: 'string', description: 'units_per_eur (1 euro = X units) or eur_per_unit (1 unit = X euro), as said; never invert.' },
    fx_rate_date: { type: 'string', description: `Day of the rate (${DATE_HINT}); empty = today.` },
  },
  write: { fn: 'finance.fn_set_holding', role: 'finance_rw' },
  async params({ depot_name, position, new_name, ...i }, ctx) {
    const h = await findHolding(ctx, depot_name, position);
    if ('ok' in h) return h;
    let feed: string | undefined;
    let quote: Quote | null = null;
    if (i.symbol || i.isin || i.provider_symbol) {
      const symbol = i.symbol || h.symbol;
      const isin = i.isin || h.isin;
      const y = await resolveYahooSymbol(ctx, {
        ...await priceRef(ctx.db.as('finance_rw'), { holding_id: h.holding_id }), isin, raw_symbol: symbol, provider_symbol: i.provider_symbol, price_currency: i.quote_currency || h.holding_currency });
      // Ein altes Kurs-Symbol darf ein neues Symbol oder eine neue ISIN nicht überleben, und leeren kann die fn das Feld nicht. Ohne sicheren
      // Treffer gilt deshalb die Regel von finance.fn_feed_symbol für das neue Symbol.
      feed = i.provider_symbol || (y.adoptable ? y.provider_symbol : isin ? symbol : `${symbol}-EUR`);
      quote = {
        price: i.provider_symbol || y.adoptable ? y.market_price : null, currency: y.currency || i.quote_currency || h.holding_currency,
        unverified: !y.adoptable, foreign: y.foreign_listing && y.plausible,
      };
    }
    // refresh_prices ist nur für after: Dort sieht ein genanntes Kurs-Symbol aus wie ein berechnetes. Die fn übergeht den Schlüssel.
    return withCard({ ...i, holding_id: h.holding_id, name: new_name, provider_symbol: feed, refresh_prices: !!(i.symbol || i.provider_symbol) }, { h, quote });
  },
  card(p, preview, { h, quote }) {
    const manual = { price: preview.price_manual as JsonObject | undefined, fx: preview.fx_manual as JsonObject | undefined };
    const changed = (label: string, from: Json, to: string | undefined) => !!to && tpl(label, 'finance.tpl.change', { from, to });
    return {
      title: 'finance.hitl.set_holding', card_kind: 'change',
      lines: lines(
        tpl('finance.label.position', 'finance.tpl.name_symbol', { name: h.name, symbol: h.symbol }),
        !!p.name && text('finance.label.new_name', p.name),
        changed('finance.label.symbol', h.symbol, p.symbol),
        changed('finance.label.isin', h.isin, p.isin),
        !!p.currency && text('core.label.currency', p.currency),
        !!p.asset_class && text('finance.label.asset_class', p.asset_class),
        quote && tpl('finance.label.quote_symbol', quote.price ? 'finance.tpl.quote_symbol_price' : 'finance.tpl.quote_symbol_plain',
          { symbol: p.provider_symbol, price: { kind: 'money', value: quote.price, currency: quote.currency, unit: true } }),
        !!p.quote_currency && text('finance.label.quote_currency', p.quote_currency),
        quote?.unverified && { kind: 'note', value: 'finance.note.quote_symbol_unverified' },
        quote?.foreign && { kind: 'note', value: 'finance.note.quote_symbol_foreign', params: { currency: quote.currency } },
        manual.price && { kind: 'note', value: 'finance.hitl.line.price_manual',
          params: { price: { kind: 'money', value: manual.price.price, currency: manual.price.currency, unit: true }, date: { kind: 'date', value: manual.price.as_of } } },
        manual.fx && { kind: 'note', value: 'finance.hitl.line.fx_manual',
          params: { rate: { kind: 'number', digits: -1, value: manual.fx.rate }, currency: manual.fx.currency, date: { kind: 'date', value: manual.fx.as_of } } },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({ holding_id: r.holding_id }),
  // Die Änderung ist gespeichert: Weder ein Abruf noch das Speichern der Kurse darf sie als Fehler melden. Ob jetzt ein Kurs da ist, sagt der Status.
  async after(p, r, ctx) {
    if (p.refresh_prices) {
      try { await refreshMarketPrices(ctx); } catch (err) {
        ctx.log('tool_error', { run_id: ctx.runId, tool: 'finance:set_holding', code: err instanceof KernError ? err.code : 'internal_error' });
      }
    }
    const row = await ctx.db.as('finance_rw').one<{ st: JsonObject }>(
      `SELECT jsonb_build_object('status', s.status, 'price', s.price, 'price_currency', s.price_currency, 'price_as_of', s.price_as_of, 'feed_symbol', s.feed_symbol) AS st
         FROM finance.fn_holding_price_status(ARRAY[$1::int]) s`, [r.holding_id]);
    return { price_status: row?.st ?? {} };
  },
});
