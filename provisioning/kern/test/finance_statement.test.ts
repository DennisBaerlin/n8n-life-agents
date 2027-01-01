// Kontostand bestätigen, Auszug und Bank-Export einspielen, zurücknehmen. Maßstab sind Karte, Absage und Rückgabe der letzten n8n-Abläufe
// (fixtures/shipped/finance_statement.json) zu denselben Antworten der Datenbank. Alle Werte sind erfunden, alle Tage relativ zu heute.
import assert from 'node:assert/strict';
import { after, afterEach, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { CallContext, CardLine, FileReply, JsonObject, ModelReply, ModelRequest } from '../src/types.ts';
import { OWNER, ownModel, PARTNER } from './helpers.ts';
import { namedValues } from './shipped_names.ts';
import type { NamedValues } from './shipped_names.ts';
import { renderCard, toolBench } from './tool_bench.ts';
import type { Parked, ToolBench } from './tool_bench.ts';

// Der Monat des Auszugs, zwei Monate zurück. Seine Tage stehen in den Sollwerten als Name.
const month = (() => { const d = new Date(Date.now() - 60 * 86_400_000); const at = (m: number, day: number) => new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + m, day)).toISOString().slice(0, 10); return { at, start: at(0, 1), end: at(1, 0) }; })();
const MONTH = { Vortag: month.at(0, 0), Monatsanfang: month.start, 'Tag 3': month.at(0, 3), 'Tag 9': month.at(0, 9), 'Tag 18': month.at(0, 18), Monatsende: month.end, Folgetag: month.at(1, 1),
  Auszugsmonat: month.start.slice(0, 7), 'Monat davor': month.at(-1, 1).slice(0, 7), 'zwei Monate davor': month.at(-2, 1).slice(0, 7) };

let b: ToolBench;
let v: NamedValues;
before(async () => { b = await toolBench('finance', 'finance', { shipped: 'finance_statement' }); v = namedValues(b, MONTH); });
after(async () => { await b?.drop(); });
afterEach(() => { assert.deepEqual(b.alerts, []); });

const plain = (v: unknown): JsonObject => JSON.parse(JSON.stringify(v)) as JsonObject;
const ago = (days: number): string => new Date(Date.now() - days * 86_400_000).toLocaleDateString('sv-SE', { timeZone: 'Europe/Berlin' });
const saved = async (fn: `finance.fn_${string}`, params: JsonObject): Promise<JsonObject> => {
  const r = await b.admin.fn(fn, params);
  assert.equal(r.ok, true, JSON.stringify(r));
  return r;
};
const accountId = async (name: string): Promise<number> => (await b.admin.one<{ id: number }>('SELECT id FROM finance.accounts WHERE name = $1', [name]))!.id;
const balance = async (name: string): Promise<number> => (await b.admin.one<{ b: number }>('SELECT finance.fn_get_balance(id)::float8 AS b FROM finance.accounts WHERE name = $1', [name]))!.b;
type Items = Record<string, unknown>;
// Rückgabe eines Knotens im gebauten Ablauf zu denselben Antworten der Datenbank. Ausblick, fällige Auszüge und der fertige Satz hängen am
// Kalender: Sie kommen aus der Datenbank von heute, der Sollwert sagt nur, wo sie stehen.
const returned = (tool: string, node: string, items: Items, $json: JsonObject = {}): Promise<JsonObject> => {
  const { r } = (items['Apply statement'] ?? {}) as { r?: JsonObject };
  const { say } = (items['Say result'] ?? {}) as { say?: string };
  return v.recorded(`${tool}: ${node}`, { Satz: say, Ausblick: r?.outlook, 'fällige Auszüge': r?.statements_due });
};
// Pflichtfelder der fertigen Antwort: Der Satz kommt so nur, wenn der Nutzer sonst nichts wollte.
const REPLY = { user_also_asked: false, user_language: 'en' };
// Was der Knoten vor der Rückgabe des gebauten Ablaufs aus dieser Buchung macht, dazu seine Eingaben. Seine Abfrage läuft in beiden Fällen.
const saidItems = async (tool: string, booked: JsonObject, reply: JsonObject = REPLY): Promise<Items> => ({ Start: reply,
  'Say result': (await b.admin.one<JsonObject>(await v.recorded(`${tool}: Abfrage „Say result“`),
    [JSON.stringify({ chat_id: String(OWNER), report: booked.report ?? [], lang: reply.user_language })]))! });
const resultOf = (o: { card: Parked } | { result: JsonObject }): JsonObject => ('result' in o ? plain(o.result) : assert.fail('unerwartete Karte'));
const cardOf = (o: { card: Parked } | { result: JsonObject }): Parked => ('card' in o ? o.card : assert.fail(`keine Karte: ${JSON.stringify(o.result)}`));
const amounts = async (name: string): Promise<number[]> => (await b.admin.many<{ amount: number }>('SELECT t.amount::float8 AS amount FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id WHERE a.name = $1 ORDER BY t.transaction_date, t.id', [name])).map((t) => t.amount);
const noCardYet = async (ctx: CallContext) => assert.deepEqual(b.written(ctx.runId), []);

// ---- Kontostand bestätigen und zurücknehmen -----------------------------------------------------------------------
test('reconcile_account, reconcile_accounts_batch, void_bank_statement: Karte und Rückgabe wie in n8n, gebucht erst mit dem Ja', async () => {
  for (const [name, opening] of [['Giro', 1000], ['Tagesgeld', 500]] as const) {
    await saved('finance.fn_create_account', { name, account_type: 'cash', currency: 'EUR', opening_balance: opening, opening_balance_date: ago(40) });
  }
  await saved('finance.fn_create_account', { name: 'Depot', account_type: 'stocks_depot', currency: 'EUR', settlement_id: await accountId('Giro') });
  for (const [name, account] of [['Strom Muster', 'Giro'], ['Wasser Muster', 'Tagesgeld']] as const) {
    await saved('finance.fn_create_recurring_payment', { name, account_id: await accountId(account), direction: 'expense', amount: 80, schedule_unit: 'month', first_payment_date: ago(10) });
  }

  const cases: { tool: string; input: JsonObject; task: string; who?: number; items(r: JsonObject): Items; balances: [number, number] }[] = [
    { tool: 'reconcile_account', input: { account_name: 'giro', confirmed_balance: 1234.5, reconciliation_date: ago(20), notes: 'Zinsen fehlen' }, task: `Auf dem Giro waren es am ${ago(20)} 1.234,50`,
      items: (r) => ({ 'Reconcile (atomic)': r }), balances: [1234.5, 500] },
    // Ohne Abweichung; eine offene Zahlung gilt damit als erledigt, und die Karte sagt es.
    { tool: 'reconcile_account', input: { account_name: 'Giro', confirmed_balance: 1234.5 }, task: 'Giro steht bei 1234,50', who: PARTNER, items: (r) => ({ 'Reconcile (atomic)': r }), balances: [1234.5, 500] },
    { tool: 'reconcile_accounts_batch', input: { accounts: '[{"account_name":"Giro","confirmed_balance":1234.5},{"account_name":"Tagesgeld","confirmed_balance":480,"notes":"alt"}]' }, task: 'Giro 1234,50 und Tagesgeld 480',
      items: () => ({}), balances: [1234.5, 480] },
    { tool: 'void_bank_statement', input: { account_name: 'Tagesgeld' }, task: 'Nimm das zurück', items: (r) => ({ 'Void reconciliation': { r }, 'Read latest reconciliation': { account_label: r.account_label ?? null, account_name: 'Tagesgeld' } }), balances: [1234.5, 500] },
  ];
  const notes: unknown[] = [];
  for (const c of cases) {
    const parked = await v.sameCard(c.task, c.tool, c.input, await b.context(c.who ?? OWNER, { task: c.task }));
    notes.push(parked.request.summary.lines.filter((l) => l.kind === 'note').map((l) => [l.value, l.params?.names]));
    await noCardYet(parked.ctx);
    const got = plain(await b.commit(parked));
    const [r] = b.written(parked.ctx.runId);
    const want = await returned(c.tool, 'Return', c.items(r!), r!);
    // Die Anzeige des Kontos kommt aus der Abfrage vor der Karte.
    if (c.tool === 'void_bank_statement') want.account_label = (await b.admin.one<{ l: string }>("SELECT label AS l FROM finance.fn_resolve_account('Tagesgeld')"))!.l;
    assert.deepEqual(got, want, c.tool);
    assert.deepEqual([await balance('Giro'), await balance('Tagesgeld')], c.balances, c.tool);
  }
  assert.deepEqual([notes[1], notes[2]], [[['finance.note.reconcile_closes_due', ['Strom Muster']]], [['finance.note.reconcile_closes_due_account', ['Wasser Muster']]]]);

  for (const [tool, input, node] of [
    ['reconcile_account', { account_name: 'Gibt es nicht', confirmed_balance: 1 }, 'Account ambiguous'],
    ['reconcile_account', { account_name: 'Depot', confirmed_balance: 1 }, 'Reconcile blocked'],
    ['reconcile_accounts_batch', { accounts: '[{"account_name":"Gibt es nicht","confirmed_balance":1}]' }, 'Preview failed'],
    ['reconcile_accounts_batch', { accounts: 'kaputt' }, 'Preview failed'],
    ['void_bank_statement', { account_name: 'Gibt es nicht' }, 'Nothing to undo'],
    ['void_bank_statement', { account_name: 'Tagesgeld' }, 'Nothing to undo'],
  ] as const) await b.sameRefusal(tool, input, node);
});

// ---- Auszug als Foto oder PDF -------------------------------------------------------------------------------------
const PDF = Buffer.from('%PDF-1.4\n');
const IBAN = 'DE25000000000000000004';
const TOOL = 'reconcile_bank_statement';
const SECRET_PURPOSE = 'Zweck nur im Auszug';
const line = (day: number, amount: number, counterparty: string, more: JsonObject = {}): JsonObject => ({ date: month.at(0, day), amount, counterparty, counterparty_iban: '', creditor_id: '', mandate_ref: '', purpose: SECRET_PURPOSE, recurring_kind: 'other', series: '', rhythm_hint: 'unknown', ...more });
const RENT = line(3, -850, 'Hausverwaltung Muster', { recurring_kind: 'rent', series: 'Miete', rhythm_hint: 'monthly' });
const STATEMENT: JsonObject = { groups: [[1]], is_statement: true, account_number: IBAN, account_holder: 'Erika Mustermann', currency: 'EUR', period_start: month.start, period_end: month.end, opening_balance: 2000, closing_balance: 1109.9, lines: [RENT, line(18, -40.1, 'Kiosk Muster', { recurring_kind: 'direct_debit', creditor_id: 'DE00ZZZ00000000000', mandate_ref: 'M1' })] };

async function reader(answer: string | JsonObject | Error, more: { reply?: FileReply; stop?: ModelReply['stop'] } = {}): Promise<{ ctx: CallContext; asked: ModelRequest[] }> {
  const asked: ModelRequest[] = [];
  const ctx = await b.context(OWNER, {
    files: { fetch: async () => more.reply ?? { ok: true, bytes: PDF, mime: 'application/pdf' } },
    model: { close: async () => {}, create: async (req) => {
      asked.push(req);
      if (answer instanceof Error) throw answer;
      return { content: [{ type: 'text', text: typeof answer === 'string' ? answer : JSON.stringify(answer) }], stop: more.stop ?? 'end_turn', usage: { input_tokens: 0, cache_creation_input_tokens: 0, ephemeral_1h_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 0, web_search_requests: 0 }, ms: 1 };
    } },
  });
  return { ctx, asked };
}
const shaped = (answer: string | JsonObject, file_ids: string[], stop = 'end_turn'): Promise<JsonObject> => v.recorded(`Shape statement: ${JSON.stringify(answer).slice(0, 60)}`);

test('reconcile_bank_statement: dieselbe Anfrage ans Modell und dieselbe Absage wie der gebaute Ablauf', async () => {
  const model = await ownModel(b.admin, 'vision_extract');
  const inputOf = (doc_hint: string): JsonObject => ({ file_id: 'a1', more_file_ids: 'a2', doc_hint, ...REPLY });
  const wanted = (doc_hint: string): Promise<JsonObject> => v.recorded(`Read statement: Anfrage ans Modell, Hinweis „${doc_hint}“`);
  const wants: Record<string, JsonObject> = { '': await wanted(''), 'Auszug Oktober': await wanted('Auszug Oktober') };
  const answers: [string | JsonObject, ModelReply['stop']?][] = [['kein JSON'], ['null'], ['[]'], [{ ...STATEMENT, groups: [[1, 2]] }, 'max_tokens'], [' '], [{ ...STATEMENT, groups: [[1, 2]], is_statement: false }],
    [{ ...STATEMENT, groups: [[2]], lines: [] }], [{ groups: [[1, 1, 7], 'x', [2]] }], [{ groups: 'x' }]];
  const codes: unknown[] = [];
  for (const [answer, stop] of answers) {
    const input = inputOf(codes.length ? 'Auszug Oktober' : '');
    const { ctx, asked: [request, ...more] } = await (async () => { const r = await reader(answer, { stop }); const got = plain(await b.result(TOOL, input, r.ctx)); const shape = await shaped(answer, ['a1', 'a2'], stop);
      assert.deepEqual(got, await returned(TOOL, 'Not readable', { 'Shape statement': shape }), JSON.stringify(answer)); codes.push(got.code); return r; })();
    const want = wants[String(input.doc_hint)]!;
    assert.deepEqual({ model: request!.model, max_tokens: request!.maxTokens, system: request!.system, messages: request!.messages, output_config: { effort: request!.effort, format: { type: 'json_schema', schema: request!.outputSchema } } }, { ...want, model });
    assert.deepEqual([request!.usageName, request!.noThinking, more], [b.tool(TOOL).workflow, true, []]);
    await noCardYet(ctx);
  }
  assert.deepEqual(codes, ['unreadable', 'several_documents', 'several_documents', 'unreadable', 'unreadable', 'not_a_statement', 'several_documents', 'several_documents', 'several_documents']);
  assert.match(String((await b.result(TOOL, { file_id: 'a1', ...REPLY }, (await reader(new KernError('model', 'overloaded'))).ctx)).error), /^The statement could not be read \(overloaded\) - ask/);

  // Eine Export-Datei geht an ihr eigenes Werkzeug und kostet keinen Aufruf des Modells.
  const csv: FileReply = { ok: true, bytes: Buffer.from('a;b\n1;2\n'), mime: 'text/csv' };
  for (const [ids, file_count] of [[{ file_id: 'a1' }, 1], [{ file_id: 'a1', more_file_ids: 'a2' }, 2]] as const) {
    const { ctx, asked } = await reader(STATEMENT, { reply: csv });
    assert.deepEqual([await b.result(TOOL, { ...ids, ...REPLY }, ctx), asked], [{ ok: false, error: (await returned(TOOL, 'File unusable', { 'Collect files': { mime: 'text/csv', failed_file_id: 'a1', file_count } })).error }, []]);
  }
});

test('reconcile_bank_statement: Karte, Anpassen und Buchung wie in n8n; ein schon bestätigter Monat bringt nur Vorschläge; nichts vom Auszug im Protokoll', async () => {
  const input = { file_id: 'a1', doc_hint: 'Auszug', ...REPLY };
  // Das Konto fehlt noch: Der geprüfte Endstand liegt danach als Angebot bereit.
  const elsewhere = { ...STATEMENT, account_number: 'DE46000000000000000014' };
  const unknown = await reader(elsewhere);
  const prep = await b.admin.fn('finance.fn_statement_prepare', await shaped(elsewhere, ['a1']));
  assert.deepEqual(plain(await b.result(TOOL, input, unknown.ctx)), await returned(TOOL, 'Statement not ready', { 'Prepare statement': { r: prep } }));
  assert.deepEqual([prep.code, prep.balance_verified], ['account_unknown', true]);
  const opened = await b.admin.fn('finance.fn_create_account', { name: 'Neues Konto', account_type: 'cash', currency: 'EUR', account_number: elsewhere.account_number, opening_balance: 1109.9, opening_balance_date: month.end, chat_id: String(OWNER), user_message: 'ja, neu' });
  assert.equal(opened.ok, true, 'das Angebot ersetzt die Zahl in der Nachricht');

  await saved('finance.fn_create_account', { name: 'Auszugskonto', account_type: 'cash', currency: 'EUR', account_number: IBAN, opening_balance: 2000, opening_balance_date: month.at(0, 0) });
  await saved('finance.fn_create_recurring_payment', { name: 'Miete Muster', account_id: await accountId('Auszugskonto'), direction: 'expense', amount: 850, schedule_unit: 'month', schedule_day_of_month: 1, first_payment_date: month.start });
  const shape = await shaped(STATEMENT, ['a1']);
  const card = async (more: JsonObject = {}): Promise<Parked> => {
    const parked = await v.sameCard(JSON.stringify(more), TOOL, { ...input, ...more }, (await reader(STATEMENT)).ctx);
    const { adjust_key } = await v.recorded(`${TOOL}: Knopf „Anpassen“`);
    assert.equal(parked.request.summary.adjust_key, adjust_key);
    return parked;
  };
  const adjusted = plain(await b.cancelled(await card(), 'adjust'));
  assert.deepEqual(adjusted.recognised_payments, [{ name: 'Miete Muster', amount: -850, payment_date: month.at(0, 3) }]);
  assert.deepEqual(plain(await b.cancelled(await card(), 'declined')).recognised_payments, []);

  // Zwischen Karte und Ja ändert sich etwas: nichts gebucht.
  const late = await card();
  await b.admin.many("INSERT INTO finance.transactions (account_id, amount, transaction_date, category) SELECT id, 5, $1::date, 'other' FROM finance.accounts WHERE name = 'Auszugskonto'", [month.at(0, 9)]);
  const stale = plain(await b.commit(late));
  assert.deepEqual([stale, await b.admin.many('SELECT id FROM finance.bank_statements')], [await returned(TOOL, 'Not booked', { 'Apply statement': { r: b.written(late.ctx.runId)[0]! } }), []]);
  assert.equal(stale.code, 'stale_preview');
  await b.admin.many('DELETE FROM finance.transactions WHERE amount = 5');

  const parked = await card({ collect_recurring: 'true' });
  // Die Angaben für die Rückgabe reisen in den Schreib-Werten mit; der Fingerabdruck bleibt derselbe.
  const again = await b.admin.fn('finance.fn_statement_prepare', parked.request.params);
  assert.equal(again.fingerprint, parked.request.params.fingerprint);
  const got = plain(await b.commit(parked));
  const [booked, staged] = b.written(parked.ctx.runId);
  assert.deepEqual(got, await returned(TOOL, 'Return with suggestions', { 'Prepare statement': { r: again }, 'Apply statement': { r: booked! }, 'Stage after check': { r: staged! }, ...await saidItems(TOOL, booked!) }));
  assert.deepEqual((got.unknown_direct_debits as JsonObject[]).map((d) => d.name), ['Kiosk Muster']);
  assert.deepEqual([got.open_difference, got.balance_after, await amounts('Auszugskonto'), (await b.admin.many('SELECT id FROM finance.bank_statements')).length], [0, 1109.9, [2000, -850, -40.1], 1]);
  assert.match(String(got.tell_user), /^\S+ Auszugskonto is entered up to /);

  const repeat = await reader(STATEMENT);
  const covered = plain(await b.result(TOOL, input, repeat.ctx));
  const { recurring, ...rest } = covered;
  const { recurring: _r, ...want } = await returned(TOOL, 'Return covered', { 'Prepare statement': { r: await b.admin.fn('finance.fn_statement_prepare', shape) }, 'Stage recurring': { r: {} } });
  assert.deepEqual(rest, want);
  assert.ok(['already_covered', 'already_imported'].includes(String(covered.code)) && Array.isArray((recurring as JsonObject).months_seen), JSON.stringify(covered));

  const undo = await v.sameCard('Auszug', 'void_bank_statement', { account_name: 'Auszugskonto' });
  assert.equal(undo.request.summary.title, 'finance.hitl.void_bank_statement');
  assert.equal((await b.commit(undo)).kind, 'statement');
  assert.deepEqual(await b.admin.many('SELECT id FROM finance.bank_statements'), []);
  const steps = JSON.stringify([await b.admin.many('SELECT content FROM agent.run_steps'), b.log]);
  assert.ok(!steps.includes(SECRET_PURPOSE) && !steps.includes('Kiosk'), 'keine Zeile des Auszugs');
});

// ---- Bank-Export --------------------------------------------------------------------------------------------------
const EXPORT = 'import_bank_export';
const HEAD = ['datetime', 'date', 'account_type', 'category', 'type', 'asset_class', 'name', 'symbol', 'shares', 'price', 'amount', 'fee', 'tax', 'currency', 'original_amount', 'original_currency', 'fx_rate', 'description', 'transaction_id',
  'counterparty_name', 'counterparty_iban', 'payment_reference', 'mcc_code'];
const SECRET_ROW = 'nur-in-der-datei';
let rowNo = 0;
const trade = (days: number, isin: string, shares: string, amount: string): string[] => [`${ago(days)}T10:00:00Z`, ago(days), 'DEFAULT', 'TRADING', 'BUY', 'FUND', `${isin} ETF`, isin, shares, '', amount, '', '', 'EUR', '', '', '', '', `${SECRET_ROW}-${++rowNo}`, '', '', '', ''];
// Eine Art, die der Leser nicht kennt: Sie kommt mit ihrem Namen beim Modell an.
const UNKNOWN = 'Verein nur im Export';
const unknown = (days: number): string[] => trade(days, '', '', '-5.00').map((c, i) => (HEAD[i] === 'type' ? 'NEUE_ART' : HEAD[i] === 'name' ? UNKNOWN : c));
const csv = (...rows: string[][]): FileReply => ({ ok: true, mime: 'text/csv', bytes: Buffer.from([HEAD, ...rows].map((r) => r.map((c) => `"${c}"`).join(',')).join('\n')) });

const holding = async (name: string, isin: string, symbol: string, shares: number) => saved('finance.fn_book_stock_buy', { price_currency_confirmed: true, depot_id: await accountId(`${name} Depot`), settlement_id: await accountId(name), isin, symbol,
  name: `${symbol} ETF`, shares, price_per_share: 25, order_fee: 0, transaction_date: ago(5), existing_position: true });
// Eine Übernahme von 5 Stück, deren zwei Käufe die Datei belegt (einer nach dem bestätigten Stand), eine, die sie nicht belegt, und ein neuer Kauf.
async function broker(name: string): Promise<{ file: FileReply; input: JsonObject; task: string }> {
  await saved('finance.fn_create_account', { name, account_type: 'cash', currency: 'EUR', bank: 'Trade Republic', opening_balance: 1000, opening_balance_date: ago(20) });
  await saved('finance.fn_create_account', { name: `${name} Depot`, account_type: 'stocks_depot', currency: 'EUR', settlement_id: await accountId(name) });
  await holding(name, 'IE00LOTSALT1', 'ALT', 5);
  await holding(name, 'IE00LOTSMIS1', 'MIS', 5);
  return { file: csv(trade(30, 'IE00LOTSALT1', '2.0', '-44.00'), trade(8, 'IE00LOTSALT1', '3.0', '-90.00'), trade(30, 'IE00LOTSMIS1', '4.0', '-40.00'), trade(2, 'IE00LOTSALT1', '1.0', '-32.00'), unknown(3)),
    input: { file_id: 'f1', account_name: name, closing_balance: '878', ...REPLY }, task: 'Das Konto steht bei 878 Euro' };
}
const bought = (name: string) => b.admin.many(`SELECT t.transaction_date::text AS day, t.amount::float8 AS amount, t.shares::float8 AS shares FROM finance.transactions t JOIN finance.depot_holdings h ON h.id = t.holding_id
  JOIN finance.accounts a ON a.id = h.account_id WHERE a.name = $1 AND h.symbol = 'ALT' AND t.category::text = 'buy' ORDER BY t.transaction_date, t.id`, [`${name} Depot`]);
const statements = async (name: string): Promise<number> => (await b.admin.many('SELECT s.id FROM finance.bank_statements s JOIN finance.accounts a ON a.id = s.account_id WHERE a.name = $1', [name])).length;
// Der Dienst ist dazwischen neu gestartet: Von der Karte bleibt nur, was gespeichert ist.
const restarted = async (p: Parked): Promise<Parked> => ({ request: JSON.parse(JSON.stringify(p.request)) as Parked['request'], ctx: { ...await b.context(OWNER, { task: p.ctx.task, files: { fetch: async () => assert.fail('liest die Datei noch einmal') } }), runId: p.ctx.runId } });
const sameSummary = (parked: Parked, want: unknown) => assert.deepEqual(plain(renderCard(parked.request.summary, 'finance')), plain(renderCard(want as Parked['request']['summary'], 'finance')));

test('import_bank_export: erst die einzelnen Käufe, dann der Abgleich, im selben Aufruf; jeder Ausgang der ersten Karte, auch nach einem Neustart', async () => {
  const takeover = [{ day: ago(5), amount: -125, shares: 5 }];
  const purchases = [{ day: ago(30), amount: -44, shares: 2 }, { day: ago(8), amount: -90, shares: 3 }];
  const fresh = [{ day: ago(2), amount: -32, shares: 1 }];
  for (const [n, first, second] of [[1, 'approved', 'approved'], [2, 'declined', 'approved'], [3, 'approved', 'declined'], [4, 'approved', 'none'], [5, 'expired', 'approved']] as const) {
    const name = `Broker ${n}`;
    const { file, input, task } = await broker(name);
    const lots = await b.card(EXPORT, input, await b.context(OWNER, { task, files: { fetch: async () => file } }));
    const read = { 'Read table': { rows: (lots.request.params.table as { rows: string[][] }).rows } };
    const { r: preview } = (await b.admin.one<{ r: JsonObject }>("SELECT core.fn_dry_run('finance.fn_replace_takeover_with_lots(jsonb)'::regprocedure, $1::jsonb) AS r", [JSON.stringify({ account_name: name, table: read['Read table'] })]))!;
    sameSummary(lots, await v.recorded(`${name}: Karte der einzelnen Käufe`));
    if (second === 'none') await b.admin.many("UPDATE finance.depot_holdings SET name = 'Anders' WHERE symbol = 'ALT' AND account_id = $1", [await accountId(`${name} Depot`)]);   // zwischen Karte und Ja
    const next = await b.decide(await restarted(lots), first);
    if (second === 'none') {
      const refused = resultOf(next);
      assert.deepEqual([refused, await statements(name)], [await returned(EXPORT, 'Lots not replaced', { 'Replace lots': { r: b.written(lots.ctx.runId)[0]! } }), 0]);
      assert.equal(refused.ok, false);
      continue;
    }
    const check = cardOf(next);
    const saved1 = first === 'approved' ? b.written(lots.ctx.runId)[0]! : null;
    const items: Items = { 'Replace lots': saved1 && { r: saved1 }, 'Preview lots': { r: preview }, 'Prepare statement': { r: await b.admin.fn('finance.fn_statement_prepare', check.request.params) } };
    sameSummary(check, await v.recorded(`${name}: Karte des Abgleichs`));
    const { ok, ...got } = resultOf(await b.decide(await restarted(check), second));
    if (second === 'approved') {
      const booked = b.written(lots.ctx.runId).at(-1)!;
      assert.deepEqual({ ok, ...got }, await returned(EXPORT, 'Return', { ...items, 'Apply statement': { r: booked }, ...await saidItems(EXPORT, booked) }));
      assert.equal(got.final_reply, null, 'Unbekannte Zeilen der Datei nennt der Satz nicht');
      assert.deepEqual([got.balance_after, (got.positions_replaced_by_purchases as unknown[]).length, (got.positions_not_matching_export as unknown[]).length, (got.unknown_export_rows as JsonObject[]).map((r) => r.name)], [878, saved1 ? 1 : 0, 1, [UNKNOWN]]);
    } else {
      const { already_saved, positions_replaced_by_purchases, purchases_cash_effect } = await returned(EXPORT, 'Statement not ready', items);
      assert.deepEqual([ok, got.already_saved, got.positions_replaced_by_purchases, got.purchases_cash_effect], [false, already_saved, positions_replaced_by_purchases, purchases_cash_effect]);
      assert.match(String(already_saved), /^The single purchases/);
      assert.match(String(got.message), /the monthly check from the bank export \(no statement was booked\)/);
    }
    // Kein Kauf und kein Auszug doppelt, auch wenn dieselbe Datei noch einmal kommt.
    const state = async () => [await bought(name), await statements(name)];
    const want = [[...(saved1 ? purchases : takeover), ...(second === 'approved' ? fresh : [])].sort((x, y) => x.day.localeCompare(y.day)), second === 'approved' ? 1 : 0];
    assert.deepEqual(await state(), want, name);
    if (first === 'approved' && second === 'approved') {
      const again = plain(await b.result(EXPORT, input, await b.context(OWNER, { task, files: { fetch: async () => file } })));
      assert.deepEqual([again.ok, again.code, again.already_saved, await state()], [false, 'already_covered', '', want]);
    }
  }
  const steps = JSON.stringify([await b.admin.many('SELECT content FROM agent.run_steps'), b.log]);
  assert.ok(!steps.includes(SECRET_ROW) && !steps.includes(UNKNOWN), 'keine Zeile der Datei');
});

test('import_bank_export: Lehnt der Probelauf der zweiten Karte ab, erfährt das Modell trotzdem von den schon gespeicherten Käufen', async () => {
  const { file, input, task } = await broker('Broker 7');
  const lots = await b.card(EXPORT, input, await b.context(OWNER, { task, files: { fetch: async () => file } }));
  // Eine Buchung mitten im Abgleich scheitert so, wie es die inneren Funktionen melden.
  await b.admin.many(`CREATE FUNCTION finance.test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'booking refused' USING ERRCODE = 'FN001'; END $$`);
  await b.admin.many('CREATE TRIGGER test_refuse BEFORE INSERT ON finance.transactions FOR EACH ROW WHEN (NEW.amount = -32) EXECUTE FUNCTION finance.test_refuse()');
  try {
    const got = resultOf(await b.decide(lots, 'approved'));
    const want = await returned(EXPORT, 'Not booked', { 'Replace lots': { r: b.written(lots.ctx.runId)[0]! }, 'Apply statement': { r: { ok: false, code: 'booking_failed', reason: 'booking refused' } } });
    assert.deepEqual(got, { ...want, card_sent: false, candidates: [] });
    assert.deepEqual([want.purchases_cash_effect, (want.positions_replaced_by_purchases as unknown[]).length, String(want.already_saved).startsWith('The single purchases'), await statements('Broker 7')], [-90, 1, true, 0]);
  } finally { await b.admin.many('DROP FUNCTION finance.test_refuse() CASCADE'); }
});

test('import_bank_export: Rückfrage und Ersteinrichtung enden ohne Karte wie im gebauten Ablauf', async () => {
  const { file, input } = await broker('Broker 6');
  const read = { 'Read table': { rows: file.ok ? file.bytes.toString().split('\n').map((l) => l.slice(1, -1).split('","')) : [] } };
  const ctx = await b.context(OWNER, { task: 'Hier der Export', files: { fetch: async () => file } });
  const asks = plain(await b.result(EXPORT, input, ctx));
  const prep = await b.admin.fn('finance.fn_statement_prepare', { source: 'file', account_name: 'Broker 6', closing_balance: '878', table: read['Read table'], user_message: 'Hier der Export' });
  assert.deepEqual(asks, await returned(EXPORT, 'Statement not ready', { 'Prepare statement': { r: prep }, 'Replace lots': null }));
  assert.equal(asks.code, 'closing_balance_required');

  const n26: FileReply = { ok: true, mime: 'text/csv', bytes: Buffer.from(`"Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"\n${ago(9)},${ago(9)},"Musterfirma",,"Credit Transfer","x","Hauptkonto",100.00,"","",""\n`) };
  const setup = plain(await b.result(EXPORT, { file_id: 'f2', ...REPLY }, await b.context(PARTNER, { files: { fetch: async () => n26 } })));
  const { rows } = { rows: (n26.ok ? n26.bytes.toString().trim().split('\n') : []).map((l) => l.replaceAll('"', '').split(',')) };
  const begun = await b.admin.fn('finance.fn_setup_begin', { chat_id: String(PARTNER), file_id: 'f2', table: { rows } });
  assert.deepEqual(setup, await returned(EXPORT, 'Setup step', { 'Setup begin': { r: begun } }));
  assert.equal(setup.setup, true);
});

// Je Datei eine kurze Karte und eine fertige Antwort: was von heute noch fehlt, was unterwegs ist, was niemand erklären kann.
const N26_HEAD = ['Booking Date', 'Value Date', 'Partner Name', 'Partner Iban', 'Type', 'Payment Reference', 'Account Name', 'Amount (EUR)', 'Original Amount', 'Original Currency', 'Exchange Rate'];
const n26 = (days: number, amount: string): string[] => [ago(days), ago(days), 'Kiosk Muster', '', 'Presentment', '', 'Hauptkonto', amount, '', '', ''];
// Vor dem bestätigten Stand: wird nicht gebucht und zeigt, dass der Datei vorn nichts fehlt.
const EARLIER = n26(25, '-1.00');
const keyOf = (l: CardLine): string => (l.kind === 'note' ? String(l.value) : l.label ?? '').split('.')[2] ?? '';

test('import_bank_export: kurze Karte wie in n8n, höchstens eine Frage darauf; die Antwort nennt Fehlendes von heute und den ungeklärten Teil', async () => {
  const cases: { name: string; rows: string[][]; app: string; shows: string; hides: string[]; open: number; way: number; booked: number; says: RegExp }[] = [
    { name: 'N26 heute', rows: [n26(9, '-30.00'), n26(0, '-10.00')], app: '960', shows: 'statement_after_period', hides: ['statement_open'], open: 0, way: 0, booked: -30, says: /is up to date, only the bookings of today \(-€10\.00\) are still missing/ },
    { name: 'N26 mehr', rows: [EARLIER, n26(9, '-30.00')], app: '985', shows: 'statement_open_part', hides: ['statement_after_period'], open: 15, way: 0, booked: -15, says: /€15\.00 more/ },
    { name: 'N26 unterwegs', rows: [EARLIER, n26(9, '-30.00')], app: '950', shows: 'statement_on_the_way', hides: ['statement_after_period', 'statement_open'], open: 0, way: -20, booked: -50, says: /is up to date\.$/ },
    { name: 'N26 weniger', rows: [EARLIER, n26(9, '-30.00')], app: '900', shows: 'statement_open_part', hides: ['statement_on_the_way'], open: -70, way: 0, booked: -100, says: /€70\.00 less/ },
    { name: 'N26 zu spät', rows: [n26(9, '-30.00')], app: '985', shows: 'statement_export_starts_late', hides: ['statement_open', 'statement_open_part'], open: 15, way: 0, booked: -15, says: /€15\.00 more/ },
  ];
  for (const c of cases) {
    await saved('finance.fn_create_account', { name: c.name, account_type: 'cash', currency: 'EUR', bank: 'N26', opening_balance: 1000, opening_balance_date: ago(20) });
    const rows = [N26_HEAD, ...c.rows];
    const file: FileReply = { ok: true, mime: 'text/csv', bytes: Buffer.from(rows.map((r) => r.map((x) => `"${x}"`).join(',')).join('\n')) };
    const input = { file_id: 'f3', account_name: c.name, closing_balance: c.app, ...REPLY };
    const parked = await b.sameCard(EXPORT, input, await b.context(OWNER, { task: `Die App zeigt ${c.app} Euro`, files: { fetch: async () => file } }));
    await noCardYet(parked.ctx);
    const { summary, params } = parked.request;
    assert.ok(!('user_also_asked' in params) && !('user_language' in params), 'nicht in der Buchung');
    const front = summary.lines.filter((l) => !('detail' in l)).map(keyOf);
    assert.equal(front[0], 'statement_new_balance', c.name);
    assert.ok(front.includes(c.shows) && !c.hides.some((h) => front.includes(h)) && front.length < summary.lines.length, `${c.name}: ${front.join(', ')}`);
    for (const lang of ['de', 'en', 'ko']) {
      const text = renderCard(summary, 'finance', lang).parts.join('\n');
      assert.equal(text.split('?').length - 1, 1, `${c.name} (${lang}): ${text}`);
    }
    const prep = await b.admin.fn('finance.fn_statement_prepare', params);
    const got = plain(await b.commit(parked));
    const applied = b.written(parked.ctx.runId)[0]!;
    assert.deepEqual(got, await returned(EXPORT, 'Return', { 'Replace lots': null, 'Preview lots': { r: {} }, 'Prepare statement': { r: prep }, 'Apply statement': { r: applied }, ...await saidItems(EXPORT, applied) }), c.name);
    assert.equal(got.final_reply, got.tell_user, c.name);
    assert.deepEqual([got.open_difference, got.on_the_way, await amounts(c.name), got.balance_after], [c.open, c.way, [1000, c.booked], 1000 + c.booked], c.name);
    assert.match(String(got.tell_user), c.says);
  }
});

test('reconcile_bank_statement: scheitert nach der Buchung die Suche nach Daueraufträgen, kommt der fertige Satz trotzdem an', async () => {
  const own = { ...STATEMENT, account_number: 'DE67000000000000000024' };
  await saved('finance.fn_create_account', { name: 'Ohne Vorschläge', account_type: 'cash', currency: 'EUR', account_number: own.account_number, opening_balance: 2000, opening_balance_date: month.at(0, 0) });
  const parked = await b.card(TOOL, { file_id: 'a1', doc_hint: 'Auszug', ...REPLY, collect_recurring: 'true' }, (await reader(own)).ctx);
  await b.admin.many('ALTER FUNCTION finance.fn_import_stage_recurring(jsonb) RENAME TO fn_import_stage_recurring_away');
  try {
    const got = plain(await b.commit(parked));
    assert.deepEqual([got.ok, got.recurring], [true, {}]);
    assert.match(String(got.tell_user), /Ohne Vorschläge/);
    assert.ok('question_open' in got, JSON.stringify(Object.keys(got)));
  } finally { await b.admin.many('ALTER FUNCTION finance.fn_import_stage_recurring_away(jsonb) RENAME TO fn_import_stage_recurring'); }
});

test('Nach dem Buchen fragt die Datenbank nach der Kreditkartenabrechnung, bei Auszug und Export; scheitert das, kommt der fertige Satz trotzdem an', async () => {
  await b.admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('card_bill', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING");
  const BILL = 'Kreditkartenabrechnung';
  const asked = async () => (await b.admin.many<{ asked: string }>("SELECT a.name || ': ' || (c.payload->>'ask') AS asked FROM agent.chat_prompts c JOIN finance.accounts a ON a.id = (c.payload->>'account_id')::int WHERE c.kind = 'card_bill' ORDER BY c.id")).map((r) => r.asked);
  const pdf = async (name: string, iban: string): Promise<Parked> => {
    await saved('finance.fn_create_account', { name, account_type: 'cash', currency: 'EUR', account_number: iban, opening_balance: 2000, opening_balance_date: month.at(0, 0) });
    return b.card(TOOL, { file_id: 'a1', doc_hint: 'Auszug', ...REPLY }, (await reader({ ...STATEMENT, account_number: iban, closing_balance: 1587.2, lines: [line(18, -412.8, 'Musterbank', { purpose: BILL })] })).ctx);
  };
  const first = await pdf('Kartenkonto A', 'DE54000000000000000064');
  assert.deepEqual(await asked(), [], 'nicht schon vor dem Ja');
  assert.equal(plain(await b.commit(first)).ok, true);
  assert.deepEqual(await asked(), ['Kartenkonto A: bill']);

  await saved('finance.fn_create_account', { name: 'Kartenkonto B', account_type: 'cash', currency: 'EUR', bank: 'N26', opening_balance: 1000, opening_balance_date: ago(20) });
  const rows = [N26_HEAD, n26(9, '-412.80').map((c, i) => (N26_HEAD[i] === 'Payment Reference' ? BILL : c === 'Presentment' ? 'Direct Debit' : c))];
  const file: FileReply = { ok: true, mime: 'text/csv', bytes: Buffer.from(rows.map((r) => r.map((x) => `"${x}"`).join(',')).join('\n')) };
  await b.commit(await b.card(EXPORT, { file_id: 'f4', account_name: 'Kartenkonto B', closing_balance: '587.20', ...REPLY }, await b.context(OWNER, { task: 'Die App zeigt 587.20 Euro', files: { fetch: async () => file } })));
  assert.deepEqual(await asked(), ['Kartenkonto A: bill', 'Kartenkonto B: bill']);

  const broken = await pdf('Kartenkonto C', 'DE27000000000000000065');
  await b.admin.many('ALTER FUNCTION finance.fn_queue_card_bill(jsonb) RENAME TO fn_queue_card_bill_away');
  try {
    assert.match(String(plain(await b.commit(broken)).tell_user), /Kartenkonto C/);
  } finally { await b.admin.many('ALTER FUNCTION finance.fn_queue_card_bill_away(jsonb) RENAME TO fn_queue_card_bill'); }
});
