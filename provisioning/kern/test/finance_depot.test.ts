// Käufe, Verkäufe und Kapitalmaßnahmen im Depot: von der Eingabe über die Karte bis zu dem, was danach gespeichert ist. Karten und Ablehnungen sind
// mit dem letzten n8n-Ablauf (fixtures/shipped/finance_depot.json) verglichen, Beschreibung und Felder in finance_lib.test.ts, die Kurs-Suche
// selbst in finance_prices.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { FnName, HttpClient, Json, JsonObject } from '../src/types.ts';
import { OWNER, PARTNER } from './helpers.ts';
import { builtNodes, evaluate, manifestOf, nodeOf, toolBench } from './tool_bench.ts';
import type { Node, ToolBench } from './tool_bench.ts';

// Kurs-Dienst als Attrappe: Die Suche findet jede Notierung, null = er ist nicht erreichbar.
let listings: Record<string, JsonObject> | null = {};
const at = (regularMarketPrice: number, currency = 'EUR', more: JsonObject = {}): JsonObject => ({ regularMarketPrice, currency, ...more });
const http: HttpClient = { async request({ url }) {
  if (!listings) throw new KernError('http', 'http_timeout');
  const { pathname } = new URL(url);
  const meta = listings[decodeURIComponent(pathname.split('/').at(-1)!)];
  const reply = pathname === '/v1/finance/search' ? { quotes: Object.keys(listings).map((symbol) => ({ symbol })) } : { chart: { result: meta ? [{ meta }] : null } };
  return { status: 200, contentType: 'application/json', body: Buffer.alloc(0), json: <T>() => reply as T };
} };

let b: ToolBench;
let day: Record<'today' | 'ago2' | 'ago3' | 'ago30' | 'last_year', string>;
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_depot', http });
  const account = (p: JsonObject) => b.admin.fn('finance.fn_create_account' as FnName, p);
  const { account_id: giro } = await account({ name: 'Giro', account_type: 'cash', opening_balance: 10000, opening_balance_date: '2 months ago' });
  await account({ name: 'Depot', account_type: 'stocks_depot', settlement_id: giro });
  await account({ name: 'Krypto', account_type: 'crypto_depot', settlement_id: giro });
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) SELECT 'Doppelt', 'stocks_depot', 'EUR', 'active', $1 FROM generate_series(1, 2)", [giro]);
  await b.admin.many("INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('Reise', 5000, current_date + 365, 'active')");
  await b.admin.many("SELECT finance.fn_ensure_currency('USD')");
  await b.admin.many("INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source) VALUES ('EUR', 'USD', 1.25, current_date, 'ecb')");
  day = (await b.admin.one<typeof day>("SELECT d::text AS today, (d - 2)::text AS ago2, (d - 3)::text AS ago3, (d - 30)::text AS ago30, (d + 1 - interval '1 year')::date::text AS last_year FROM core.fn_today() d"))!;
});
after(async () => { await b?.drop(); });

// Was der gebaute Ablauf von der Kurs-Suche bekommt: seine eigenen Angaben, gerechnet mit dem gebauten Code derselben Attrappe.
async function shippedQuote(tool: string, input: JsonObject, chat: number): Promise<Record<string, JsonObject>> {
  const nodes = builtNodes('finance', `tool_${tool}`);
  const search = nodes.find((n) => n.name === 'Resolve Yahoo symbol');
  if (!search) return {};
  const run = async (p: Node['parameters']) => (await b.admin.one<JsonObject>(p.query!.replace(/^=/, ''), [evaluate(p.options!.queryReplacement!, rows)]))!;
  const rows: Record<string, JsonObject> = { Start: { ...Object.fromEntries(Object.keys(b.tool(tool).def.fields).map((f) => [f, ''])), ...input, chat_id: String(chat) } };
  for (const name of ['Resolve Depot', 'Get Settlement Account', 'Find Holding', 'Load price reference']) {
    const p = nodes.find((n) => n.name === name)?.parameters;
    if (p) rows[name] = await run(p);
  }
  const Start = Object.fromEntries(Object.entries(search.parameters.workflowInputs!.value!).map(([k, v]) => [k, evaluate(v, rows)])) as JsonObject;
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (...args: unknown[]) => Promise<{ json: JsonObject }[]>;
  const helpers = { httpRequest: async (o: { url: string; timeout: number }) => (await http.request({ url: o.url, timeoutMs: o.timeout })).json() };
  const $ = () => ({ item: { json: Start }, first: () => ({ json: Start }) });
  const [found] = await new AsyncFunction('$', nodeOf(builtNodes('finance', 'sub_resolve_yahoo_symbol'), 'Resolve').parameters.jsCode!).call({ helpers }, $);
  rows['Resolve Yahoo symbol'] = found!.json;
  const dry = nodeOf(nodes, 'Dry run').parameters;
  const { r } = await run(dry) as { r: JsonObject };
  // Gewollt anders: Die Karte des gebauten Kaufs nennt nur ein genanntes Kurs-Symbol, der Kern das, das er speichert.
  if (tool === 'book_stock_buy') r.effective = { ...(r.effective as JsonObject), provider_symbol: (JSON.parse(String(evaluate(dry.options!.queryReplacement!, rows))) as JsonObject).provider_symbol! };
  return { 'Resolve Yahoo symbol': found!.json, 'Dry run': { r } };
}
// Ein aufgezeichneter Sollwert enthält die Kurs-Suche schon.
const card = async (tool: string, input: JsonObject, who = OWNER) => b.sameCard(tool, input, who, manifestOf('finance').runtime === 'kern' ? {} : await shippedQuote(tool, input, who));

// Positionen, Buchungen, Kapitalmaßnahmen und Zielgeld, je Zeile unter eigenem Namen.
const STORED = `SELECT 'a ' || h.id AS key, to_jsonb(x) AS r FROM finance.depot_holdings h
    CROSS JOIN LATERAL (SELECT (SELECT a.name FROM finance.accounts a WHERE a.id = h.account_id) AS depot, h.symbol, h.isin, h.name, h.shares::float8, h.average_purchase_price::float8 AS avg, h.provider_symbol AS feed, h.quote_currency AS quoted, h.asset_class AS class) x
  UNION ALL SELECT 'b ' || t.id, to_jsonb(x) FROM finance.transactions t
    CROSS JOIN LATERAL (SELECT (SELECT h.symbol FROM finance.depot_holdings h WHERE h.id = t.holding_id) AS symbol, t.category::text, t.amount::float8, t.shares::float8, t.order_fee::float8 AS fee, t.transaction_date::text AS on) x
  UNION ALL SELECT 'c ' || e.id, to_jsonb(x) FROM finance.savings_goal_reserve_entries e
    CROSS JOIN LATERAL (SELECT (SELECT a.name FROM finance.accounts a WHERE a.id = e.account_id) AS account, e.delta_native::float8 AS reserve) x`;
async function stored(): Promise<Map<string, JsonObject>> {
  return new Map((await b.admin.many<{ key: string; r: JsonObject }>(STORED)).map(({ key, r }) => [key, r]));
}
// Neue Zeilen ganz, geänderte nur mit ihren neuen Werten, gelöschte als { gone }.
async function changes(old: Map<string, JsonObject>): Promise<JsonObject[]> {
  const now = await stored();
  return [...new Set([...old.keys(), ...now.keys()])].sort((x, y) => x.localeCompare(y, 'de', { numeric: true })).map((key) => {
    const [was, is] = [old.get(key), now.get(key)];
    return is ? Object.fromEntries(Object.entries(is).filter(([k, v]) => v !== (was?.[k] ?? null))) : { gone: was!.category! };
  }).filter((r) => Object.keys(r).length);
}

interface Case {
  title: string; tool: string; who?: number; listings?: Record<string, JsonObject> | null;
  // Zuerst, was in der Antwort nicht leer ist (Kennungen als 'id'), dann jede geänderte Zeile der Datenbank.
  input: JsonObject | (() => Promise<JsonObject>); want(): [result: JsonObject, ...changed: JsonObject[]];
}
const latest = async (symbol: string) => ({ transaction_id: String((await b.admin.one<{ id: number }>('SELECT max(t.id) AS id FROM finance.transactions t JOIN finance.depot_holdings h ON h.id = t.holding_id WHERE h.symbol = $1', [symbol]))!.id) });
// Reihenfolge zählt: Die Stände bauen aufeinander auf.
const CASES: Case[] = [
  { title: 'nur Pflichtfelder, Kurse unter 1', tool: 'book_stock_buy', listings: { WELT: at(0.6, 'USD'), 'WELT.DE': at(0.5234, 'EUR', { exchangeName: 'GER' }) }, want: () => [{ holding_id: 'id', buy_tx_id: 'id', settlement_balance: 9487.7, settlement_change: -512.3, total_shares: 1000, avg_purchase_price: 0.5123, null_tag: 'note', price_status: 'ok WELT.DE' },
      { symbol: 'IE00TEST0001', depot: 'Depot', name: 'IE00TEST0001', isin: 'IE00TEST0001', shares: 1000, avg: 0.5123, feed: 'WELT.DE', quoted: 'EUR' }, { symbol: 'IE00TEST0001', category: 'buy', amount: -512.3, shares: 1000, fee: 0, on: day.today }],
    input: { isin: 'IE00TEST0001', depot_name: 'Depot', shares: 1000, price_per_share: 0.5123, quote_currency: 'EUR' } },
  { title: 'in Dollar notiert, abgebucht in Euro, mit allen Angaben', tool: 'book_stock_buy', who: PARTNER, listings: { DOLL: at(33, 'USD') }, want: () => [{ holding_id: 'id', buy_tx_id: 'id', settlement_balance: 9386.2, settlement_change: -101.5, total_shares: 4, avg_purchase_price: 25.375, price_status: 'ok DOLL' },
      { symbol: 'DOLL', depot: 'Depot', name: 'Dollarfonds', isin: 'IE00TEST0002', shares: 4, avg: 25.375, feed: 'DOLL', quoted: 'USD', class: 'sp500' }, { symbol: 'DOLL', category: 'buy', amount: -101.5, shares: 4, fee: 1.5, on: day.ago3 }],
    input: { isin: 'IE00TEST0002', symbol: 'DOLL', name: 'Dollarfonds', depot_name: 'Depot', shares: 4, order_fee: '1,50', cost_basis_total: '101,50', quote_currency: 'USD', transaction_date: '3 days ago', asset_class: 'sp500' } },
  { title: 'Split mit neuer ISIN, das Bruchstück in Geld', tool: 'book_corporate_action', listings: { NEU: at(9.2, 'USD') }, want: () => [{ transaction_id: 'id', holding_id: 'id', shares_before: 4, shares_after: 14, avg_before: 25.375, avg_after: 7, settlement_balance: 9389.7, settlement_change: 3.5, price_status: 'pending NEU' },
      { isin: 'IE00TEST0012', shares: 14, avg: 7, feed: 'NEU' }, { symbol: 'DOLL', category: 'corporate_action', amount: 0, shares: 10.5, on: day.ago2 }, { symbol: 'DOLL', category: 'sell', amount: 3.5, shares: -0.5, fee: 0, on: day.ago2 }],
    input: { depot_name: 'Depot', position: 'IE00TEST0002', kind: 'split', action_date: '2 days ago', ratio_new: '29', ratio_old: '8', new_isin: 'IE00TEST0012', cash_amount: '3,50' } },
  { title: 'der Kurs-Abruf scheitert, der Kauf bleibt', tool: 'book_stock_buy', listings: null, want: () => [{ holding_id: 'id', buy_tx_id: 'id', settlement_balance: 9289.7, settlement_change: -100, total_shares: 0.5, avg_purchase_price: 200, null_tag: 'note', price_status: 'missing MUSTER-EUR' },
      { symbol: 'MUSTER', depot: 'Krypto', name: 'MUSTER', shares: 0.5, avg: 200, feed: 'MUSTER-EUR', quoted: 'EUR' }, { symbol: 'MUSTER', category: 'buy', amount: -100, shares: 0.5, fee: 0, on: day.today }],
    input: { symbol: 'MUSTER', depot_name: 'Krypto', shares: 0.5, price_per_share: 200, quote_currency: 'EUR', provider_symbol: 'MUSTER-EUR' } },
  { title: 'schon gehaltene Position, nur in Dollar notiert', tool: 'book_stock_buy', listings: { ALT: at(100, 'USD') }, want: () => [{ holding_id: 'id', buy_tx_id: 'id', settlement_balance: 9289.7, settlement_change: 0, total_shares: 10, avg_purchase_price: 80, price_status: 'ok ALT' },
      { symbol: 'ALT', depot: 'Depot', name: 'Altfonds', isin: 'IE00TEST0003', shares: 10, avg: 80, feed: 'ALT', quoted: 'USD', class: 'welt' }, { symbol: 'ALT', category: 'buy', amount: -800, shares: 10, fee: 0, on: day.ago30 }, { category: 'position_takeover', amount: 800, on: day.ago30 }],
    input: { isin: 'IE00TEST0003', symbol: 'ALT', name: 'Altfonds', depot_name: 'Depot', shares: 10, cost_basis_total: '800', existing_position: 'true', transaction_date: '30 days ago', asset_class: 'welt' } },
  { title: 'Einzelkäufe statt der Übernahme', tool: 'replace_holding_lots', want: () => [{ holding_id: 'id', group_id: 'id', shares_before: 10, total_shares: 12, avg_before: 80, avg_purchase_price: 83.41666667, settlement_balance: 9289.7, settlement_change: 0 },
      { shares: 12, avg: 83.41666667 }, { gone: 'buy' }, { gone: 'position_takeover' }, { symbol: 'ALT', category: 'buy', amount: -280, shares: 4, fee: 0, on: '2026-01-05' }, { category: 'position_takeover', amount: 280, on: '2026-01-05' }, { symbol: 'ALT', category: 'buy', amount: -721, shares: 8, fee: 1, on: '2026-02-05' }, { category: 'position_takeover', amount: 721, on: '2026-02-05' }],
    input: { depot_name: 'Depot', position: 'ALT', lots: '[{"date":"2026-01-05","shares":4,"price_per_share":70},{"date":"2026-02-05","shares":"8","cost_basis_total":"720,00","order_fee":1}]' } },
  { title: 'nur Pflichtfelder, Kurs unter 1', tool: 'book_stock_sell', want: () => [{ sell_tx_id: 'id', settlement_balance: 9425.48, settlement_change: 135.78, proceeds: 135.78, remaining_shares: 800 },
      { shares: 800 }, { symbol: 'IE00TEST0001', category: 'sell', amount: 135.78, shares: -200, fee: 0, on: day.today }], input: { depot_name: 'Depot', symbol: 'ie00test0001', shares: 200, price_per_share: 0.6789 } },
  { title: 'nach Gutschrift, für ein Sparziel, mit allen Angaben', tool: 'book_stock_sell', who: PARTNER, want: () => [{ sell_tx_id: 'id', settlement_balance: 9453.98, settlement_change: 28.5, proceeds: 28.5, remaining_shares: 11, derisk_amount: 28.5, goal_current_amount: 60 },
      { shares: 11 }, { symbol: 'DOLL', category: 'sell', amount: 28.5, shares: -3, fee: 1.5, on: day.today }, { account: 'Depot', reserve: -28.5 }, { account: 'Giro', reserve: 28.5 }],
    input: async () => {
      await b.admin.many("INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, kind) SELECT g.id, a.id, 60, 'EUR', current_date, 'manual' FROM finance.savings_goals g, finance.accounts a WHERE g.name = 'Reise' AND a.name = 'Depot'");
      return { depot_name: 'Depot', symbol: 'DOLL', isin: 'IE00TEST0012', shares: 3, quote_currency: 'USD', total_credited: '28,50', order_fee: '1,50', transaction_date: 'today', savings_goal_name: 'Reise' };
    } },
  { title: 'Umtausch', tool: 'book_corporate_action', listings: { FERN: at(900) }, want: () => [{ transaction_id: 'id', holding_id: 'id', shares_before: 11, shares_after: 11, avg_before: 7, avg_after: 7, settlement_balance: 9453.98, settlement_change: 0, price_status: 'pending TAUSCH' },
      { name: 'Tauschfonds', isin: 'IE00TEST0014', feed: 'TAUSCH' }, { symbol: 'DOLL', category: 'corporate_action', amount: 0, shares: 0, on: day.today }],
    input: { depot_name: 'Depot', position: 'DOLL', kind: 'isin_change', action_date: 'today', new_isin: 'IE00TEST0014', new_name: 'Tauschfonds', new_symbol: 'TAUSCH' } },
  { title: 'Abspaltung', tool: 'book_corporate_action', want: () => [{ transaction_id: 'id', holding_id: 'id', shares_before: 0, shares_after: 3, avg_after: 0, settlement_balance: 9453.98, settlement_change: 0, price_status: 'missing IE00TEST0013' },
      { symbol: 'IE00TEST0013', depot: 'Depot', name: 'Tochter', isin: 'IE00TEST0013', shares: 3, avg: 0 }, { symbol: 'IE00TEST0013', category: 'corporate_action', amount: 0, shares: 3, on: day.today }],
    input: { depot_name: 'Depot', position: 'ALT', kind: 'spin_off', action_date: 'today', new_isin: 'IE00TEST0013', new_name: 'Tochter', new_shares: '3' } },
  { title: 'wertlos ausgebucht', tool: 'book_corporate_action', want: () => [{ transaction_id: 'id', holding_id: 'id', shares_before: 0.5, shares_after: 0, avg_before: 200, settlement_balance: 9453.98, settlement_change: 0, price_status: 'none' },
      { shares: 0, avg: null }, { symbol: 'MUSTER', category: 'corporate_action', amount: 0, shares: -0.5, on: day.today }], input: { depot_name: 'Krypto', position: 'MUSTER', kind: 'write_off', action_date: 'today' } },
  { title: 'einzelne Buchung', tool: 'void_transaction', want: () => [{ deleted_count: 1, accounts: [{ name: 'Giro', label: '🏦 Giro', change: 0, balance: 9453.98, account_id: 'id' }], holdings: [{ shares: 0.5, symbol: 'MUSTER', holding_id: 'id', avg_purchase_price: 200 }] },
      { shares: 0.5, avg: 200 }, { gone: 'corporate_action' }], input: () => latest('MUSTER') },
  { title: 'Übernahme aus vier Buchungen', tool: 'void_transaction', want: () => [{ deleted_count: 4, accounts: [{ name: 'Giro', label: '🏦 Giro', change: 0, balance: 9453.98, account_id: 'id' }], holdings: [{ shares: 0, symbol: 'ALT', holding_id: 'id' }] },
      { shares: 0, avg: null }, { gone: 'buy' }, { gone: 'position_takeover' }, { gone: 'buy' }, { gone: 'position_takeover' }], input: async () => { await b.commit(await b.card('void_transaction', await latest('IE00TEST0013'))); return latest('ALT'); } },
];
const shape = (r: JsonObject): JsonObject => {
  const seen = JSON.parse(JSON.stringify(r, (k, v: Json | undefined) => v === '' || v === null || (Array.isArray(v) && !v.length) ? undefined : k.endsWith('_id') ? 'id' : k === 'null_tag' ? 'note' : v)) as JsonObject;
  const { status, feed_symbol } = (r.price_status ?? {}) as JsonObject;
  return { ...seen, ...(r.price_status && { price_status: status ? `${status} ${feed_symbol}` : 'none' }) };
};

for (const c of CASES) {
  test(`${c.tool}, ${c.title}: Karte wie in n8n, danach genau diese Werte`, async () => {
    listings = c.listings === undefined ? {} : c.listings;
    const input = typeof c.input === 'function' ? await c.input() : c.input;
    const old = await stored();
    const parked = await card(c.tool, input, c.who);
    assert.ok(!Object.values(parked.request.params).includes(''), 'Fehlendes bleibt ungenannt');
    const { ok, ...result } = await b.commit(parked);
    assert.deepEqual([ok, shape(result), ...await changes(old)], [true, ...c.want()]);
    assert.deepEqual(b.alerts, []);
  });
}

test('book_stock_buy: Ein gezahlter Gesamtbetrag steht auch bei einer Übernahme in der Währung des Depots auf der Karte; die genannte Währung wählt nur die Notierung', async () => {
  listings = { NEUALT: at(100, 'USD') };
  const { request } = await b.card('book_stock_buy', { isin: 'IE00TEST0004', symbol: 'NEUALT', depot_name: 'Depot', shares: 10, cost_basis_total: '800', existing_position: 'true', quote_currency: 'USD' });
  assert.deepEqual(request.summary.lines.filter((l) => l.kind === 'money').map((l) => [l.label, Number(l.value), l.currency]),
    [['finance.label.price', 80, 'EUR'], ['finance.label.order_fee', 0, 'EUR'], ['finance.label.total_cost', 800, 'EUR']]);
  assert.deepEqual([request.params.quote_currency, request.params.provider_symbol, request.params.listing_currency ?? null], ['USD', 'NEUALT', null]);
});

test('book_stock_sell: Nein ändert nichts; zwei Karten für dieselben Stücke verkaufen sie einmal, das zweite Ja nennt den Grund', async () => {
  const input = { depot_name: 'Depot', symbol: 'IE00TEST0001', shares: 800, price_per_share: 0.5 };
  const [first, second, third] = [await card('book_stock_sell', input), await b.card('book_stock_sell', input), await b.card('book_stock_sell', input)];
  const old = await stored();
  assert.equal((await b.cancelled(first, 'declined')).ok, false);
  assert.deepEqual(await changes(old), []);
  assert.equal((await b.commit(second)).ok, true);
  const sold = await stored();
  const { ok, reason } = await b.commit(third);
  assert.equal(ok, false);
  assert.match(String(reason), /available/);
  assert.deepEqual(await changes(sold), []);
});

// Jede Eingabe trägt auch den nächsten Fehler: Gemeldet wird der erste. node: Knoten des letzten n8n-Ablaufs, code: seine Kennung.
const REFUSALS: [tool: string, node: string, code: string | undefined, input: JsonObject][] = [
  ['book_stock_buy', 'Depot ambiguous', undefined, { depot_name: 'Doppelt', shares: -1 }],
  // Ein Geldkonto ist kein Depot.
  ['book_stock_buy', 'Depot ambiguous', undefined, { depot_name: 'Giro', shares: -1 }],
  ['book_stock_buy', 'Dry run rejected', 'future_date', { depot_name: 'Depot', isin: 'IE00TEST0001', shares: 1, price_per_share: 50, quote_currency: 'EUR', transaction_date: 'tomorrow' }],
  ['book_stock_sell', 'Holding not found', 'depot_ambiguous', { depot_name: 'Doppelt', symbol: 'ALT', shares: -1 }],
  ['book_stock_sell', 'Holding not found', 'holding_not_found', { depot_name: 'Depot', symbol: 'NICHTS', shares: -1 }],
  ['replace_holding_lots', 'Dry run rejected', 'invalid_lots', { depot_name: 'Depot', position: 'ALT', lots: '[{"date":' }],
  ['void_transaction', 'Tx not found', undefined, { transaction_id: '999999' }],
  ['book_corporate_action', 'Holding not found', 'holding_not_found', { depot_name: 'Depot', position: 'NICHTS', kind: 'fusion', action_date: 'today' }],
  ['book_corporate_action', 'Dry run rejected', 'invalid_kind', { depot_name: 'Depot', position: 'ALT', kind: 'fusion', action_date: 'today' }],
];
test('Ablehnungen vor der Karte: wörtlich, mit Kennung und Kandidaten, in der Reihenfolge des letzten n8n-Ablaufs', async () => {
  listings = {};
  // Auch ein Probelauf verbraucht Kennungen, und die des n8n-Ablaufs fallen später weg: Im Sollwert steht statt der Kennung das Kürzel der Position.
  const held = await b.admin.many<{ id: number; symbol: string }>('SELECT id, symbol FROM finance.depot_holdings');
  const swapHeld = (r: JsonObject, from: 'id' | 'symbol', to: 'id' | 'symbol') => JSON.parse(JSON.stringify(r, (k, v: Json) =>
    (k === 'holding_id' ? (held.find((h) => h[from] === v) ?? assert.fail(`Position ${String(v)}`))[to] : v))) as JsonObject;
  for (const [tool, node, code, input] of REFUSALS) {
    const said = swapHeld(await b.recorded(`${tool} ${JSON.stringify(input)}: ${node}`, async () => {
      const built = b.shipped(tool, input, OWNER, node === 'Dry run rejected' ? await shippedQuote(tool, input, OWNER) : {});
      // Der Satz zu „tomorrow“ nennt auch den Tag ein Jahr davor: zu weit weg für einen Abstand zu heute.
      const error = String(await built(node, 'error')).replaceAll(day.last_year, '{{Vorjahr}}');
      return swapHeld({ error, ...(code && { code: await built(node, 'code'), candidates: await built(node, 'candidates') }) } as JsonObject, 'id', 'symbol');
    }), 'symbol', 'id');
    const want: JsonObject = { ok: false, ...(node === 'Dry run rejected' && { card_sent: false }), ...said, error: String(said.error).replaceAll('{{Vorjahr}}', day.last_year) };
    assert.deepEqual(await b.result(tool, input), want, `${tool}, ${node}`);
    assert.equal(want.code, code);
  }
  assert.deepEqual(b.alerts, []);
});
