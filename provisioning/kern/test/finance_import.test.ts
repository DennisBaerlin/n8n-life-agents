// Import-Mappe, Dokument, Steuerbescheid und Ersteinrichtung. Maßstab sind Karte, Absage und Rückgabe der letzten n8n-Abläufe
// (fixtures/shipped/finance_import.json) zu denselben Antworten der Datenbank. Alle Werte sind erfunden, Tage relativ zu heute.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { CallContext, CardSummary, Db, FileReply, HttpClient, JsonObject, ModelReply, ModelRequest } from '../src/types.ts';
import { commitCard } from '../../../packages/finance/kern/lib/import_commit.ts';
import type { ImportRow } from '../../../packages/finance/kern/lib/import_lines.ts';
import { fetchHistoricPrice } from '../../../packages/finance/kern/lib/yahoo.ts';
import { runCode } from './cron_bench.ts';
import { OWNER, ownModel, REPO } from './helpers.ts';
import { namedValues } from './shipped_names.ts';
import type { NamedValues, Names } from './shipped_names.ts';
import { builtNodes, evaluate, nodeOf, renderCard, toolBench } from './tool_bench.ts';
import type { Items, Parked, ToolBench } from './tool_bench.ts';

// Yahoo: je Adresse eine Antwort; unbekannte Papiere finden nichts.
let quotes: Record<string, string[]> = {};
let charts: Record<string, JsonObject> = {};
const listing = (price: number, currency: string): JsonObject => ({ meta: { regularMarketPrice: price, currency, exchangeName: 'TST', longName: 'Muster', regularMarketTime: Math.floor(Date.now() / 1000), gmtoffset: 0 } });
const asked: string[] = [];
const http: HttpClient = { async request({ url }) {
  asked.push(url);
  const [, isin] = /search\?q=([^&]+)/.exec(url) ?? [];
  const [, symbol] = /chart\/([^?]+)/.exec(url) ?? [];
  const body = isin ? { quotes: (quotes[isin] ?? []).map((s) => ({ symbol: s })) } : { chart: { result: [charts[symbol!] ?? null] } };
  return { status: 200, contentType: 'application/json', body: Buffer.from(JSON.stringify(body)), json: <T>() => body as T };
} };

let b: ToolBench;
let v: NamedValues;
before(async () => { b = await toolBench('finance', 'finance', { http, shipped: 'finance_import' }); v = namedValues(b, NAMES); });
after(async () => { await b?.drop(); });
afterEach(() => { assert.deepEqual(b.alerts, []); });

const plain = (v: unknown): JsonObject => JSON.parse(JSON.stringify(v)) as JsonObject;
const ago = (days: number): string => new Date(Date.now() - days * 86_400_000).toLocaleDateString('sv-SE', { timeZone: 'Europe/Berlin' });
// Was in den Sollwerten als Name steht; jede Mappe kommt dazu, sobald sie da ist.
const NAMES: Names = { 'vor 400 Tagen': ago(400), 'vor 300 Tagen': ago(300), 'vor 200 Tagen': ago(200), 'vor 120 Tagen': ago(120), 'in 400 Tagen': ago(-400) };
let batches = 0;
const named = (batch_id: string): string => {
  if (!Object.values(NAMES).includes(batch_id)) NAMES[`Mappe ${++batches}`] = batch_id;
  return batch_id;
};
const saved = async (fn: `finance.fn_${string}`, params: JsonObject): Promise<JsonObject> => {
  const r = await b.admin.fn(fn, params);
  assert.equal(r.ok, true, JSON.stringify(r));
  return r;
};
// Rückgabe eines Knotens im gebauten Ablauf zu denselben Antworten der Datenbank. passed: Antworten, die er nur weiterreicht; der Sollwert sagt, wohin.
const returned = (tool: string, node: string, items: Items, $json: JsonObject = {}, passed: Names = {}): Promise<JsonObject> => v.recorded(`${tool}: ${node}`, () => plain(Object.fromEntries(nodeOf(builtNodes('finance', `tool_${tool}`), node).parameters.assignments!.assignments
  .map((a) => [a.name, /^(true|false|\d+)$/.test(a.value) ? JSON.parse(a.value) : evaluate(a.value, items, { $json })]))), passed);
const rendered = (s: unknown) => plain(renderCard(s as CardSummary, 'finance'));
// Diese Werkzeuge lesen Dokumente und Dateien: Kein Schritt hält mehr als den Ausgang.
afterEach(async () => assert.deepEqual(await b.admin.many(`SELECT DISTINCT name, k FROM agent.run_steps, jsonb_object_keys(content) k WHERE kind = 'write_finished' AND k NOT IN ('ok', 'code')
  AND name IN ('finance:commit_import', 'finance:extract_finance_document', 'finance:import_setup')`), []));
const written = ({ ctx }: Parked): JsonObject => b.written(ctx.runId)[0]!;
const cancelText = async (tool: string, action: string) => assert.ok((await v.recorded(`${tool}: Sätze der Aktion`, () =>
  nodeOf(builtNodes('finance', `tool_${tool}`), 'Return cancelled').parameters.assignments!.assignments.flatMap((a) => [...a.value.matchAll(/The same confirmation card for (.+?) was already/g)].map((x) => x[1]!)))).includes(action), action);

// ---- Mappe --------------------------------------------------------------------------------------------------------
const SECRET = 'nur-im-dokument-77';
const ENTRIES: JsonObject[] = [
  { entity_type: 'account', name: 'Tagesgeld Muster', account_type: 'cash', bank: 'Lindenbank', account_number: 'DE02 1203 0000 0000 2020 51', owner_person: 'Lena Beispiel', currency: 'EUR', opening_balance: 100, interest_rate: 2, interest_credit_unit: 'month',
    interest_credit_interval: 3, interest_credit_day_of_month: -1 },
  { entity_type: 'account', name: 'Depot Muster', account_type: 'stocks_depot', settlement_account: 'Tagesgeld Muster' },
  { entity_type: 'stock_buy', depot: 'Depot Muster', isin: 'IE00TESTAAA1', name: 'Birken ETF', shares: 3, price_per_share: 100, order_fee: 1, asset_class: 'etf', depot_number: '7700112233', transaction_date: ago(30) },
  { entity_type: 'stock_buy', depot: 'Depot alt', symbol: 'USDT', isin: 'US00TESTUSD1', shares: 1, price_per_share: 0.123, quote_currency: 'usd' },
  { entity_type: 'reward', depot: 'Depot Muster', isin: 'IE00TESTAAA1', name: 'Birken ETF', shares: 0.5, transaction_date: ago(9) },
  { entity_type: 'insurance', name: 'Haftpflicht Muster', insurance_company: 'Eichenversicherung', policy_number: SECRET, annual_premium: 120, debit_account: 'Tagesgeld Muster', first_payment_date: ago(-20), schedule_unit: 'month', schedule_day_of_month: -2,
    policyholder_person: 'Erika Mustermann', coverage_amount: 1000000, claim_deadline_hours: 48, notes: 'Police im Ordner' },
  { entity_type: 'pension', name: 'Rente Muster', pension_type: 'private', provider: 'Eichenversicherung', contract_number: 'E-1', owner_person: 'Erika Mustermann', current_value: 5000, value_updated_at: ago(60), guaranteed_monthly_pension: 210,
    retirement_start_date: '2047-06-01', contribution_amount: 50, debit_account: 'Tagesgeld Muster', first_payment_date: ago(-20), schedule_day_of_month: 15 },
  { entity_type: 'pension_statement', pension: 'Rente Muster', statement_date: ago(60), reached_claim: 500, projection: 1500, scenario_1pct: 1700, scenario_2pct: 1900, em_monthly: 900, earning_points: 21.4321, regular_retirement_date: '2047-06-01' },
  { entity_type: 'recurring_payment', name: 'Gehalt Muster', direction: 'income', amount: 3000, account: 'Giro alt', schedule_unit: 'month', schedule_day_of_month: 28, first_payment_date: ago(-20) },
  { entity_type: 'real_estate', name: 'Wohnung Muster', current_value: 250000, value_updated_at: ago(60), living_area_m2: 71.5, year_built: 1994 },
  { entity_type: 'savings_goal', name: 'Urlaub Muster', goal_type: 'travel', target_amount: 1000, account: 'Giro alt', reserve_account: 'Tagesgeld Muster', first_payment_date: ago(-20), monthly_savings_rate: 100, priority: 2 },
  { entity_type: 'loan', name: 'Kredit Muster', lender: 'Lindenbank', original_amount: 80000, current_balance: 60000, disbursement_date: ago(400), interest_rate: 2, interest_rate_fixed_until: '2035-06-30', monthly_annuity: 400, first_payment_date: ago(-20),
    schedule_day_of_month: 1, debit_account: 'Giro alt', real_estate: 'Wohnung Muster' },
];
async function stage(rows: JsonObject[], valid = rows.length): Promise<string> {
  const r = await saved('finance.fn_import_stage', { rows, source: 'vision', chat_id: String(OWNER) });
  assert.equal(r.valid, valid, JSON.stringify(r.errors));
  return named(r.batch_id as string);
}
const shippedCommit = (what: string, batch_id: string) => v.recorded(`Karte von commit_import: ${what}`, () => b.shipped('commit_import', { batch_id })('Build Approval Summary', 'summary'));

test('commit_import: je Art eine Zeile, Karte Zeile für Zeile wie in n8n; Kurs-Symbol vor der Karte, alles gespeichert mit einem Ja', async () => {
  const giro = await saved('finance.fn_create_account', { name: 'Giro alt', account_type: 'cash', currency: 'EUR', opening_balance: 1000 });
  await saved('finance.fn_create_account', { name: 'Depot alt', account_type: 'stocks_depot', currency: 'EUR', settlement_id: giro.account_id });
  // Das eine Papier notiert in der Währung des Depots, das andere nur in einer fremden: Auch das wird übernommen, die Karte sagt es.
  quotes = { IE00TESTAAA1: ['AAA.X', 'AAA.DE'], US00TESTUSD1: ['UUU.L'] };
  charts = { 'AAA.X': listing(9000, 'USD'), 'AAA.DE': listing(101, 'EUR'), 'UUU.L': listing(0.125, 'EUR') };
  const batch_id = await stage(ENTRIES);
  // Diese zwei Tage leitet die Datenbank am Kalender ab.
  const cardRows = async () => (await b.admin.one<{ rows: ImportRow[] }>('SELECT finance.fn_import_card_rows($1::uuid) AS rows', [batch_id]))!.rows;
  const early = await cardRows();
  const derived = (type: string, part: string) => early.find((r) => r.entity_type === type)!.x[part] as JsonObject;
  NAMES['erste Gutschrift'] = derived('account', 'interest').first_credit_date;
  NAMES['Ende des Sparziels'] = derived('savings_goal', 'schedule').target_date;
  const parked = await v.sameCard('je Art eine Zeile', 'commit_import', { batch_id });
  assert.deepEqual(parked.request.params, { batch_id });
  assert.deepEqual((await b.admin.many<{ s: string; c: string | null }>("SELECT payload->>'provider_symbol' AS s, payload->>'provider_currency' AS c FROM finance.import_staging WHERE batch_id = $1 AND entity_type = 'stock_buy' ORDER BY row_no", [batch_id])),
    [{ s: 'AAA.DE', c: null }, { s: 'UUU.L', c: 'EUR' }]);
  assert.equal((await b.admin.many("SELECT id FROM finance.accounts WHERE name = 'Tagesgeld Muster'")).length, 0, 'vor dem Ja steht nichts in den Büchern');

  await sweep(await cardRows());
  delete NAMES['erste Gutschrift'];
  delete NAMES['Ende des Sparziels'];

  charts['UUU.L'] = listing(0, 'EUR');
  const got = plain(await b.commit(parked));
  const r = written(parked);
  const { positions_without_price, positions_without_asset_class, ...want } = await returned('commit_import', 'Return', { 'Import bundle (atomic)': r, 'Check positions': {} });
  assert.deepEqual([got.ok, got.committed, got.approved_via_card, got.created], [want.ok, 12, true, want.created]);
  assert.deepEqual([positions_without_price, positions_without_asset_class], [[], []]);
  // Ein Papier hat keinen Kurs bekommen und keine Anlageklasse.
  assert.deepEqual([got.positions_without_price, got.positions_without_asset_class].map((l) => (l as JsonObject[]).map((p) => p.name)), [['USDT'], ['USDT']]);
  assert.deepEqual(await b.admin.many("SELECT status, count(*)::int AS n FROM finance.import_staging WHERE batch_id = $1 GROUP BY status", [batch_id]), [{ status: 'committed', n: 12 }]);
});

// Was nicht auf der Karte steht, wird nicht gespeichert. Hier stehen nur Felder, die sie als abgeleiteten Wert (x) zeigt oder die gar nicht
// gespeichert werden (depot_holder, pension_id); dazu kommt das Personen-Feld jeder Art.
const SHOWN_DERIVED: Record<string, string[]> = {
  account: ['interest_day_count_convention', 'interest_auto_post', 'opening_balance'],
  stock_buy: ['quote_currency', 'transaction_date', 'symbol', 'depot_holder', 'cost_basis_total'],
  reward: ['symbol', 'isin', 'transaction_date'],
  insurance: ['premium_amount', 'annual_premium', 'valid_from'],
  pension_statement: ['pension_id'],
  savings_goal: ['target_date', 'monthly_savings_rate'],
};
test('Jedes Feld, das eine Import-Zeile tragen darf, liest die Karte dieser Art', async () => {
  const source = readFileSync(join(REPO, 'packages/finance/kern/lib/import_lines.ts'), 'utf8');
  const day = /const debitDay = .*/.exec(source)![0];
  const types = [...source.matchAll(/^ {2}(\w+): \['finance\.label\.\w+', (\w+)\]/gm)].map((m) => [m[1]!, m[2]!] as const);
  const missing = async (hide: string): Promise<string[]> => {
    const out: string[] = [];
    for (const [type, name] of types) {
      const body = new RegExp(`^(?:function|const) ${name}\\b[\\s\\S]*?^[}\\]]`, 'm').exec(source)![0];
      const code = (body + (body.includes('debitDay(') ? day : '')).replaceAll(hide, '');
      const { keys, person } = (await b.admin.one<{ keys: string[]; person: string | null }>('SELECT finance.fn_import_allowed_keys($1) AS keys, finance.fn_import_person_field($1) AS person', [type]))!;
      out.push(...keys.filter((k) => k !== person && !SHOWN_DERIVED[type]?.includes(k) && !new RegExp(`(?:\\bs\\.|')${k}\\b`).test(code)).map((k) => `${type}.${k}`));
    }
    return out;
  };
  assert.equal(types.length, 10);
  assert.deepEqual(await missing('\0'), []);
  assert.deepEqual(await missing('s.policy_number'), ['insurance.policy_number'], 'Gegenprobe');
});

// Dieselben Zeilen, je Angabe einmal weggelassen und einmal mit jedem Rand-Wert: So trifft der Vergleich jede Bedingung der Karte.
async function sweep(rows: ImportRow[]): Promise<void> {
  const find = (type: string, nth = 0): ImportRow => rows.filter((r) => r.entity_type === type)[nth]!;
  const setup: ImportRow = { ...find('stock_buy', 1), p: { ...find('stock_buy', 1).p, setup_hints: ['merger', 'split 4:1', 'split 2:1', 'buy_without_amount'], cost_origin: 'estimated' }, x: { ...find('stock_buy', 1).x, lots_count: 2, depot_number_to_store: '7700' } };
  const fixed: ImportRow = { ...find('account'), p: { ...find('account').p, account_type: 'fixed_deposit', fixed_deposit_maturity_date: '2030-01-31', fixed_deposit_auto_renew: false, opening_balance_date: ago(3), interest_posting_day_of_month: 5 } };
  const variants: ImportRow[] = [setup, fixed];
  for (const row of [...rows, setup, fixed]) {
    for (const part of ['p', 'x'] as const) for (const key of Object.keys(row[part])) {
      if (key === 'interest' || key === 'balance_value') continue;
      const words = key === 'setup_hints' ? [] : typeof row[part][key] === 'number' ? [0, '0', '-1', '-2'] : ['month', 'expense', 'wallet', 'batch', '2030-01-31'];
      for (const value of [undefined, null, '', ...words]) {
        variants.push({ ...row, [part]: { ...row[part], [key]: value } });
      }
    }
  }
  // Je Eintrag ab seiner Überschrift, ohne leere Schlüssel und ohne Zeilen, die leer entfallen.
  const entries = (summary: CardSummary): JsonObject[][] => {
    const lines = summary.lines.filter(Boolean).map((l) => JSON.parse(JSON.stringify(l, (_, v: unknown) => (v === null || v === '' ? undefined : v))) as JsonObject);
    const starts = lines.flatMap((l, i) => (l.kind === 'heading' ? [i] : []));
    return starts.map((from, i) => lines.slice(from, starts[i + 1]).filter((l) => !(l.omit_empty && !('value' in l))).map(({ omit_empty: _, ...l }) => l));
  };
  // Fast jede Zeile kommt hundertfach vor: Der Sollwert führt sie einmal auf, dazu je Variante ihre Nummern.
  const want = await v.recorded('Karte zu jeder Variante', async () => {
    const summary = await b.shipped('commit_import', { batch_id: 'x' }, OWNER, { 'Load batch summary': { rows: variants as unknown as JsonObject[] } })('Build Approval Summary', 'summary') as CardSummary;
    const known = new Map<string, number>();
    const numbers = entries(summary).map((entry) => entry.map((l) => { const key = JSON.stringify(l); if (!known.has(key)) known.set(key, known.size); return known.get(key)!; }));
    return { lines: [...known.keys()].map((key) => JSON.parse(key) as JsonObject), entries: numbers };
  });
  const [own, theirs] = [entries(commitCard(variants)), want.entries.map((entry) => entry.map((n) => want.lines[n]!))];
  assert.equal(theirs.length, own.length);
  assert.ok(variants.length > 500 && own.length === variants.length);
  for (const [i, entry] of own.entries()) assert.deepEqual(entry, theirs[i], JSON.stringify(variants[i]));
}

test('commit_import: nicht bereit, Probelauf gescheitert, nach dem Ja abgelehnt und Nein wie in n8n; die Mappe bleibt', async () => {
  const refused = async (batch_id: string, node: string) => {
    const got = plain(await b.result('commit_import', { batch_id }));
    const want = await v.recorded(`commit_import: ${node}`, async () => {
      const field = b.shipped('commit_import', { batch_id });
      const names = nodeOf(builtNodes('finance', 'tool_commit_import'), node).parameters.assignments!.assignments.map((a) => a.name).filter((n) => !['ok', 'card_sent'].includes(n));
      return Object.fromEntries(await Promise.all(names.map(async (n) => [n, await field(node, n)]))) as JsonObject;
    });
    assert.deepEqual(got, { ok: false, card_sent: false, ...want } as JsonObject);
    return got;
  };
  const goal: JsonObject = { entity_type: 'real_estate', name: 'Garten Muster', current_value: 9000 };
  const open = await stage([goal, { ...goal, name: '' }], 1);
  await refused(open, 'Batch not ready');
  await refused('00000000-0000-4000-8000-000000000000', 'Batch not ready');
  await refused((await b.admin.one<{ id: string }>("SELECT batch_id AS id FROM finance.import_staging WHERE status = 'committed' LIMIT 1"))!.id, 'Batch not ready');

  const batch_id = await stage([goal, { entity_type: 'account', name: 'Neu Muster', account_type: 'cash' }]);
  const status = async () => (await b.admin.one<{ s: string }>('SELECT string_agg(DISTINCT status, $2) AS s FROM finance.import_staging WHERE batch_id = $1', [batch_id, ',']))!.s;
  const no = plain(await b.cancelled(await v.sameCard('Immobilie und Konto', 'commit_import', { batch_id }), 'declined'));
  assert.deepEqual([no.ok, no.cancelled, await status()], [false, true, 'valid']);
  const late = await b.card('commit_import', { batch_id });
  await saved('finance.fn_create_account', { name: 'Neu Muster', account_type: 'cash', currency: 'EUR' });
  const lost = plain(await b.commit(late));
  assert.deepEqual([lost, await status()], [{ ok: false, error: (await returned('commit_import', 'Import rolled back', { 'Import bundle (atomic)': written(late) })).error }, 'valid']);
  const trial = await refused(batch_id, 'Dry run failed');
  assert.deepEqual((trial.errors as JsonObject[]).map((e) => e.row_no), [2]);
});

// ---- Dokument -----------------------------------------------------------------------------------------------------
const DOC = 'extract_finance_document';
const nodes = () => builtNodes('finance', `tool_${DOC}`);
const PDF = Buffer.from('%PDF-1.4\n');
type Answer = string | JsonObject | JsonObject[] | Error;
async function reader(...answers: Answer[]): Promise<{ ctx: CallContext; requests: ModelRequest[] }> {
  const requests: ModelRequest[] = [];
  const ctx = await b.context(OWNER, { task: 'Hier das Dokument', files: { fetch: async (): Promise<FileReply> => ({ ok: true, bytes: PDF, mime: 'application/pdf' }) }, model: { close: async () => {}, create: async (req): Promise<ModelReply> => {
    const answer = answers[requests.length] ?? assert.fail('unerwarteter Modell-Aufruf');
    requests.push(req);
    if (answer instanceof Error) throw answer;
    return { content: [{ type: 'text', text: typeof answer === 'string' ? answer : JSON.stringify(answer) }], stop: 'end_turn', ms: 1,
      usage: { input_tokens: 0, cache_creation_input_tokens: 0, ephemeral_1h_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 0, web_search_requests: 0 } };
  } } });
  return { ctx, requests };
}
const shaped = (node: string, answer: Answer, file_ids: string[]): Promise<JsonObject> => v.recorded(`${node}: ${JSON.stringify(answer).slice(0, 60)}`, () =>
  plain(runCode(nodes(), node, [{ content: [{ type: 'text', text: typeof answer === 'string' ? answer : JSON.stringify(answer) }], stop_reason: 'end_turn' }], { 'Collect files': { file_ids } })[0]));
const LAND: JsonObject = { entity_type: 'real_estate', name: 'Wiese', current_value: 4000 };
const BAD: JsonObject = { entity_type: 'real_estate', name: '' };
const TAX_ANSWER: JsonObject = {
  groups: [[1]], is_tax_assessment: true, assessment_date: ago(10), recipients: [' Erika Mustermann ', ''],
  income_tax: { present: true, tax_year: 2024, assessed_parts: [9000, 892], assessed_total: 9892, paid: [-8650], refunded: 0, result_amount: 1242, result_kind: 'pay', due_date: ago(-20), direct_debit: 'no' },
  prepayment: { present: false, dates: [], ongoing: { from_date: '', parts: [], total: null }, direct_debit: 'unknown' },
};

test('extract_finance_document: dieselben Anfragen ans Modell und dieselbe Form der Antwort wie der gebaute Ablauf', async () => {
  const model = await ownModel(b.admin, 'vision_extract');
  const one = (source_file: number, name: string, more: JsonObject = {}): JsonObject => ({ ...LAND, name, source_file, ...more });
  const many = Array.from({ length: 201 }, (_, i) => one(1, `N${i}`));
  const answers: Answer[] = ['kein JSON', 'null', '{"a":1}', [], '[{"x":1}]', [{ entity_type: 'bank_statement' }], many, ' ',
    // Datei 2 beginnt mit dem Ende von Datei 1; die gleiche Zeile innerhalb einer Datei bleibt, Datei 3 bringt nichts.
    [one(1, 'A'), one(1, 'B'), one(1, 'B'), one(2, 'B'), one(2, 'B'), one(2, 'C'), BAD], [one(1, 'A'), one(2, 'A'), one(3, 'A'), one(3, 'D'), BAD], `Hier:\n\`\`\`json\n${JSON.stringify([LAND, BAD])}\n\`\`\``];
  const codes: unknown[] = [];
  for (const [i, answer] of answers.entries()) {
    const input = { file_id: 'a1', more_file_ids: 'a2,a3', doc_hint: i ? 'Depot' : '' };
    const { ctx, requests } = await reader(answer);
    const got = plain(await b.result(DOC, input, ctx));
    const shape = await shaped('Shape rows', answer, ['a1', 'a2', 'a3']);
    codes.push(got.code ?? got.extracted_rows ?? '');
    if (shape.ok !== true) assert.deepEqual(got, await returned(DOC, 'Extraction failed', { 'Shape rows': shape }), JSON.stringify(answer).slice(0, 80));
    else {
      const { batch_id, valid, invalid, errors, balances } = got;
      named(batch_id as string);
      assert.deepEqual(got, await returned(DOC, 'Return', { 'Shape rows': shape, 'Stage extracted rows': { batch_id, valid, invalid, errors } as JsonObject, 'Resolve balances': { balances } as JsonObject }, {}, { Fehler: errors, Geldstände: balances }));
      assert.deepEqual((await b.admin.many<{ n: string }>("SELECT payload->>'name' AS n FROM finance.import_staging WHERE batch_id = $1 ORDER BY row_no", [batch_id as string])).map((r) => r.n), (JSON.parse(shape.rows as string) as JsonObject[]).map((r) => r.name));
    }
    if (i < 2) await sameRequest('Vision extract', input, requests[0]!, model);
  }
  assert.deepEqual(codes, ['', '', '', '', '', 'use_reconcile_bank_statement', 'too_many_rows', '', 5, 3, 2]);
  assert.deepEqual(await b.result(DOC, { file_id: 'a1' }, (await reader(new KernError('model', 'overloaded'))).ctx),
    { ok: false, code: '', error: 'Extraction failed (overloaded) - ask the user for a sharper photo, fewer files at once, or to dictate the data instead.' });
});
async function sameRequest(node: string, input: JsonObject, r: ModelRequest, model: string): Promise<void> {
  const want = await v.recorded(`${node}: Anfrage ans Modell zu ${JSON.stringify(input)}`, () => {
    const files = Array.from({ length: input.more_file_ids ? 3 : 1 }, () => ({ mime: 'application/pdf', b64: PDF.toString('base64') }));
    const { jsonBody } = nodeOf(nodes(), node).parameters as { jsonBody?: string };
    return JSON.parse(String(evaluate(jsonBody!, { Start: input, 'Load model config': { model: { vision_extract: 'claude-sonnet-latest' } }, 'Fetch telegram file': files }))) as JsonObject;
  });
  assert.deepEqual({ model: r.model, max_tokens: r.maxTokens, system: r.system, messages: r.messages, output_config: { effort: r.effort, ...(r.outputSchema ? { format: { type: 'json_schema', schema: r.outputSchema } } : {}) } }, { ...want, model });
  assert.deepEqual([r.usageName, r.noThinking], [b.tool(DOC).workflow, true]);
}

test('extract_finance_document: alles gültig bringt die Karte von commit_import im selben Aufruf; Ja, Nein, Absage; ein Geld-Stand wird nur angeboten', async () => {
  const balance: JsonObject = { entity_type: 'settlement_balance', depot: 'Depot alt', balance: 777, balance_date: ago(2) };
  const only = plain(await b.result(DOC, { file_id: 'a1' }, (await reader([balance])).ctx));
  assert.deepEqual(only, await returned(DOC, 'Return balances only', { 'Shape rows': await shaped('Shape rows', [balance], ['a1']), 'Resolve balances only': { balances: only.balances! } }, {}, { Geldstände: only.balances }));
  assert.deepEqual((only.balances as JsonObject[]).map((x) => [x.ok, x.account_name, x.balance]), [[true, 'Giro alt', 777]]);
  assert.equal((await b.admin.many("SELECT id FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = $1 AND (payload->>'amount')::numeric = 777", [String(OWNER)])).length, 1, 'Angebot für tool_reconcile_account');

  const answer = [{ ...LAND, notes: SECRET }, balance];
  const shape = await shaped('Shape rows', answer, ['a1']);
  const card = async (): Promise<Parked> => {
    const parked = await b.card(DOC, { file_id: 'a1' }, (await reader(answer)).ctx);
    assert.deepEqual(rendered(parked.request.summary), rendered(await shippedCommit('Wiese', named(parked.request.params.batch_id as string))));
    return parked;
  };
  const back = (parked: Parked, $json: JsonObject) => returned(DOC, 'Return card result', { 'Shape rows': shape, 'Stage extracted rows': { batch_id: parked.request.params.batch_id! }, 'Resolve balances': { balances: only.balances! } }, $json,
    { Meldung: $json.message ?? $json.error, Fehler: $json.errors, 'Fehler in Kürze': $json.error_summary, Geldstände: only.balances });
  const stopped = await card();
  const { outcome: _o, proposal: _p, ...no } = plain(await b.cancelled(stopped, 'declined'));
  assert.deepEqual(no, await back(stopped, { ok: false, cancelled: true, message: no.message! }));
  await cancelText('commit_import', b.tool(DOC).def.kind === 'write' ? (b.tool(DOC).def as { action: string }).action : '');

  const [yes, late] = [await card(), await card()];
  const got = plain(await b.commit(yes));
  assert.deepEqual(got, await back(yes, await returned('commit_import', 'Return', { 'Import bundle (atomic)': written(yes), 'Check positions': {} })));
  assert.equal(got.committed, 1);
  // Dieselbe Immobilie ist inzwischen da: nach dem Ja abgelehnt.
  const { error, ...lost } = plain(await b.commit(late));
  assert.deepEqual(lost, await back(late, { ok: false, error: error ?? lost.message! }));
  // Gültig, aber erst der Probelauf findet den Fehler: keine Karte.
  const unfit = [{ entity_type: 'stock_buy', depot: 'Depot alt', isin: 'IE00TESTCCC1', shares: 1, price_per_share: 10, asset_class: 'ETF' }, balance];
  const early = plain(await b.result(DOC, { file_id: 'a1' }, (await reader(unfit)).ctx));
  const { batch_id: next, message, errors, error_summary } = early as { batch_id: string; message: string; errors: JsonObject[]; error_summary: string };
  assert.deepEqual(early, { ...await back(late, { ok: false, card_sent: false, error: message, errors, error_summary }), batch_id: next });
  assert.ok(errors.length === 1 && (early as JsonObject).approval_card_sent === false);
  const steps = JSON.stringify([await b.admin.many('SELECT content FROM agent.run_steps'), b.log]);
  assert.ok(!steps.includes(SECRET) && !steps.includes(String(LAND.name)), 'keine Angabe des Dokuments im Protokoll');
});

test('extract_finance_document: Steuerbescheid mit eigenem Schema und eigener Karte; Rückfrage, Absagen und Ergebnis wie in n8n', async () => {
  const input = { file_id: 'a1', account_name: 'Giro alt' };
  const model = (await b.admin.one<{ v: string }>("SELECT value AS v FROM core.config WHERE category = 'model' AND key = 'vision_extract'"))!.v;
  const none = { ...TAX_ANSWER.prepayment as JsonObject };
  const odd: Answer[] = ['kein JSON', 'null', { ...TAX_ANSWER, is_tax_assessment: false }, { ...TAX_ANSWER, income_tax: { present: false }, prepayment: none }];
  for (const answer of odd) assert.deepEqual(plain(await b.result(DOC, input, (await reader(answer)).ctx)), await returned(DOC, 'Not readable', { 'Shape tax assessment': await shaped('Shape tax assessment', answer, ['a1']) }));
  const two = { ...TAX_ANSWER, groups: [[2]] };
  const split = plain(await b.result(DOC, { ...input, more_file_ids: 'a2' }, (await reader(two)).ctx));
  assert.deepEqual([split, split.groups], [await returned(DOC, 'Not readable', { 'Shape tax assessment': await shaped('Shape tax assessment', two, ['a1', 'a2']) }), [['a2'], ['a1']]]);

  // Zahlen, die nicht zusammenpassen, und eine offene Rückfrage enden ohne Karte.
  const income = TAX_ANSWER.income_tax as JsonObject;
  const given = async (answer: Answer) => ({ 'Shape tax assessment': await shaped('Shape tax assessment', answer, ['a1']) });  for (const [ask, answer, code] of [[input, { ...TAX_ANSWER, income_tax: { ...income, result_amount: 1224 } }, 'numbers_mismatch'], [{ file_id: 'a1' }, { ...TAX_ANSWER, assessment_date: 'unlesbar' }, 'incomplete']] as const) {
    const got = await b.result(DOC, ask, (await reader(...('account_name' in ask ? [answer] : [[{ entity_type: 'tax_assessment' }], answer]))).ctx);
    const shape = await given(answer);
    assert.deepEqual([got.ok, got.card_sent, got.code, got.error], [false, false, code, await v.recorded(`${DOC}: Dry run rejected, ${code}`, () => b.shipped(DOC, ask, OWNER, shape)('Dry run rejected', 'error'))]);
  }

  const pre: JsonObject = { ...TAX_ANSWER, income_tax: { present: false }, prepayment: { present: true, dates: [{ date: ago(-40), parts: [300, 30], total: 330 }], ongoing: { from_date: ago(-400), parts: [250], total: null }, direct_debit: 'yes' } };
  for (const [answer, title] of [[TAX_ANSWER, 'finance.hitl.import_tax_assessment'], [pre, 'finance.hitl.import_tax_prepayment']] as const) {
    // Ohne Angabe ordnet der erste Aufruf das Dokument nur ein; mit Angabe entfällt er.
    const { ctx, requests } = await reader(...(title.endsWith('prepayment') ? [answer] : [[{ entity_type: 'tax_assessment' }], answer]));
    const ask = title.endsWith('prepayment') ? input : { file_id: 'a1' };
    if (!title.endsWith('prepayment')) await b.admin.many("UPDATE finance.accounts SET status = 'closed' WHERE status = 'active' AND account_type = 'cash' AND name <> 'Giro alt'");
    const parked = await b.card(DOC, ask, ctx);
    const shape = await given(answer);
    // Fristen und Raten rechnet die Datenbank am Kalender; der Ablauf setzt ihre Zeilen unverändert auf die Karte.
    const { r: trial } = (await b.admin.one<{ r: JsonObject }>("SELECT core.fn_dry_run('finance.fn_import_tax_assessment(jsonb)'::regprocedure, $1::jsonb) AS r", [JSON.stringify({ ...shape['Shape tax assessment'], ...ask, chat_id: String(OWNER) })]))!;
    assert.deepEqual(rendered(parked.request.summary), rendered(await v.recorded(`${DOC}: Karte, ${title}`, () => b.shipped(DOC, ask, OWNER, shape)('Build Approval Summary', 'summary'), { Kartenzeilen: trial.card_lines })));
    assert.deepEqual([parked.request.summary.title, parked.request.summary.approve_key, parked.request.tier], [title, 'finance.hitl.btn_take_over', await b.shippedTier(DOC)]);
    await sameRequest('Read tax assessment', ask, requests.at(-1)!, model);
    const action = String((plain(await b.cancelled(parked, 'declined'))).message);
    assert.ok(action.includes('the tax assessment import (nothing was saved)'), action);
    await cancelText(DOC, 'the tax assessment import (nothing was saved)');
    const got = plain(await b.commit(parked));
    const r = written(parked);
    const ids = (r.payments as JsonObject[]).map((p) => p.recurring_payment_id!);
    assert.deepEqual(got, await returned(DOC, 'Return tax assessment', { 'Import tax assessment (atomic)': { ...r, new_payment_ids: ids } }, {}, { Bericht: r.tell_user, ...(ids.length > 1 ? { 'neue Zahlungen': ids } : {}) }));
    assert.ok((got.new_payment_ids as unknown[]).length > 0);
  }
});

// ---- Ersteinrichtung ----------------------------------------------------------------------------------------------
const closes = (currency: string, points: [second: number, close: number | null][]): JsonObject => ({ meta: { currency }, timestamp: points.map(([s]) => s), indicators: { quote: [{ close: points.map(([, c]) => c) }] } });

test('fetchHistoricPrice: derselbe Schlusskurs wie der gebaute Ablauf; fremde Währung, Lücken und Ausfälle geben keinen', async () => {
  // Feste Tage: Die Adresse eines Kurses trägt sie als Sekunden, und die hält kein Sollwert relativ zu heute.
  const at = (days: number) => Date.parse('2026-06-30T08:00:00Z') / 1000 - days * 86_400;
  const day = new Date(at(120) * 1000).toISOString().slice(0, 10);
  const series = (currency: string, ...days: [number, number | null][]): JsonObject => closes(currency, days.map(([d, c]) => [at(d), c]));
  quotes = { DE00TESTSPIN: ['S.X', 'S.L', 'S.DE'], GB00TESTPNC1: ['P.L'], DE00TESTNULL: ['N.DE'], DE00TESTLEER: ['L.DE'] };
  charts = { 'S.X': series('USD', [120, 9]), 'S.L': { meta: { currency: 'EUR' } }, 'S.DE': series('EUR', [123, 24], [121, 25], [120, null], [118, 99]), 'P.L': series('GBp', [120, 250]), 'N.DE': series('EUR', [120, 0]), 'L.DE': {} };
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (...args: unknown[]) => Promise<{ json: JsonObject }[]>;
  const shipped = async (q: JsonObject): Promise<[price: unknown, urls: string[]]> => {
    const code = new AsyncFunction('$', nodeOf(builtNodes('finance', 'sub_fetch_historic_price'), 'Fetch close').parameters.jsCode!);
    const [found] = await code.call({ helpers: { httpRequest: async ({ url }: { url: string }) => (await http.request({ url, timeoutMs: 1 })).json() } }, () => ({ item: { json: q } }));
    return [found!.json.price, asked.splice(0)];
  };
  const reach = { http, signal: new AbortController().signal };
  const prices: unknown[] = [];
  for (const q of [{ isin: 'DE00TESTSPIN', date: day, currency: 'EUR' }, { isin: 'gb00testpnc1', date: `${day}T00:00:00`, currency: 'GBP' }, { isin: 'DE00TESTSPIN', date: day, currency: 'CHF' }, { isin: 'DE00TESTNULL', date: day, currency: 'EUR' },
    { isin: 'DE00TESTLEER', date: day, currency: 'EUR' }, { isin: 'zu kurz', date: day, currency: 'EUR' }, { isin: 'DE00TESTSPIN', date: 'morgen', currency: 'EUR' }]) {
    asked.length = 0;
    const got = await fetchHistoricPrice(reach, q);
    const urls = asked.splice(0);
    assert.deepEqual([got, urls], await v.recorded(`Schlusskurs und Adressen zu ${JSON.stringify(q)}`, () => shipped(q)), JSON.stringify(q));
    prices.push(got);
  }
  assert.deepEqual(prices, [25, 2.5, null, null, null, null, null]);
  assert.equal(await fetchHistoricPrice({ ...reach, http: { request: async () => { throw new KernError('http', 'http_unreachable'); } } }, { isin: 'DE00TESTSPIN', date: day, currency: 'EUR' }), null);
});

test('import_setup: jeder Schritt gibt zurück, was die Datenbank ableitet; nur das Umstellen des Startpunkts hat eine Karte', async () => {
  const TOOL = 'import_setup';
  await b.admin.many("UPDATE finance.accounts SET status = 'closed' WHERE status = 'active'");
  const calls: { fn: string; params: JsonObject; r: JsonObject }[] = [];
  const watched: Db = { ...b.db, as: (role) => { const q = b.db.as(role); return { ...q, fn: async <T,>(fn: string, params: JsonObject) => { const r = await q.fn(fn as `finance.fn_${string}`, params); calls.push({ fn, params, r }); return r as T; } }; } } as Db;
  // Der Ablauf reicht die Antwort nur weiter; was darin steht, hängt an der Datei und am Tag. Kurzes bleibt im Sollwert.
  const fields = (r: JsonObject): Names => Object.fromEntries(Object.entries(r).filter(([, value]) => JSON.stringify(value).length > 15).map(([key, value]) => [`Antwort ${key}`, value]));
  const run = async (input: JsonObject, file: string[][], task = 'weiter') => {
    const ctx = await b.context(OWNER, { task, db: watched, files: { fetch: async (id): Promise<FileReply> => { assert.equal(id, 'f1'); return { ok: true, mime: 'text/csv', bytes: Buffer.from(file.map((r) => r.map((c) => `"${c}"`).join(',')).join('\n')) }; } } });
    calls.length = 0;
    const got = plain(await b.result(TOOL, input, ctx));
    const { fn, params, r } = calls.at(-1)!;
    assert.equal(fn, 'finance.fn_setup_advance');
    assert.deepEqual(got, await returned(TOOL, 'Return', { Advance: { r }, 'Reanchor (atomic)': null, 'Cancel setup': { r } }, {}, fields(r)), JSON.stringify(input));
    return { got, params };
  };
  assert.deepEqual(plain(await b.result(TOOL, {})), await returned(TOOL, 'No open setup', {}));

  const HEAD = 'datetime,date,account_type,category,type,asset_class,name,symbol,shares,price,amount,fee,tax,currency,original_amount,original_currency,fx_rate,description,transaction_id,counterparty_name,counterparty_iban,payment_reference,mcc_code'.split(',');
  const row = (days: number, category: string, type: string, cls: string, name: string, isin: string, shares: string, price: string, amount: string): string[] =>
    [`${ago(days)}T10:00:00Z`, ago(days), 'DEFAULT', category, type, cls, name, isin, shares, price, amount, '', '', 'EUR', '', '', '', '', `t${days}`, '', '', '', ''];
  const file = [HEAD, row(300, 'CASH', 'CUSTOMER_INPAYMENT', '', '', '', '', '', '5000.00'), row(200, 'TRADING', 'BUY', 'FUND', 'Birken ETF', 'IE00TESTBBB1', '2.0', '50.00', '-100.00'),
    row(120, 'CORPORATE_ACTION', 'SPIN_OFF', 'STOCK', 'Teil AG', 'DE00TESTSPIN', '4.0', '', '')];
  const begin = async (table: string[][]) => await b.admin.fn('finance.fn_setup_begin', { chat_id: String(OWNER), file_id: 'f1', table: { rows: table } });
  quotes = { DE00TESTSPIN: ['S.DE'] };
  charts = { 'S.DE': closes('EUR', ([[123, 24], [121, 25], [120, null], [118, 99]] as const).map(([days, price]) => [Date.parse(`${ago(days)}T08:00:00Z`) / 1000, price])) };
  assert.equal((await begin(file)).setup, true);
  const table = { rows: file };
  // Wie lange eine Einrichtung offen bleibt, sagt die Einstellung, nicht feste 7 Tage.
  await b.admin.many("UPDATE core.config SET value = '10' WHERE category = 'finance' AND key = 'setup_session_days'");
  await b.admin.many("UPDATE finance.setup_session SET created_at = now() - interval '8 days'");

  // Der Stand muss in der Nachricht stehen.
  const stale = await run({ question_key: 'current_balance', answer: '1234.56' }, file);
  assert.deepEqual([stale.got.ok, stale.got.card, stale.params], [false, null, { chat_id: String(OWNER), action: 'continue', question_key: 'current_balance', answer: '1234.56', amount: null, user_message: 'weiter', table, historic_price: null }]);
  const cash = (await run({ question_key: 'current_balance', answer: '1234.56' }, file, 'Gerade 1234,56 Euro')).got;
  assert.deepEqual([cash.phase, (cash.card as JsonObject).tool], ['cash_account', 'tool_create_account']);
  const account = await saved('finance.fn_create_account', { ...(cash.card as { params: JsonObject }).params, chat_id: String(OWNER), user_message: 'ja' });
  assert.equal((await run({}, file)).got.phase, 'depot');
  await saved('finance.fn_create_account', { name: 'Depot Export', account_type: 'stocks_depot', currency: 'EUR', settlement_id: account.account_id });
  const { got: positions } = await run({}, file);
  assert.deepEqual([positions.phase, (positions.card as JsonObject).tool], ['positions', 'tool_commit_import']);
  await b.commit(await v.sameCard('Ersteinrichtung', 'commit_import', { batch_id: named(positions.batch_id as string) }));
  // Offener Punkt mit ISIN, Tag und Stück: Der alte Schlusskurs kommt vorher dazu, der Vorschlag wird in der Datenbank gerechnet.
  const { got: point, params } = await run({}, file);
  assert.deepEqual([point.phase, params.historic_price, (point.ask as JsonObject).suggested_amount], ['open_items', 25, 100]);
  asked.length = 0;
  assert.equal((await run({ action: 'cancel' }, file)).got.phase, 'cancelled');
  assert.deepEqual([asked, await b.admin.many('SELECT id FROM finance.setup_session')], [[], []]);

  // Datei mit gedrucktem Stand zu einem Konto, das mit einem späteren begann: Karte.
  const [y, m] = ago(45).split('-').map(Number) as [number, number];
  const us = (d: Date) => `${d.getUTCMonth() + 1}/${d.getUTCDate()}/${d.getUTCFullYear()}`;
  const [from, to] = [new Date(Date.UTC(y, m - 1, 1)), new Date(Date.UTC(y, m, 0))];
  const printed = [['Test Person', '', '', 'Summary', ''], [`${us(from)}-${us(to)}`, '', '', 'Opening', '100'], ['', '', '', 'Payments in', '5'], ['', '', '', 'Payments out', '0'], ['', '', '', 'Closing', '105'], ['All Goals', '', '', '', ''],
    ['Date', 'Payment type', 'In', 'Out', 'Balance'], [us(from), 'Go & Grow returns', '2', '', '102'], [us(new Date(Date.UTC(y, m - 1, 4))), 'Go & Grow returns', '3', '', '105']];
  await saved('finance.fn_create_account', { name: 'Go Muster', account_type: 'p2p', bank: 'Bondora', currency: 'EUR', opening_balance: 105 });
  assert.equal((await begin(printed)).phase, 'reanchor');
  const ctx = () => b.context(OWNER, { files: { fetch: async (): Promise<FileReply> => ({ ok: true, mime: 'text/csv', bytes: Buffer.from(printed.map((r) => r.map((c) => `"${c}"`).join(',')).join('\n')) }) } });
  const peek = await b.admin.fn('finance.fn_setup_next', { chat_id: String(OWNER), table: { rows: printed } });
  const given = { 'Peek next': { r: peek }, 'Read table': { rows: printed } };
  assert.equal((await run({}, printed)).got.phase, 'reanchor');
  for (const [name, day] of [['Vortag', new Date(+from - 86_400_000)], ['Monatsanfang', from], ['Monatsende', to]] as const) NAMES[name] = day.toISOString().slice(0, 10);
  const no = plain(await b.cancelled(await v.sameCard('Startpunkt', TOOL, { action: 'reanchor' }, await ctx(), given), 'declined'));
  assert.equal(no.cancelled, true);
  const parked = await v.sameCard('Startpunkt', TOOL, { action: 'reanchor' }, await ctx(), given);
  const set = plain(await b.commit(parked));
  const moved = written(parked);
  assert.deepEqual(set, await returned(TOOL, 'Return', { Advance: null, 'Reanchor (atomic)': { r: moved } }, {}, fields(moved)));
  assert.equal((await b.admin.one<{ b: number }>("SELECT finance.fn_get_balance(id)::float8 AS b FROM finance.accounts WHERE name = 'Go Muster'"))!.b, 100);
});
