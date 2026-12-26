// Holt den Kurs jeder gehaltenen Position. Für den Zeitplan und gleich nach einer Änderung am Kurs-Symbol. Fehlt ein Kurs, meldet das
// der Zeitplan remind_missing_prices.
import type { CronContext } from '../../../../provisioning/kern/src/types.ts';
import { loadListing } from './yahoo.ts';

export async function refreshMarketPrices(ctx: Pick<CronContext, 'http' | 'db' | 'write' | 'signal'>): Promise<{ symbols: number; upserted: number }> {
  // q = Symbol bei Yahoo, s = Symbol der Position; gespeichert wird immer unter s.
  const held = await ctx.db.as('finance_rw').many<{ s: string; q: string }>(
    'SELECT DISTINCT symbol AS s, finance.fn_feed_symbol(isin, symbol, provider_symbol) AS q FROM finance.depot_holdings WHERE shares > 0');
  const prices: Record<string, number> = {};
  const currencies: Record<string, string> = {};
  const traded_on: Record<string, string> = {};
  for (const { s, q } of held) {
    const found = await loadListing(ctx, q, 15_000);
    if (!found) continue;
    prices[s] = found.listing.price;
    currencies[s] = found.listing.currency;
    if (found.traded_on) traded_on[s] = found.traded_on;
  }
  const r = await ctx.write({ fn: 'finance.fn_upsert_market_prices', role: 'finance_rw' }, { prices, currencies, traded_on, source: 'yahoo' });
  return { symbols: held.length, upserted: Number(r.upserted) };
}
