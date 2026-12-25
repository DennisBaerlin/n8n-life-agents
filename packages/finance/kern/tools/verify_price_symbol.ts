// Notierungen eines Wertpapiers nachschlagen. Zwilling von packages/finance/build/workflows/tools/verify_price_symbol.ps1.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';
import { priceRef, resolveYahooSymbol, type PriceRef } from '../lib/yahoo.ts';

export default defineReadTool({
  role: 'finance_ro',
  description: 'READ-ONLY, no approval. Look up where a security is listed so its live price can be fetched: give the ISIN (returns up to 4 listings {symbol, exchange, currency, price}) or a feed symbol the user named (checks just that one). Use it whenever a depot position has no current price - e.g. the import or a buy reports positions_without_price, or the user asks why a position shows no value. Then let the user choose: name the candidates in plain words (exchange, currency, current price; prefer the depot currency), or - if there are none - ask for the ticker as shown on their broker or a Yahoo Finance / justETF link and check that symbol with this tool. Apply the chosen listing with tool_set_holding (provider_symbol = the candidate symbol, quote_currency = its currency). Never leave a position without a price silently: say so and offer this. verified means listed in the wanted currency AND its price fits the position (last price, else purchase price) - a listing whose price does not fit is never verified; name it only as a doubtful match. If there is no fitting candidate, look the ticker up with web_search (query: ISIN + security name + Yahoo Finance ticker with exchange suffix such as .DE) and check EVERY ticker found with this tool (provider_symbol = that ticker) before proposing it - never propose an unchecked ticker. Returns {verified, plausible, adoptable, provider_symbol (only when adoptable = safe to set as price source), candidates}.',
  fields: {
    isin: { type: 'string', description: 'ISIN of the security (12 characters), if known' },
    provider_symbol: { type: 'string', description: 'Feed symbol the user named, e.g. SXR8.DE or CSPX.L' },
    price_currency: { type: 'string', description: 'Wanted price currency (ISO 4217), normally the depot currency, e.g. EUR' },
  },
  async run({ isin, provider_symbol, price_currency }, ctx) {
    // Ohne Vergleichswert ist nichts sicher erkannt; die Notierungen nennt es trotzdem.
    const known = await priceRef(ctx.db.as('finance_ro'), { isin }).catch((): PriceRef => ({ ref: null, fx: null }));
    const y = await resolveYahooSymbol(ctx, { ...known, isin, provider_symbol, raw_symbol: provider_symbol, price_currency: price_currency || known.ref?.currency });
    return { ok: true, verified: y.verified, plausible: y.plausible, adoptable: y.adoptable, provider_symbol: y.adoptable ? y.provider_symbol : '', candidates: y.candidates };
  },
});
