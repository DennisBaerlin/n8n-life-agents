// Holt den Kurs jeder gehaltenen Position. Für den Zeitplan und gleich nach einer Änderung am Kurs-Symbol. Fehlt ein Kurs, meldet das
// die Morgen-Nachricht (finance.fn_price_gap_morning).
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { AfterContext, CronContext, Json, JsonObject } from '../../../../provisioning/kern/src/types.ts';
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

// Für after: Da ist schon gespeichert, weder ein Abruf noch das Speichern der Kurse darf es als Fehler melden.
export async function refreshAfter(ctx: AfterContext, tool: string): Promise<void> {
  try { await refreshMarketPrices(ctx); } catch (err) {
    ctx.log('tool_error', { run_id: ctx.runId, tool: `finance:${tool}`, code: err instanceof KernError ? err.code : 'internal_error' });
  }
}
// Dazu der Stand der Position fürs Modell: Ob jetzt ein Kurs da ist, sagt price_status. refresh false = nur lesen.
export async function priceStatusAfter(ctx: AfterContext, tool: string, holdingId: Json | undefined, refresh = true): Promise<{ price_status: JsonObject }> {
  if (refresh) await refreshAfter(ctx, tool);
  const row = await ctx.db.as('finance_rw').one<{ st: JsonObject }>(
    `SELECT jsonb_build_object('status', s.status, 'price', s.price, 'price_currency', s.price_currency, 'price_as_of', s.price_as_of, 'feed_symbol', s.feed_symbol) AS st
       FROM finance.fn_holding_price_status(ARRAY[$1::int]) s`, [holdingId]);
  return { price_status: row?.st ?? {} };
}
