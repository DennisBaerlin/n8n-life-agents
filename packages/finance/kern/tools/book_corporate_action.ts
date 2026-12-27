import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, tpl } from '../lib/card_lines.ts';
import { priceStatusAfter } from '../lib/market_prices.ts';
import { findHolding } from '../lib/resolve.ts';
import { resolveYahooSymbol } from '../lib/yahoo.ts';
import type { PriceRef } from '../lib/yahoo.ts';

export default defineWriteTool({
  description: 'Record what a company did to a depot position without a purchase or sale: stock split or reverse split (kind split), new ISIN or exchange into another security (isin_change), spin-off (spin_off: the depot received units of a new company), removed as worthless (write_off). Use it whenever the user reports one; never void or rebook purchases for it. The database computes units and cost per unit: never compute or guess, ask for what is missing (day, ratio, new units). 9 extra shares per share = 10 and 1; ask which way a bare 1:10 goes. A split is missing here but the user says these units already are the new ones: split, 1 and 1. ok:false = nothing saved, relay the reason; code already_booked: do not retry. Shows ONE approval card. Quote shares_after and avg_after. price_status pending = no new price yet (Kurs folgt): say so, never estimate a value. No tax advice. Undo: tool_void_transaction.',
  fields: {
    depot_name: { type: 'string', required: true, description: 'Depot holding the position' },
    position: { type: 'string', required: true, description: 'Its symbol or ISIN as stored' },
    kind: { type: 'string', required: true, description: 'split, isin_change, spin_off or write_off' },
    action_date: { type: 'string', required: true, description: `Day it took effect (${DATE_HINT})` },
    ratio_new: { type: 'string', description: 'Units after, e.g. 10 when 1 share becomes 10; spin_off: new units per ratio_old old ones' },
    ratio_old: { type: 'string', description: 'Units before, e.g. 1' },
    new_isin: { type: 'string', description: 'New ISIN (spin_off: of the new company)' },
    new_name: { type: 'string', description: 'New name (spin_off: of the new company)' },
    new_symbol: { type: 'string', description: 'New ticker, only if the user names it' },
    new_shares: { type: 'string', description: 'spin_off: units received, instead of the ratio' },
    cash_amount: { type: 'string', description: 'Amount the bank credited for a leftover fraction of a unit' },
  },
  action: 'the book_corporate_action action',
  write: { fn: 'finance.fn_book_corporate_action', role: 'finance_rw' },
  async params({ depot_name, position, new_symbol, ...entry }, ctx) {
    const h = await findHolding(ctx, depot_name, position);
    if ('ok' in h) return h;
    const { kind, ratio_new, ratio_old, new_isin } = entry;
    let found: string | undefined;
    let unverified = false;
    if (new_isin || new_symbol) {
      // Vergleich ist der letzte Kurs mal alt : neu, ohne Kurs der Einstand. Das Papier einer Abspaltung hat noch keinen.
      const ref = (await ctx.db.as('finance_rw').one<PriceRef>(
        `SELECT (SELECT jsonb_build_object('price', s.price * q.f, 'price_currency', s.price_currency, 'avg', CASE WHEN s.price IS NULL THEN s.avg_price * q.f END, 'currency', s.currency)
                   FROM finance.fn_holding_price_status(ARRAY[$1::int]) s
                  CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_parse_numeric_or_null($2::jsonb, 'ratio_old', false) / NULLIF(finance.fn_parse_numeric_or_null($2::jsonb, 'ratio_new', false), 0), 1) AS f) q
                  WHERE ($2::jsonb)->>'kind' <> 'spin_off') AS ref, finance.fn_fx_rate_map() AS fx`, [h.holding_id, JSON.stringify({ kind, ratio_new, ratio_old })]))!;
      const quote = await resolveYahooSymbol(ctx, { ...ref, isin: new_isin || h.isin, raw_symbol: new_symbol || h.symbol, provider_symbol: new_symbol, price_currency: h.holding_currency });
      // Ein Vorschlag gilt nur für dieselbe Position; ein genanntes Kürzel gilt immer, dann warnt die Karte.
      if ((kind === 'split' || kind === 'isin_change') && new_isin && quote.adoptable) found = quote.provider_symbol;
      unverified = kind !== 'write_off' && !quote.adoptable;
    }
    return withCard({ ...entry, holding_id: h.holding_id, new_symbol: new_symbol || found }, { h, unverified });
  },
  card: (_p, preview, { h, unverified }) => ({
    title: 'finance.hitl.book_corporate_action', card_kind: 'change',
    lines: lines(
      tpl('finance.label.position', 'finance.tpl.name_symbol', { name: h.name, symbol: h.symbol }),
      unverified && { kind: 'note', value: 'finance.note.quote_symbol_unverified' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({
    transaction_id: r.transaction_id, holding_id: r.holding_id, shares_before: r.shares_before, shares_after: r.shares_after, avg_before: r.avg_before, avg_after: r.avg_after,
    settlement_balance: r.settlement_balance, settlement_change: r.settlement_change, other_depots: r.other_depots || [],
  }),
  after: (_p, r, ctx) => priceStatusAfter(ctx, 'book_corporate_action', r.holding_id),
});
