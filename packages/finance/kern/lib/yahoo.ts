// Notierung und Kurs eines Wertpapiers bei Yahoo Finance (öffentlich, kein Schlüssel). Zwilling von
// packages/finance/build/workflows/sub.resolve_yahoo_symbol.ps1. Jeder Ausfall heißt „nicht geprüft“, nie Fehler: Kauf und Änderung laufen weiter.
import type { Queryable, ReadContext } from '../../../../provisioning/kern/src/types.ts';

export type Listing = { symbol: string; price: number; currency: string; exchange: string; name: string };
type Reach = Pick<ReadContext, 'http' | 'signal'>;
// Fremde Antwort ohne Zusage über ihre Form.
type Raw = Record<string, any>;

async function load({ http, signal }: Reach, url: string, timeoutMs: number): Promise<Raw | null> {
  try {
    const reply = await http.request({ url, timeoutMs, signal });
    return reply.status === 200 ? reply.json<Raw | null>() : null;
  } catch { signal.throwIfAborted(); return null; }
}

// Pence, Cent und Agorot: ein Hundertstel. Jede andere Schreibweise ist keine Währung: lieber kein Kurs als einer in falscher Einheit.
const MINOR: Record<string, string> = { GBp: 'GBP', ZAc: 'ZAR', ILA: 'ILS' };

// null = kein brauchbarer Kurs. traded_on = Handelstag in der Zeit der Börse; er fehlt, wenn Yahoo keine Zeit nennt.
export async function loadListing(ctx: Reach, symbol: string, timeoutMs: number): Promise<{ listing: Listing; traded_on?: string } | null> {
  const chart = await load(ctx, `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(symbol)}?range=1d&interval=1d&lang=en-US&region=US&corsDomain=finance.yahoo.com`, timeoutMs);
  const meta = chart?.chart?.result?.[0]?.meta as Raw | undefined;
  if (!meta) return null;
  const minor = MINOR[meta.currency];
  const currency = minor ?? String(meta.currency);
  const price = Number(meta.regularMarketPrice) / (minor ? 100 : 1);
  if (!(price > 0) || !/^[A-Z]{3}$/.test(currency)) return null;
  const time = Number(meta.regularMarketTime);
  const day = new Date((time + (Number(meta.gmtoffset) || 0)) * 1000);
  const listing = { symbol, price, currency, exchange: String(meta.exchangeName || meta.fullExchangeName || ''), name: String(meta.longName || meta.shortName || '') };
  // Eine Zeit jenseits jedes Datums kostet nur den Tag, nicht den Kurs.
  return time > 0 && !Number.isNaN(day.getTime()) ? { listing, traded_on: day.toISOString().slice(0, 10) } : { listing };
}

// Womit ein gefundener Kurs verglichen wird: letzter Kurs und Einstand der Position, dazu die Wechselkurse (Einheiten je Euro).
export interface PriceRef { ref: { price: number | null; price_currency: string | null; avg: number | null; currency: string | null } | null; fx: Record<string, number> | null }
export async function priceRef(db: Queryable, position: { holding_id?: number; isin?: string }): Promise<PriceRef> {
  return (await db.one<PriceRef>(
    `SELECT (SELECT jsonb_build_object('price', s.price, 'price_currency', s.price_currency, 'avg', s.avg_price, 'currency', s.currency)
               FROM finance.fn_holding_price_status() s WHERE s.holding_id = $1::int OR s.isin = $2::text ORDER BY s.holding_id LIMIT 1) AS ref,
            finance.fn_fx_rate_map() AS fx`, [position.holding_id ?? null, position.isin ?? null]))!;
}

export interface YahooQuery extends Partial<PriceRef> {
  isin?: string | null; raw_symbol?: string; price_currency?: string | null;
  // Kaufkurs in price_currency; zählt nur ohne Einstand.
  price_per_share?: string | number;
  // Vom Nutzer genannt: Nur dieses wird geprüft.
  provider_symbol?: string;
  // Ticker aus der Websuche, mit Komma getrennt, statt der Suche nach der ISIN.
  try_symbols?: string;
}
async function searchIsin(ctx: Reach, isin: string): Promise<string[]> {
  const found = (await load(ctx, `https://query1.finance.yahoo.com/v1/finance/search?q=${encodeURIComponent(isin)}&quotesCount=8&newsCount=0`, 3_000))?.quotes;
  return (Array.isArray(found) ? found as (Raw | null)[] : []).map((x) => x?.symbol as string).filter(Boolean);
}
const upper = (v: string | null | undefined): string => (v ?? '').trim().toUpperCase();

export async function resolveYahooSymbol(ctx: Reach, q: YahooQuery) {
  const isin = (q.isin ?? '').trim();
  const want = upper(q.price_currency);
  const given = (q.provider_symbol ?? '').trim();
  const result = (found: Listing | null, o: { provider_symbol?: string; verified?: boolean; plausible?: boolean; foreign_listing?: boolean; candidates?: Listing[] } = {}) => {
    const { verified = false, plausible = false, foreign_listing = false, candidates = [] } = o;
    return {
      ok: true, verified, provider_symbol: found?.symbol ?? o.provider_symbol ?? (q.raw_symbol ?? '').trim(), market_price: found?.price ?? null, currency: found?.currency ?? null,
      exchange: found?.exchange ?? null, name: found?.name ?? null, candidates, foreign_listing, plausible,
      // Die eine Regel, ob ein Treffer als Kursquelle gespeichert werden darf.
      adoptable: verified || (foreign_listing && plausible),
    };
  };
  const chart = async (symbol: string): Promise<Listing | null> => (await loadListing(ctx, symbol, 3_000))?.listing ?? null;

  // Eine passende Referenz reicht. Der letzte Kurs kann veraltet sein oder von einer falschen Notierung stammen, deshalb zählt auch der Einstand, nur gröber.
  const bought = Number(q.ref?.avg) > 0 ? { price: Number(q.ref!.avg), currency: upper(q.ref!.currency) || want } : { price: Number(q.price_per_share), currency: want };
  const refs = [{ price: Number(q.ref?.price), currency: upper(q.ref?.price_currency) || want, low: 0.8, high: 1.25, rough: false }, { ...bought, low: 0.2, high: 5, rough: true }].filter((r) => r.price > 0);
  const rate = (currency: string): number => (currency === 'EUR' ? 1 : Number(q.fx?.[currency]));
  const isPlausible = (l: Listing): boolean => refs.some((r) => {
    const raw = l.price / r.price;
    const same = !r.currency || l.currency === r.currency;
    const known = rate(l.currency) > 0 && rate(r.currency) > 0;
    // Ohne Wechselkurs vergleicht nur das grobe Band.
    if (!same && !known && !r.rough) return false;
    const ratio = same || !known ? raw : (l.price / rate(l.currency)) / (r.price / rate(r.currency));
    return ratio > r.low && ratio < r.high;
  });

  if (!isin) return result(null);
  if (given) {
    const found = await chart(given);
    if (!found) return result(null, { provider_symbol: given });
    const plausible = isPlausible(found);
    return result(found, { plausible, verified: plausible && (!want || found.currency === want), candidates: [found] });
  }

  const tries = [...new Set((q.try_symbols ?? '').split(',').map(upper).filter(Boolean))];
  let symbols = tries;
  if (!tries.length) {
    symbols = await searchIsin(ctx, isin);
  }
  const candidates: Listing[] = [];
  for (const symbol of symbols.slice(0, 6)) {
    const found = await chart(symbol);
    if (found) candidates.push(found);
  }
  const matching = want ? candidates.filter((l) => l.currency === want) : candidates;
  const pool = matching.length ? matching : candidates;
  const best = pool.find(isPlausible) ?? pool[0];
  if (!best) return result(null);
  const plausible = isPlausible(best);
  // Ein Ticker aus der Websuche hängt nicht an der ISIN: In fremder Währung könnte er ein anderes Papier sein.
  return result(best, { plausible, verified: plausible && matching.length > 0, foreign_listing: !tries.length && matching.length === 0, candidates: candidates.slice(0, 4) });
}

// Schlusskurs am Tag selbst oder am letzten Handelstag der Woche davor, als Vorschlag für den Einstand (Abspaltung, Einbuchung). Nur eine
// Notierung in der gewünschten Währung: Ohne alten Wechselkurs wäre jede andere keine Schätzung. null = nachfragen.
export async function fetchHistoricPrice(ctx: Reach, q: { isin: string; date: string; currency: string }): Promise<number | null> {
  const isin = upper(q.isin);
  const day = q.date.slice(0, 10);
  const end = Date.parse(`${day}T00:00:00Z`) / 1000 + 86_400;
  if (!/^[A-Z0-9]{8,14}$/.test(isin) || !/^\d{4}-\d{2}-\d{2}$/.test(day) || Number.isNaN(end)) return null;
  for (const symbol of (await searchIsin(ctx, isin)).slice(0, 6)) {
    const chart = (await load(ctx, `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(symbol)}?period1=${end - 7 * 86_400}&period2=${end}&interval=1d`, 3_000))?.chart?.result?.[0] as Raw | undefined;
    const currency = chart?.meta?.currency as string;
    const minor = MINOR[currency];
    if ((minor ?? currency) !== upper(q.currency)) continue;
    const close = (chart?.indicators?.quote?.[0]?.close ?? []) as unknown[];
    const last = close.findLastIndex((price, i) => chart!.timestamp?.[i] < end && Number(price) > 0);
    if (last >= 0) return Number(close[last]) / (minor ? 100 : 1);
  }
  return null;
}
