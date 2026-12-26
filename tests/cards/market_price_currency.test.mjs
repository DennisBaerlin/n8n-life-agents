// Kurse aus Yahoo in Untereinheiten: London notiert in Pence (GBp), Johannesburg in Cent (ZAc), Tel Aviv in Agorot (ILA).
// Geprueft wird der ausgelieferte Code der drei Workflows; die Antworten sind erfunden. Eine unbekannte Einheit liefert keinen Kurs:
// ohne Waehrungs-Angabe naehme finance.fn_upsert_market_prices die Waehrung des Bestands und der Kurs waere still falsch.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../../packages/finance/workflows/', import.meta.url);
const files = readdirSync(dir);
const codeOf = (workflow, node) => JSON.parse(readFileSync(new URL(files.find((f) => f.endsWith(`-${workflow}.json`)), dir), 'utf8'))
  .nodes.find((n) => n.name === node).parameters.jsCode;
const AsyncFunction = (async () => {}).constructor;
const DAY = '2026-03-02';
const chart = (currency, price) => ({ chart: { result: [{ meta: { currency, regularMarketPrice: price, exchangeName: 'X', longName: 'Beispiel AG' },
  timestamp: [Date.parse(`${DAY}T10:00:00Z`) / 1000], indicators: { quote: [{ close: [price] }] } }] } });
const run = (code, input, quote) => new AsyncFunction('$', code).call(
  { helpers: { httpRequest: async ({ url }) => (url.includes('/search?') ? { quotes: [{ symbol: 'BSP.X' }] } : quote) } },
  () => ({ first: () => ({ json: input }), item: { json: input } }));

const cron = codeOf('agent.finance.cron_refresh_market_prices', 'Fetch prices');
const resolve = codeOf('agent.finance.sub_resolve_yahoo_symbol', 'Resolve');
const historic = codeOf('agent.finance.sub_fetch_historic_price', 'Fetch close');
const ISIN = 'XX0000000001';

for (const [raw, price, ccy, want] of [['GBp', 250, 'GBP', 2.5], ['ZAc', 15000, 'ZAR', 150], ['ILA', 3200, 'ILS', 32], ['USD', 12, 'USD', 12]]) {
  test(`Kurs in ${raw} -> ${want} ${ccy}: taeglicher Abruf, Symbol-Suche, Kurs am Tag`, async () => {
    const day = (await run(cron, { symbols: [{ s: 'BSP', q: 'BSP.X' }] }, chart(raw, price)))[0].json;
    assert.deepEqual([day.prices, day.currencies], [{ BSP: want }, { BSP: ccy }]);
    const found = (await run(resolve, { isin: ISIN, raw_symbol: 'BSP', price_currency: ccy, price_per_share: want }, chart(raw, price)))[0].json;
    assert.deepEqual([found.verified, found.market_price, found.currency], [true, want, ccy]);
    const past = (await run(historic, { isin: ISIN, date: DAY, currency: ccy }, chart(raw, price)))[0].json;
    assert.deepEqual([past.ok, past.price, past.currency], [true, want, ccy]);
  });
}
test('Handelstag des Kurses in der Zeit der Boerse: am Wochenende der Freitag, nicht der Tag des Abrufs', async () => {
  const quote = (time, gmtoffset) => { const q = chart('USD', 12); Object.assign(q.chart.result[0].meta, { regularMarketTime: time, gmtoffset }); return q; };
  const day = async (iso, offset) => (await run(cron, { symbols: [{ s: 'BSP', q: 'BSP.X' }] }, quote(iso && Date.parse(iso) / 1000, offset)))[0].json.traded_on;
  assert.deepEqual(await day('2026-03-06T21:00:00Z', -18000), { BSP: '2026-03-06' });
  assert.deepEqual(await day('2026-03-06T23:30:00Z', 39600), { BSP: '2026-03-07' });
  assert.deepEqual(await day(undefined, undefined), {});
});
for (const raw of ['', 'XYc']) {
  test(`Unbekannte Einheit "${raw}" beim taeglichen Kurs und bei der Suche: kein Kurs`, async () => {
    const day = (await run(cron, { symbols: [{ s: 'BSP', q: 'BSP.X' }] }, chart(raw, 100)))[0].json;
    assert.deepEqual([day.prices, day.currencies], [{}, {}]);
    const found = (await run(resolve, { isin: ISIN, raw_symbol: 'BSP', price_currency: 'EUR', price_per_share: 100 }, chart(raw, 100)))[0].json;
    assert.deepEqual([found.verified, found.market_price, found.provider_symbol], [false, null, 'BSP']);
  });
}
