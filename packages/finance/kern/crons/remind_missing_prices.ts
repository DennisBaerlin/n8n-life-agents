// Tägliche Erinnerung an Papiere ohne Kurs und an ausgefallene Wechselkurse; für ein Papier sucht der Lauf eine Notierung und schlägt sie vor.
// Zwilling von packages/finance/build/workflows/cron.remind_missing_prices.ps1, nur wartet hier kein Lauf: Der Tipp geht an
// finance.fn_handle_price_gap_cb, der neue Kurs kommt mit dem nächsten Abruf.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import type { CronContext, InlineButton, Renderer } from '../../../../provisioning/kern/src/types.ts';
import { searchWeb } from '../../../core/kern/lib/search_web.ts';
import { resolveYahooSymbol, type PriceRef } from '../lib/yahoo.ts';

const D = 'finance.dialog.';
const FOOTER = 'core.reminders.card_footer';
const KEYS = [FOOTER, ...['fx_feed_down', 'fx_feed_down_never', 'price_feed_down', 'price_gap_missing', 'price_gap_stale', 'price_gap_stale_manual', 'price_gap_found', 'price_gap_maybe',
  'price_gap_none', 'price_gap_split_missing', 'price_gap_split_isin_missing', 'price_gap_exchange_missing', 'price_gap_btn_apply', 'price_gap_btn_later'].map((k) => D + k)];

// Rückgaben von finance.fn_price_gaps und finance.fn_fx_feed_gap.
interface Gap {
  holding_id: number; name: string; isin: string | null; symbol: string; feed_symbol: string; account_label: string; currency: string; status: string;
  price: number | null; price_currency: string | null; price_as_of: string | null; avg_price: number | null; manual: boolean; age_days: number | null;
  split_missing: { date: string; depot: string; ratio_new: number; ratio_old: number; kind: string; isin_new: string | null } | null;
}
interface Found { r: { feed_down: boolean; stale_since: string | null; fx: PriceRef['fx']; gaps: Gap[] }; fx: { feed_down?: boolean; never?: boolean; stale_since?: string | null } | null }

const claimed = async (ctx: CronContext, fn: string, key: string): Promise<boolean> =>
  (await ctx.db.as('finance_rw').one<{ due: boolean }>(`SELECT ${fn}($1) AS due`, [key]))!.due;

// Fehlt nur ein Split oder ist der Kurs von Hand eingetragen, sucht niemand eine Notierung.
function textOnly(r: Renderer, g: Gap): string | null {
  const s = g.split_missing;
  if (s) {
    return r.fill(`${D}price_gap_${!s.isin_new ? 'split' : s.kind === 'split' ? 'split_isin' : 'exchange'}_missing`, { name: g.name, account: g.account_label, depot: s.depot, isin: s.isin_new,
      date: { kind: 'date', value: s.date }, new: { kind: 'number', value: s.ratio_new, digits: -1 }, old: { kind: 'number', value: s.ratio_old, digits: -1 } });
  }
  return g.manual ? r.fill(`${D}price_gap_stale_manual`, { name: g.name, date: { kind: 'date', value: g.price_as_of }, days: { kind: 'number', value: g.age_days } }) : null;
}

// Yahoo-Format mit Börsen-Endung. Nur aus dem Antwort-Teil und ohne Adressen: Sonst zählte der Name einer deutschen Seite als „.DE“-Ticker.
const TICKER = /\b[A-Z0-9]{1,12}\.(?:DE|F|SG|MU|BE|DU|HM|HA|L|AS|PA|MI|SW|VI|BR|MC|LS|IR|CO|ST|OL|HE|TO|AX|HK|T)\b/g;
function tickersIn(results: string, current: string): string[] {
  const answer = results.split('=== SOURCES ===')[0]!.replace(/https?:\/\/\S+/gi, ' ').replace(/\bwww\.\S+/gi, ' ').replace(/\b[\w-]+\.(?:com|net|org|io|eu|info)\b/gi, ' ');
  return [...new Set(answer.match(TICKER) ?? [])].filter((t) => t !== current).slice(0, 3);
}

async function proposal(ctx: CronContext, r: Renderer, g: Gap, fx: PriceRef['fx']): Promise<{ text: string; buttons: InlineButton[][] }> {
  const current = g.feed_symbol.toUpperCase();
  const look = async (try_symbols?: string) => {
    // Immer nach der ISIN, auch wenn ein Symbol eingetragen ist: Das liefert gerade nichts.
    const y = await resolveYahooSymbol(ctx, { isin: g.isin, raw_symbol: g.symbol, price_currency: g.currency, fx, ...(try_symbols ? { try_symbols } : {}),
      ref: { price: g.price, price_currency: g.price_currency, avg: g.avg_price, currency: g.currency } });
    const symbol = y.provider_symbol.toUpperCase();
    const quoted = !!g.isin && !!symbol && symbol !== current && Number(y.market_price) > 0;
    return { ...y, symbol, quoted, accept: quoted && y.adoptable };
  };
  let y = await look();
  if (!y.accept && g.isin) {
    const web = await searchWeb(ctx, `Yahoo Finance ticker symbols with exchange suffix (for example .DE Xetra, .F Frankfurt, .L London, .AS Amsterdam, .MI Milan) for the security with ISIN ${g.isin} (${g.name}). List the symbols.`);
    const tickers = web.ok ? tickersIn(web.results, current) : [];
    if (tickers.length) y = await look(tickers.join(','));
  }

  const params = { name: g.name, account: g.account_label, feed: g.feed_symbol };
  const head = g.status === 'stale' ? r.fill(`${D}price_gap_stale`, { ...params, date: { kind: 'date', value: g.price_as_of } }) : r.fill(`${D}price_gap_missing`, params);
  const price = { kind: 'money', value: y.market_price, currency: y.currency, unit: true };
  if (y.accept) {
    const apply = { text: r.text(`${D}price_gap_btn_apply`), data: `pgap:a:${g.holding_id}:${y.symbol}:${y.currency}:${g.feed_symbol}` };
    const later = { text: r.text(`${D}price_gap_btn_later`), data: `pgap:l:${g.holding_id}` };
    return { text: [head, r.fill(`${D}price_gap_found`, { symbol: y.symbol, listing: y.name || y.symbol, exchange: y.exchange || '', price }), r.text(FOOTER)].join('\n\n'),
      // Mehr als 64 Zeichen nimmt Telegram nicht: Dann nennt die Nachricht das Symbol, und der Nutzer schreibt es.
      buttons: [Buffer.byteLength(apply.data) > 64 ? [later] : [apply, later]] };
  }
  const maybe = y.quoted ? [r.fill(`${D}price_gap_maybe`, { symbol: y.symbol, listing: y.name || y.exchange || y.symbol, price })] : [];
  return { text: [head, ...maybe, r.fill(`${D}price_gap_none`, { name: g.name }), r.text(FOOTER)].join('\n\n'), buttons: [] };
}

export default defineCron({
  scheduleKey: 'remind_missing_prices',
  enableKey: 'remind_missing_prices',
  timeoutS: 300,
  async run(ctx) {
    const { r: doc, fx } = (await ctx.db.as('finance_rw').one<Found>('SELECT finance.fn_price_gaps() AS r, finance.fn_fx_feed_gap() AS fx'))!;
    const r = await ctx.texts({ keys: KEYS });
    const send = (text: string, buttons: InlineButton[][] = []) => ctx.tg.sendText(ctx.ownerChatId, text, buttons.length ? { buttons } : {});
    const since = (key: string, day: string | null | undefined): string => r.fill(D + key, { date: { kind: 'date', value: day ?? null } });
    let failure: unknown = null;
    let sent = 0;
    // Fallen beide Dienste aus, kommen beide Meldungen.
    async function feedDown(feed: 'fx' | 'prices', head: () => string): Promise<void> {
      try {
        if (!await claimed(ctx, 'finance.fn_feed_down_claim', feed)) return;
        await send(`${head()}\n\n${r.text(FOOTER)}`);
        sent += 1;
      } catch (err) { ctx.signal.throwIfAborted(); failure ??= err; }
    }
    if (fx?.feed_down) await feedDown('fx', () => (fx.never ? r.text(`${D}fx_feed_down_never`) : since('fx_feed_down', fx.stale_since)));
    if (doc.feed_down) await feedDown('prices', () => since('price_feed_down', doc.stale_since));
    else {
      for (const g of doc.gaps) {
        // Der Merker steht erst direkt vor der eigenen Nachricht: So verschluckt keine Lücke die nächste.
        if (!await claimed(ctx, 'finance.fn_price_gap_claim', String(g.holding_id))) continue;
        const plain = textOnly(r, g);
        const { text, buttons } = plain ? { text: `${plain}\n\n${r.text(FOOTER)}`, buttons: [] } : await proposal(ctx, r, g, doc.fx);
        await send(text, buttons).then(() => { sent += 1; }, () => {});
      }
    }
    if (failure) throw failure;
    return { gaps: doc.gaps.length, sent };
  },
});
