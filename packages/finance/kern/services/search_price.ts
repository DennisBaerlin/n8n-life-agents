// Sucht für ein Papier ohne Kurs eine Notierung (Knopf „Neuen Kurs suchen lassen“ in der Morgen-Nachricht) oder holt nach der Übernahme den Kurs.
// Was ein Treffer bedeutet und was in den Chat geht, entscheidet finance.fn_price_search_result. Zwilling von
// packages/finance/build/workflows/sub.search_price.ps1.
import { defineService } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { searchWeb } from '../../../core/kern/lib/search_web.ts';
import { refreshMarketPrices } from '../lib/market_prices.ts';
import { resolveYahooSymbol, type PriceRef } from '../lib/yahoo.ts';

interface Gap { name: string; isin: string | null; symbol: string; feed_symbol: string; currency: string; price: number | null; price_currency: string | null; avg_price: number | null }

// Yahoo-Format mit Börsen-Endung. Nur aus dem Antwort-Teil und ohne Adressen: Sonst zählte der Name einer deutschen Seite als „.DE“-Ticker.
const TICKER = /\b[A-Z0-9]{1,12}\.(?:DE|F|SG|MU|BE|DU|HM|HA|L|AS|PA|MI|SW|VI|BR|MC|LS|IR|CO|ST|OL|HE|TO|AX|HK|T)\b/g;
function tickersIn(results: string, current: string): string[] {
  const answer = results.split('=== SOURCES ===')[0]!.replace(/https?:\/\/\S+/gi, ' ').replace(/\bwww\.\S+/gi, ' ').replace(/\b[\w-]+\.(?:com|net|org|io|eu|info)\b/gi, ' ');
  return [...new Set(answer.match(TICKER) ?? [])].filter((t) => t !== current).slice(0, 3);
}

export default defineService({
  timeoutS: 300,
  async run(ctx, { chatId, args }) {
    const holding_id = String(args.holding_id ?? '');
    const result = (step: 'search' | 'web' | 'applied', candidate: JsonObject = {}): Promise<JsonObject> =>
      ctx.write({ fn: 'finance.fn_price_search_result', role: 'finance_rw' }, { chat_id: chatId, holding_id, step, candidate });
    if (args.step === 'applied') {
      // Ohne Kurs sagt die Antwort, dass noch keiner da ist.
      await refreshMarketPrices(ctx).catch(() => { ctx.signal.throwIfAborted(); });
      return result('applied');
    }
    const row = await ctx.db.as('finance_rw').one<{ gap: Gap | null; fx: PriceRef['fx'] }>(
      `SELECT (SELECT g FROM jsonb_array_elements(d.r->'gaps') g WHERE g->>'holding_id' = $1) AS gap, d.r->'fx' AS fx FROM (SELECT finance.fn_price_gaps() AS r) d`, [holding_id]);
    const g = row?.gap;
    if (!g) return result('search');
    // Immer nach der ISIN, auch wenn ein Symbol eingetragen ist: Das liefert gerade nichts.
    const look = (try_symbols?: string) => resolveYahooSymbol(ctx, { isin: g.isin, raw_symbol: g.symbol, price_currency: g.currency, fx: row.fx, ...(try_symbols ? { try_symbols } : {}),
      ref: { price: g.price, price_currency: g.price_currency, avg: g.avg_price, currency: g.currency } });
    const listed = await look();
    const first = await result('search', listed);
    if (first.try_web !== true) return first;
    const web = await searchWeb(ctx, `Yahoo Finance ticker symbols with exchange suffix (for example .DE Xetra, .F Frankfurt, .L London, .AS Amsterdam, .MI Milan) for the security with ISIN ${g.isin} (${g.name}). List the symbols.`);
    const tickers = web.ok ? tickersIn(web.results, g.feed_symbol.toUpperCase()) : [];
    // Ohne Ticker nennt die Antwort den unsicheren Treffer von eben.
    return result('web', tickers.length ? await look(tickers.join(',')) : listed);
  },
});
