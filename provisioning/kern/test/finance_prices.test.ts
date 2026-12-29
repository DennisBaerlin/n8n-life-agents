// Kurse: Yahoo-Suche, Kurs-Symbol prüfen und setzen, die Abrufe und der Vermögensstand. Maßstab sind die Knoten der letzten n8n-Abläufe
// (fixtures/shipped/finance_prices.json). Yahoo, der Kurs-Dienst und die Zentralbank sind Attrappen.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { fetchHistoricPrice, loadListing, resolveYahooSymbol } from '../../../packages/finance/kern/lib/yahoo.ts';
import type { YahooQuery } from '../../../packages/finance/kern/lib/yahoo.ts';
import { KernError } from '../src/types.ts';
import type { HttpClient, HttpRequest, Json, JsonObject } from '../src/types.ts';
import { cronBench } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { mocks, OWNER } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { builtNodes, evaluate, nodeOf, renderCard, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

// ---- Gegenstellen -------------------------------------------------------------------------------------------------
// Zahl = Status ohne lesbaren Inhalt, null = Zeitlimit.
type Reply = Json | undefined;
let calls: HttpRequest[] = [];
let quotes: string[] | number = [];
let listings: Record<string, JsonObject | number | null> = {};
let feeds: (url: URL) => Reply = () => 503;
const http: HttpClient = { async request(req) {
  calls.push({ url: req.url, timeoutMs: req.timeoutMs });
  const url = new URL(req.url);
  let reply: Reply;
  if (url.host !== 'query1.finance.yahoo.com') reply = feeds(url);
  else if (url.pathname === '/v1/finance/search') reply = typeof quotes === 'number' ? quotes : { quotes: [...quotes.map((symbol) => ({ symbol })), {}, null] };
  else {
    const meta = listings[decodeURIComponent(url.pathname.split('/').at(-1)!)];
    reply = meta === null || typeof meta === 'number' ? meta : { chart: { result: meta ? [{ meta }] : null } };
  }
  if (reply === null || reply === undefined) throw new KernError('http', 'http_timeout');
  return { status: typeof reply === 'number' ? reply : 200, contentType: 'application/json', body: Buffer.alloc(0),
    json<T>() { if (typeof reply === 'number') throw new KernError('http', 'http_invalid_json'); return reply as T; } };
} };
const paths = () => calls.map((c) => c.url.replace('https://query1.finance.yahoo.com/', '').replace(/\?range=.*/, ''));

// Ein gebauter Code-Knoten, der selbst abruft; dieselben Gegenstellen wie oben.
async function shippedCode(workflow: string, node: string, items: Record<string, JsonObject>): Promise<JsonObject> {
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (...args: unknown[]) => Promise<{ json: JsonObject }[]>;
  const helpers = { async httpRequest(o: { url: string; timeout: number }) {
    const reply = await http.request({ url: o.url, timeoutMs: o.timeout });
    if (reply.status !== 200) throw new Error(String(reply.status));
    return reply.json();
  } };
  const $ = (from: string) => { const item = { json: items[from] ?? assert.fail(`${node} liest ${from}`) }; return { item, first: () => item }; };
  return (await new AsyncFunction('$', nodeOf(builtNodes('finance', workflow), node).parameters.jsCode!).call({ helpers }, $))[0]!.json;
}
const shippedMatch = (start: JsonObject) => shippedCode('sub_resolve_yahoo_symbol', 'Resolve', { Start: start });

// ---- Aufbau -------------------------------------------------------------------------------------------------------
let b: ToolBench;
let m: Mocks;
let c: CronBench;
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_prices', http });
  m = await mocks();
  c = cronBench(b, m, { http });
  await b.admin.many("SELECT finance.fn_ensure_currency('USD')");
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('Kern Konto', 'cash', 'EUR', 'active')");
  await b.admin.many(`INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    SELECT v.name, v.type::finance.account_type, 'EUR', 'active', a.id FROM finance.accounts a, (VALUES ('Kern Depot', 'stocks_depot'), ('Kern Krypto', 'crypto_depot')) v(name, type) WHERE a.name = 'Kern Konto'`);
});
after(async () => { await m?.stop(); await b?.drop(); });
beforeEach(async () => {
  [calls, quotes, listings, feeds] = [[], [], {}, () => 503];
  b.alerts.length = 0;
  b.log.length = 0;
  for (const table of ['market_prices', 'fx_rates', 'depot_holdings']) await b.admin.many(`DELETE FROM finance.${table}`);
  await b.admin.many(`INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency, provider_symbol)
    SELECT a.id, v.isin, v.symbol, v.name, v.shares, v.avg, 'EUR', v.feed FROM finance.accounts a JOIN (VALUES
      ('Kern Depot', 'IE00TEST0001', 'KERNA', 'Fonds A', 2, 50, 'KERNA.DE'), ('Kern Depot', 'IE00TEST0002', 'KERNB', 'Fonds B', 3, 40, NULL), ('Kern Krypto', NULL, 'KERNC', 'Testcoin', 1.5, 20, NULL)
    ) v(account, isin, symbol, name, shares, avg, feed) ON v.account = a.name`);
  await b.admin.many("INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source) VALUES ('EUR', 'USD', 1.25, current_date - 5, 'ecb')");
  await c.reset();
});
// Solange work läuft, gibt es die Funktion nicht: ein technischer Fehler der Datenbank.
async function without<T>(fn: string, args: string, work: () => Promise<T>): Promise<T> {
  await b.admin.many(`ALTER FUNCTION finance.${fn}(${args}) RENAME TO ${fn}_off`);
  try { return await work(); } finally { await b.admin.many(`ALTER FUNCTION finance.${fn}_off(${args}) RENAME TO ${fn}`); }
}

// ---- Suche nach der Notierung -------------------------------------------------------------------------------------
const ISIN = 'IE00TEST0001';
const at = (regularMarketPrice: number | string, currency = 'EUR', more: JsonObject = {}): JsonObject => ({ regularMarketPrice, currency, ...more });
const last = (price: number, price_currency: string | null = 'EUR') => ({ price, price_currency, avg: null, currency: null });
const cost = (avg: number, currency: string | null = 'EUR') => ({ price: null, price_currency: null, avg, currency });
const eur = (query: YahooQuery): YahooQuery => ({ isin: ISIN, raw_symbol: 'ROH', price_currency: 'EUR', ...query });
const NONE = { provider_symbol: 'ROH', verified: false, plausible: false, foreign_listing: false, adoptable: false, market_price: null, candidates: [] };

const SEARCHES: { name: string; query: YahooQuery; quotes?: string[] | number; listings?: typeof listings; want: JsonObject; calls?: number }[] = [
  { name: 'Wunschwährung vor Reihenfolge', query: eur({ ref: last(100), fx: { USD: 1.25 } }), quotes: ['A', 'A.DE'],
    listings: { A: at(125, 'USD', { fullExchangeName: 'NYSE', shortName: 'Kurz' }), 'A.DE': at(101, 'EUR', { exchangeName: 'GER', fullExchangeName: 'XETRA', longName: 'Lang', shortName: 'Kurz' }) },
    want: { provider_symbol: 'A.DE', verified: true, adoptable: true, foreign_listing: false, exchange: 'GER', name: 'Lang' } },
  { name: 'darin die erste plausible', query: eur({ ref: last(100) }), quotes: ['A.F', 'A.DE'], listings: { 'A.F': at(9), 'A.DE': at(99) }, want: { provider_symbol: 'A.DE', verified: true } },
  { name: 'keine plausible: die erste, nicht annehmbar', query: eur({ ref: last(100) }), quotes: ['A.F', 'A.DE'], listings: { 'A.F': at(9), 'A.DE': at(8) }, want: { provider_symbol: 'A.F', verified: false, adoptable: false } },
  { name: 'nur Fremdwährung, in Euro verglichen', query: eur({ ref: last(100), fx: { USD: 1.25 } }), quotes: ['A'], listings: { A: at(125, 'USD') }, want: { provider_symbol: 'A', verified: false, plausible: true, foreign_listing: true, adoptable: true } },
  { name: 'ohne Wechselkurs zählt das enge Band nicht', query: eur({ ref: last(100) }), quotes: ['A'], listings: { A: at(100, 'USD') }, want: { plausible: false, foreign_listing: true, adoptable: false } },
  { name: 'ohne Wechselkurs vergleicht der Einstand roh', query: eur({ ref: cost(100) }), quotes: ['A'], listings: { A: at(125, 'USD') }, want: { plausible: true, adoptable: true } },
  ...[['GBp', 'GBP'], ['ZAc', 'ZAR'], ['ILA', 'ILS']].map(([unit, currency]) => (
    { name: `Untereinheit ${unit}`, query: eur({ price_currency: currency!.toLowerCase(), ref: last(50, currency) }), quotes: ['A'], listings: { A: at(5000, unit) }, want: { verified: true, market_price: 50, currency } })),
  { name: 'unbekannte Einheit ist keine Notierung', query: eur({ ref: last(100) }), quotes: ['A', 'B', 'C'], listings: { A: at(100, 'eur'), B: at(100, ''), C: at(100, 'EURO') }, want: NONE },
  { name: 'Einstand reicht neben einem unpassenden letzten Kurs', query: eur({ ref: { ...cost(60), price: 1, price_currency: 'EUR' } }), quotes: ['A'], listings: { A: at(100) }, want: { verified: true } },
  { name: 'Kaufkurs statt Einstand', query: eur({ price_per_share: '60' }), quotes: ['A'], listings: { A: at(100) }, want: { verified: true } },
  { name: 'Einstand geht vor Kaufkurs', query: eur({ ref: cost(1), price_per_share: 100 }), quotes: ['A'], listings: { A: at(100) }, want: { plausible: false } },
  { name: 'Referenz ohne Währung gilt in der Wunschwährung', query: eur({ price_currency: 'USD', ref: last(100, null), fx: { USD: 1.25 } }), quotes: ['A'], listings: { A: at(80) }, want: { plausible: true, foreign_listing: true } },
  { name: 'ganz ohne Währung', query: eur({ price_currency: '', ref: last(100, null) }), quotes: ['A'], listings: { A: at(100, 'USD') }, want: { verified: true, foreign_listing: false } },
  { name: 'ohne Referenz nie plausibel', query: eur({}), quotes: ['A'], listings: { A: at(100) }, want: { provider_symbol: 'A', plausible: false, verified: false } },
  { name: 'höchstens 6 Notierungen, davon 4 genannt', query: eur({ ref: last(100) }), quotes: ['A', 'B', 'C', 'D', 'E', 'F', 'G'], calls: 7,
    listings: Object.fromEntries('ABCDEFG'.split('').map((s) => [s, at(s === 'G' ? 100 : 1)])), want: { provider_symbol: 'A', plausible: false } },
  { name: 'Ticker aus der Websuche nie in Fremdwährung', query: eur({ try_symbols: ' a.de, A.DE ,b', ref: last(100), fx: { USD: 1.25 } }), listings: { B: at(125, 'USD') }, calls: 2,
    want: { provider_symbol: 'B', plausible: true, foreign_listing: false, adoptable: false } },
  { name: 'Ticker aus der Websuche in Wunschwährung', query: eur({ try_symbols: 'A.DE', ref: last(100) }), listings: { 'A.DE': at(100) }, calls: 1, want: { verified: true } },
  { name: 'genanntes Symbol: nur dieses', query: eur({ provider_symbol: ' A/B ', ref: last(100) }), quotes: ['X'], listings: { 'A/B': at(100) }, calls: 1, want: { provider_symbol: 'A/B', verified: true } },
  { name: 'genanntes Symbol in anderer Währung', query: eur({ provider_symbol: 'A', ref: last(100), fx: { USD: 1.25 } }), listings: { A: at(125, 'USD') }, want: { verified: false, plausible: true, foreign_listing: false, adoptable: false } },
  { name: 'genanntes Symbol unbekannt', query: eur({ provider_symbol: 'A', ref: last(100) }), want: { ...NONE, provider_symbol: 'A' } },
  { name: 'ohne ISIN kein Abruf', query: eur({ isin: null, provider_symbol: 'A', ref: last(100) }), listings: { A: at(100) }, want: NONE, calls: 0 },
  { name: 'Suche antwortet 429', query: eur({ ref: last(100) }), quotes: 429, want: NONE, calls: 1 },
  { name: 'ein Abruf 429, einer im Zeitlimit, einer ohne Preis: der nächste zählt', query: eur({ ref: last(100) }), quotes: ['A', 'B', 'C', 'D'], listings: { A: 429, B: null, C: at(0), D: at(100) }, want: { provider_symbol: 'D', verified: true } },
  { name: 'keine Notierung lesbar', query: eur({ ref: last(100) }), quotes: ['A', 'B'], listings: { A: 500, B: at('n/a') }, want: NONE },
  // Die Ränder gehören nicht dazu.
  ...([[last(100), 80, 125], [cost(100), 20, 500]] as const).flatMap(([ref, lo, hi]) => ([[lo, false], [lo + 0.01, true], [hi - 0.01, true], [hi, false]] as const).map(([price, plausible]) => (
    { name: `Band ${lo} bis ${hi}: ${price}`, query: eur({ ref }), quotes: ['A'], listings: { A: at(price) }, want: { plausible } }))),
];
test('Yahoo-Suche: jede Regel, und Ergebnis und Abrufe wie im letzten n8n-Ablauf', async () => {
  const str = (v: Json | undefined): string => (v === null || v === undefined ? '' : String(v));
  const signal = new AbortController().signal;
  const play = (s: (typeof SEARCHES)[number]) => { [quotes, listings, calls] = [s.quotes ?? [], s.listings ?? {}, []]; };
  const built = await b.recorded('Yahoo-Suche', async () => {
    const list: { name: string; found: JsonObject; asked: HttpRequest[] }[] = [];
    for (const s of SEARCHES) {
      play(s);
      const { ref, fx, ...flat } = s.query;
      const found = await shippedMatch({ ...flat, ref_price: str(ref?.price), ref_currency: str(ref?.price_currency), cost_price: str(ref?.avg), cost_currency: str(ref?.currency), fx_rates: JSON.stringify(fx ?? {}) });
      list.push({ name: s.name, found, asked: calls });
    }
    return list;
  });
  assert.deepEqual(built.map((x) => x.name), SEARCHES.map((s) => s.name));
  for (const [i, s] of SEARCHES.entries()) {
    play(s);
    const own = await resolveYahooSymbol({ http, signal }, s.query);
    const asked = calls;
    assert.deepEqual(own, built[i]!.found, s.name);
    assert.deepEqual(asked, built[i]!.asked, s.name);
    assert.deepEqual(Object.fromEntries(Object.keys(s.want).map((k) => [k, (own as JsonObject)[k]])), s.want, s.name);
    if (s.calls !== undefined) assert.equal(asked.length, s.calls, s.name);
    assert.ok(own.candidates.length <= 4);
  }
});
test('Yahoo-Suche: ein abgebrochener Lauf fragt nicht weiter', async () => {
  const stop = new AbortController();
  const cut: HttpClient = { async request(req) { calls.push(req); stop.abort(); throw stop.signal.reason; } };
  await assert.rejects(resolveYahooSymbol({ http: cut, signal: stop.signal }, eur({ try_symbols: 'A,B' })), { name: 'AbortError' });
  assert.equal(calls.length, 1);
});

// ---- Werkzeuge ----------------------------------------------------------------------------------------------------
// Alles, was der gebaute Ablauf vor der Karte liest: seine Abfragen, seine Angaben an die Yahoo-Suche und deren Ergebnis.
async function shippedReads(name: string, input: JsonObject): Promise<Record<string, JsonObject>> {
  const nodes = builtNodes('finance', `tool_${name}`);
  const rows: Record<string, JsonObject> = { Start: { ...Object.fromEntries(Object.keys(b.tool(name).def.fields).map((f) => [f, ''])), ...input, chat_id: String(OWNER) } };
  for (const node of ['Find Holding', 'Load price reference', 'Resolve Yahoo symbol', 'Dry run']) {
    const p = nodes.find((n) => n.name === node)?.parameters;
    if (!p) continue;
    if (p.query) rows[node] = (await b.admin.one<JsonObject>(p.query.replace(/^=/, ''), [evaluate(p.options!.queryReplacement!, rows)]))!;
    else rows[node] = await shippedMatch(Object.fromEntries(Object.entries(p.workflowInputs!.value!).map(([k, v]) => [k, evaluate(v, rows)])) as JsonObject);
    if (node === 'Find Holding' && !(rows[node]!.r as JsonObject).ok) break;
  }
  return rows;
}
const shippedFields = (name: string, node: string, rows: Record<string, JsonObject>, $json: JsonObject = {}): JsonObject =>
  Object.fromEntries(nodeOf(builtNodes('finance', `tool_${name}`), node).parameters.assignments!.assignments.map((a) => [a.name, a.name === 'ok' ? a.value === 'true' : evaluate(a.value, rows, { $json })])) as JsonObject;

test('verify_price_symbol: Antwort wie im letzten n8n-Ablauf; Vergleichswert ist die gehaltene Position', async () => {
  quotes = ['KERNB', 'KERNB.DE'];
  // 220 USD passen nur umgerechnet zum Einstand von 40 EUR.
  listings = { KERNB: at(220, 'USD'), 'KERNB.DE': at(41, 'EUR', { exchangeName: 'GER' }) };
  const answers: JsonObject[] = [];
  for (const input of [{ isin: 'IE00TEST0002' }, { isin: 'IE00TEST0002', price_currency: 'usd' }, { isin: 'IE00TEST0002', provider_symbol: 'KERNB' }, { isin: 'IE00TEST0099' }, { provider_symbol: 'KERNB.DE' }, {}] as JsonObject[]) {
    calls = [];
    const own = await b.result('verify_price_symbol', input);
    const asked = calls;
    const built = await b.recorded(`verify_price_symbol ${JSON.stringify(input)}`, async () => {
      calls = [];
      const rows = await shippedReads('verify_price_symbol', input);
      return { answer: shippedFields('verify_price_symbol', 'Return', rows, rows['Resolve Yahoo symbol']), asked: calls };
    });
    assert.deepEqual(asked, built.asked, JSON.stringify(input));
    assert.deepEqual(own, built.answer, JSON.stringify(input));
    answers.push(own);
  }
  assert.deepEqual(answers.map((a) => [a.verified, a.provider_symbol]), [[true, 'KERNB.DE'], [true, 'KERNB'], [false, ''], [false, ''], [false, ''], [false, '']]);
  assert.equal((answers[3]!.candidates as Json[]).length, 2, 'ohne Position nennt es trotzdem die Notierungen');
});
test('verify_price_symbol: ein Lesefehler ist kein Abbruch', async () => {
  [quotes, listings] = [['KERNB.DE'], { 'KERNB.DE': at(41) }];
  const r = await without('fn_fx_rate_map', '', () => b.result('verify_price_symbol', { isin: 'IE00TEST0002' }));
  assert.deepEqual([r.ok, r.verified, (r.candidates as Json[]).length], [true, false, 1]);
});

const A = { depot_name: 'Kern Depot', position: 'KERNA' };
const COIN = { depot_name: 'Kern Krypto', position: 'KERNC' };
const held = async (input: JsonObject) => (await b.admin.one<{ id: number }>('SELECT id FROM finance.depot_holdings WHERE symbol = $1', [input.position]))!.id;

test('set_holding: Karte, Abrufe und Schreib-Werte wie im letzten n8n-Ablauf', async () => {
  await b.admin.many("INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('KERNA', 50, 'EUR', current_date - 1)");
  quotes = ['NEU', 'NEU.DE'];
  listings = { NEU: at(62, 'USD'), 'NEU.DE': at(52), 'ALT.L': at(5000, 'GBp'), FERN: at(7000, 'USD'), KLEIN: at(0.00412) };
  const cases: [name: string, input: JsonObject, feed: string | undefined, foreignOnly?: true][] = [
    ['nur Pflichtfelder', A, undefined],
    ['nichts am Kurs', { ...A, new_name: 'Fonds A neu', currency: 'usd', asset_class: 'sp500', quote_currency: 'USD' }, undefined],
    ['neues Symbol, annehmbar', { ...A, symbol: 'NEU' }, 'NEU.DE'],
    ['neues Symbol, genannte Kurs-Währung', { ...A, symbol: 'NEU', quote_currency: 'USD' }, 'NEU'],
    ['neue ISIN, nur Fremdwährung', { ...A, isin: 'IE00TEST0009' }, 'NEU', true],
    ['neues Symbol, nicht annehmbar, mit ISIN', { ...A, symbol: 'FREMD', quote_currency: 'CHF' }, 'FREMD'],
    ['genanntes Kurs-Symbol, passt nicht', { ...A, provider_symbol: 'FERN' }, 'FERN'],
    ['genanntes Kurs-Symbol, unbekannt', { ...A, symbol: 'NEU', provider_symbol: 'WEG' }, 'WEG'],
    ['Kryptowert mit genanntem Kurs-Symbol', { ...COIN, symbol: 'KC', provider_symbol: 'KC-USD' }, 'KC-USD'],
    ['Kurse unter 1: gefunden und von Hand', { ...A, provider_symbol: 'KLEIN', price: '0,00413' }, 'KLEIN'],
    ['Kurs weit über dem letzten: Warnung', { ...A, price: '500' }, undefined],
    ['Kurs und Wechselkurs von Hand', { ...A, quote_currency: 'USD', price: '61,50', price_date: 'yesterday', fx_rate: '1,2', fx_rate_unit: 'units_per_eur', fx_rate_date: 'today' }, undefined],
  ];
  for (const [name, input, feed, foreignOnly] of cases) {
    const all = listings;
    // Nur umgerechnet im groben Band um den Einstand von 50 EUR.
    if (foreignOnly) listings = { NEU: at(260, 'USD') };
    // „nicht annehmbar“: Die Suche findet nichts, was zum Einstand passt.
    if (input.symbol === 'FREMD') listings = { NEU: at(7000, 'USD') };
    // Leer bei einem aufgezeichneten Sollwert: Die Karte darin enthält das Gelesene schon.
    let reads: Record<string, JsonObject> = {};
    const built = await b.recorded(`set_holding, ${name}: Abrufe und Schreib-Werte`, async () => {
      calls = [];
      reads = await shippedReads('set_holding', input);
      assert.equal((reads['Dry run']!.r as JsonObject).ok, true, name);
      const { _effective, holding_id, ...values } = JSON.parse(String(evaluate(nodeOf(builtNodes('finance', 'tool_set_holding'), 'Set holding (atomic)').parameters.options!.queryReplacement!, reads))) as JsonObject;
      // Die Kennung hängt am Verlauf der Datei; unten zählt die Position aus der Datenbank.
      assert.equal(holding_id, await held(input), name);
      return { asked: calls, values: Object.fromEntries(Object.entries({ ...values, ...(_effective as JsonObject | null) }).filter(([, v]) => v !== '')) };
    });
    calls = [];
    const { request } = await b.sameCard('set_holding', input, OWNER, reads);
    if (feed === 'KLEIN') assert.deepEqual(renderCard(request.summary, 'finance').parts.join('\n').match(/0,0041\d/g), ['0,00412', '0,00413']);
    // Ohne Angabe zum Kurs überspringt der Ablauf die Suche.
    assert.deepEqual(calls, feed === undefined ? [] : built.asked, name);
    const { refresh_prices: _own, ...params } = request.params;
    assert.deepEqual(JSON.parse(JSON.stringify(params)), { ...built.values, holding_id: await held(input) }, name);
    assert.equal(params.provider_symbol, feed, name);
    listings = all;
  }
});
test('set_holding: Kryptowert ohne Treffer; die Karte nennt das Symbol, das gespeichert wird', async () => {
  const parked = await b.card('set_holding', { ...COIN, symbol: 'KC' });
  assert.equal(parked.request.params.provider_symbol, 'KC-EUR');
  assert.match(JSON.stringify(renderCard(parked.request.summary, 'finance')), /KC-EUR/);
  calls = [];
  await b.commit(parked);
  assert.equal(calls.length, 3, 'auch ein neues Symbol allein holt sofort die Kurse');
  assert.deepEqual(await b.admin.one("SELECT symbol, provider_symbol FROM finance.depot_holdings WHERE name = 'Testcoin'"), { symbol: 'KC', provider_symbol: 'KC-EUR' });
});
test('set_holding: jede Ablehnung wörtlich, die unbekannte Position zuerst, und ohne Karte', async () => {
  for (const input of [{ ...A, depot_name: 'Kein Depot' }, { ...A, position: 'WEG', price_date: 'irgendwann' }]) {
    const { code, candidates, error, ok } = await b.recorded(`set_holding ${JSON.stringify(input)}: Holding not found`, async () => shippedFields('set_holding', 'Holding not found', await shippedReads('set_holding', input)));
    assert.ok(error && code);
    assert.deepEqual(await b.result('set_holding', input), { ok, error, code, candidates });
  }
  assert.deepEqual(calls, []);
  const seen = new Set<string>();
  for (const change of [{ price_date: 'irgendwann', asset_class: 'S&P 500' }, { asset_class: 'S&P 500' }, { currency: 'EURO' }, { quote_currency: 'x' }, { price: 'viel' }, { fx_rate: '1,2' }, { isin: 'IE00TEST0002' }] as JsonObject[]) {
    const input = { ...A, ...change };
    const rejected = await b.recorded(`set_holding ${JSON.stringify(input)}: Dry run`, async () => (await shippedReads('set_holding', input))['Dry run']!.r as JsonObject);
    assert.ok(rejected.ok === false && rejected.reason, JSON.stringify(change));
    seen.add(String(rejected.reason));
    assert.deepEqual(await b.result('set_holding', input), { ok: false, card_sent: false, error: rejected.reason, code: rejected.code ?? '', candidates: rejected.candidates ?? [] });
  }
  assert.equal(seen.size, 7);
});

const change = async (input: JsonObject): Promise<JsonObject> => {
  const parked = await b.card('set_holding', input);
  calls = [];
  const { holding_id, ...rest } = await b.commit(parked);
  assert.equal(holding_id, parked.request.params.holding_id);
  return rest;
};
const today = async () => (await b.admin.one<{ d: string }>('SELECT current_date::text AS d'))!.d;
const NO_PRICE = { status: 'missing', price: null, price_currency: null, price_as_of: null };

test('set_holding: nach dem Ja sofort die Kurse aller Positionen, und der Kurs-Status in der Antwort', async () => {
  listings = { 'NEU.DE': at(52), KERNB: at(41), 'KERNC-EUR': at(21) };
  assert.deepEqual(await change({ ...A, provider_symbol: 'NEU.DE' }),
    { ok: true, price_status: { status: 'ok', price: 52, price_currency: 'EUR', price_as_of: await today(), feed_symbol: 'NEU.DE' } });
  assert.deepEqual(paths().sort(), ['v8/finance/chart/KERNB', 'v8/finance/chart/KERNC-EUR', 'v8/finance/chart/NEU.DE']);
  // Wie heute holt eine neue ISIN allein nichts, und den Status gibt es trotzdem.
  const isin = await change({ ...A, isin: 'IE00TEST0009' });
  assert.deepEqual([calls, (isin.price_status as JsonObject).status], [[], 'ok']);
});
test('set_holding: scheitern Abruf oder Speichern der Kurse, bleibt die Änderung gemeldet, ohne Alarm', async () => {
  listings = { 'NEU.DE': null, KERNB: 429 };
  assert.deepEqual(await change({ ...A, provider_symbol: 'NEU.DE' }), { ok: true, price_status: { ...NO_PRICE, feed_symbol: 'NEU.DE' } });
  assert.equal(b.log.filter((r) => r.event === 'tool_error').length, 0);
  listings = { 'NEU2.DE': at(52) };
  const r = await without('fn_upsert_market_prices', 'jsonb', () => change({ ...A, provider_symbol: 'NEU2.DE' }));
  assert.deepEqual(r, { ok: true, price_status: { ...NO_PRICE, feed_symbol: 'NEU2.DE' } });
  assert.deepEqual(b.log.filter((x) => x.event === 'tool_error').map((x) => [x.fields.tool, x.fields.code]), [['finance:set_holding', 'write_failed']]);
  assert.deepEqual(b.alerts, []);
});

// ---- Zeitpläne ----------------------------------------------------------------------------------------------------
// Ein Lauf ohne Nachricht und ohne Alarm; Rückgabe ist, was im Lauf-Protokoll steht.
async function quietRun(name: string): Promise<JsonObject> {
  calls = [];
  const { sent, code, ran } = await c.run(`finance.${name}`);
  assert.deepEqual({ sent, code: code ?? null, ran }, { sent: [], code: null, ran: true });
  return JSON.parse((await b.admin.one<{ output: string }>("SELECT output FROM agent.runs WHERE kind = 'cron' ORDER BY started_at DESC LIMIT 1"))!.output) as JsonObject;
}

test('refresh_market_prices: ein Ausfall kostet nur sein Symbol, Pence in Pfund, Handelstag der Börse, einmal je Tag', async () => {
  // In Weltzeit noch der 15., an der Börse schon der 16. Lange her, damit der Tag im Sollwert fest bleibt.
  listings = { 'KERNA.DE': null, KERNB: at(4100, 'GBp', { regularMarketTime: Date.UTC(2025, 11, 15, 23, 30) / 1000, gmtoffset: 39_600 }), 'KERNC-EUR': at(21.5, 'EUR', { regularMarketTime: 0, gmtoffset: 3600 }) };
  assert.deepEqual(await quietRun('refresh_market_prices'), { due: true, symbols: 3, upserted: 2 });
  assert.ok(calls.every((x) => x.timeoutMs === 15_000));
  const stored = await b.admin.many<{ symbol: string; price: string; currency: string; source: string; traded_on: string | null }>('SELECT symbol, price::float8 AS price, currency, source, traded_on::text FROM finance.market_prices WHERE as_of = current_date ORDER BY symbol');
  assert.deepEqual(stored, [{ symbol: 'KERNB', price: 41, currency: 'GBP', source: 'yahoo', traded_on: '2025-12-16' }, { symbol: 'KERNC', price: 21.5, currency: 'EUR', source: 'yahoo', traded_on: null }]);
  const asked = paths().sort();
  const built = await b.recorded('refresh_market_prices: Kurse und Abrufe', async () => {
    const symbols = (await b.admin.one<JsonObject>(nodeOf(builtNodes('finance', 'cron_refresh_market_prices'), 'Get held symbols').parameters.query!))!;
    calls = [];
    const { prices, currencies, traded_on } = await shippedCode('cron_refresh_market_prices', 'Fetch prices', { 'Get held symbols': symbols });
    return { prices, currencies, traded_on, asked: paths().sort() };
  });
  const by = (field: 'price' | 'currency' | 'traded_on') => Object.fromEntries(stored.filter((r) => r[field] !== null).map((r) => [r.symbol, r[field]]));
  assert.deepEqual([built.prices, built.currencies, built.traded_on], [by('price'), by('currency'), by('traded_on')]);
  assert.deepEqual(asked, built.asked);
  assert.deepEqual([await quietRun('refresh_market_prices'), calls], [{ due: false }, []]);
});
test('refresh_market_prices: Verkauftes wird nicht abgerufen', async () => {
  await b.admin.many('UPDATE finance.depot_holdings SET shares = 0');
  assert.deepEqual([await quietRun('refresh_market_prices'), calls], [{ due: false }, []]);
  await b.admin.many("UPDATE finance.depot_holdings SET shares = 1 WHERE symbol <> 'KERNB'");
  // Eine Zeit jenseits jedes Datums kostet nur den Handelstag.
  listings = { 'KERNA.DE': at(50, 'EUR', { regularMarketTime: 1e300 }), KERNB: at(41), 'KERNC-EUR': at(21) };
  assert.deepEqual(await quietRun('refresh_market_prices'), { due: true, symbols: 2, upserted: 2 });
});

const ECB = 'providers=ecb';
const rates = () => b.admin.many<{ code: string; source: string }>('SELECT quote_currency AS code, source FROM finance.fx_rates WHERE as_of > current_date - 5 ORDER BY 1');
const DAILY = (published = Date.now()) => ({ rates: { EUR: 1, USD: 1.1, CHF: 0.95 }, time_last_update_unix: Math.floor(published / 1000) });
// Was die Zentralbank und die Metall-Quelle für heute liefern.
const series = (url: URL, date: string): Json => (url.search.includes(ECB) ? [{ date, base: 'EUR', quote: 'USD', rate: 1.12 }] : [{ date, base: url.searchParams.get('base')!, quote: 'EUR', rate: 2000 }]);
const stale = () => b.admin.many("INSERT INTO finance.import_staging (batch_id, row_no, entity_type, status, created_at) VALUES (gen_random_uuid(), 1, 'account', 'staged', now() - interval '10 days')");
const staged = async () => (await b.admin.one<{ n: number }>('SELECT count(*)::int AS n FROM finance.import_staging'))!.n;

test('refresh_fx_rates: Tages-Kurse mit dem Stand der Quelle, dann die Metalle; heute kein zweiter Abruf, aufgeräumt wird immer', async () => {
  const date = await today();
  feeds = (url) => (url.host === 'open.er-api.com' ? DAILY() : series(url, date));
  // Der erste Abruf eines Metalls reicht fünf Jahre zurück: Die Tage kommen darum aus der Datenbank, der Sollwert hält die Adressen mit Platzhaltern.
  const metals = await b.admin.many<JsonObject>('SELECT metal, from_date::text, to_date::text FROM finance.fn_fx_metal_due()');
  await stale();
  assert.deepEqual(await quietRun('refresh_fx_rates'), { swept: 1, due: true, daily: 2, history: 0, metals: 2 });
  const address = await b.recorded('refresh_fx_rates: Adressen', () => {
    const nodes = builtNodes('finance', 'cron_refresh_fx_rates');
    assert.match(nodeOf(nodes, 'Metals due?').parameters.query!, /FROM finance\.fn_fx_metal_due\(\)/);
    const url = (node: string) => (nodeOf(nodes, node).parameters as unknown as { url: string }).url;
    return { daily: url('Fetch EUR rates'), metal: url('Fetch metal prices') };
  });
  const metalUrl = (r: JsonObject) => address.metal.slice(1).replace(/\{\{ \$json\.(\w+) \}\}/g, (_, k: string) => String(r[k]));
  assert.deepEqual(calls, [{ url: address.daily, timeoutMs: 15_000 }, ...metals.map((r) => ({ url: metalUrl(r), timeoutMs: 60_000 }))]);
  assert.deepEqual(await rates(), [{ code: 'CHF', source: 'open.er-api.com' }, { code: 'USD', source: 'open.er-api.com' }, { code: 'XAG', source: 'frankfurter' }, { code: 'XAU', source: 'frankfurter' }]);
  await stale();
  assert.deepEqual([await quietRun('refresh_fx_rates'), calls, await staged()], [{ swept: 1, due: false }, [], 0]);
});
test('refresh_fx_rates: ohne Tages-Kurse springt die Zentralbank ein; ohne beide kein Alarm', async () => {
  const date = await today();
  const due = (await b.admin.one<{ h: { from: string; to: string } }>('SELECT finance.fn_fx_history_due() AS h'))!.h;
  feeds = (url) => (url.search.includes(ECB) ? series(url, date) : { message: 'keine Liste' });
  assert.deepEqual(await quietRun('refresh_fx_rates'), { swept: 0, due: true, daily: 0, history: 1, metals: 0 });
  assert.equal(calls[1]!.url, `https://api.frankfurter.dev/v2/rates?from=${due.from}&to=${due.to}&base=EUR&${ECB}`);
  assert.deepEqual(await rates(), [{ code: 'USD', source: 'ecb' }]);
  await b.admin.many('DELETE FROM finance.fx_rates');
  await stale();
  feeds = (url) => (url.search.includes(ECB) ? 503 : undefined);
  assert.deepEqual(await quietRun('refresh_fx_rates'), { swept: 1, due: true, daily: 0, history: 0, metals: 0 });
  assert.deepEqual([calls.length, await rates()], [6, []]);
});
test('refresh_fx_rates: scheitert ein Nebenschritt in der Datenbank, laufen die übrigen; scheitern die Tages-Kurse, gibt es einen Alarm', async () => {
  const published = Date.now() - 2 * 86_400_000;
  feeds = (url) => (url.host === 'open.er-api.com' ? DAILY(published) : 503);
  assert.deepEqual(await without('fn_import_sweep', 'integer', () => without('fn_fx_history_due', '', () => quietRun('refresh_fx_rates'))), { swept: 0, due: true, daily: 2, history: 0, metals: 0 });
  assert.equal(calls.length, 3);
  assert.deepEqual(await b.admin.many("SELECT DISTINCT as_of::text AS day FROM finance.fx_rates WHERE source = 'open.er-api.com'"), [{ day: new Date(published).toISOString().slice(0, 10) }], 'Tag der Quelle, nicht heute');
  await b.admin.many('DELETE FROM finance.fx_rates');
  const { sent, alarms, code } = await without('fn_upsert_fx_rates', 'jsonb', () => c.run('finance.refresh_fx_rates'));
  assert.deepEqual([sent, alarms, code], [[], ['cron finance.refresh_fx_rates write_failed'], 'write_failed']);
});

test('networth_snapshot: hält den Stand von heute fest, den Betrag nennt das Protokoll nicht', async () => {
  assert.deepEqual(await quietRun('networth_snapshot'), { has_fx_gap: false });
  const { own, want } = (await b.admin.one<{ own: string; want: string }>(`SELECT (SELECT sum(value_eur) FROM finance.networth_snapshots WHERE snapshot_date = core.fn_today()) AS own,
    (SELECT sum(value_eur) FROM finance.networth_items) AS want`))!;
  assert.ok(Number(own) > 0);
  assert.equal(Number(own), Number(want));
});

// Steht am Ende: Jeder Test davor zählt die Nummern der Positionen weiter, und ein Sollwert nennt sie.
test('Tages-Kurs und Kurs an einem Tag: Untereinheiten umgerechnet, eine unbekannte Einheit gibt keinen Kurs; der Handelstag gilt an der Börse', async () => {
  const reach = { http, signal: new AbortController().signal };
  const [date, second] = ['2026-03-02', Date.parse('2026-03-02T10:00:00Z') / 1000];
  for (const [unit, raw, currency, price] of [['GBp', 250, 'GBP', 2.5], ['ZAc', 15000, 'ZAR', 150], ['ILA', 3200, 'ILS', 32], ['USD', 12, 'USD', 12], ['', 100, 'EUR', null], ['XYc', 100, 'EUR', null]] as const) {
    listings = { BSP: at(raw, unit) };
    const daily = (await loadListing(reach, 'BSP', 1000))?.listing;
    assert.deepEqual([daily?.price ?? null, daily?.currency ?? null], [price, price && currency], unit);
    const chart = { chart: { result: [{ meta: { currency: unit }, timestamp: [second], indicators: { quote: [{ close: [raw] }] } }] } };
    const past = { signal: reach.signal, http: { request: async ({ url }: HttpRequest) => ({ status: 200, json: () => (url.includes('/search?') ? { quotes: [{ symbol: 'BSP' }] } : chart) }) } as unknown as HttpClient };
    assert.equal(await fetchHistoricPrice(past, { isin: ISIN, date, currency }), price, unit);
  }
  // Samstag in Weltzeit, an der Börse noch Freitag; und umgekehrt.
  for (const [iso, gmtoffset, day] of [['2026-03-07T01:00:00Z', -18_000, '2026-03-06'], ['2026-03-06T23:30:00Z', 39_600, '2026-03-07']] as const) {
    listings = { BSP: at(12, 'USD', { regularMarketTime: Date.parse(iso) / 1000, gmtoffset }) };
    assert.equal((await loadListing(reach, 'BSP', 1000))?.traded_on, day);
  }
});
