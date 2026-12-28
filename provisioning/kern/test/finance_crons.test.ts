// Erinnerungen der Finanzen und ihr Teil der Morgen-Nachricht, das Nachholen der Kurse und der Bank-Zettel im Chat. Maßstab der Texte sind die Knoten der gebauten
// Abläufe, die Ausgangslagen kommen aus tests/agent/finance/cron_text_cases.json. Yahoo und der Kurs-Dienst sind Attrappen.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { HttpClient, Json, JsonObject, TelegramOut } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { mocks, OWNER, PARTNER, REPO, runSql, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import { builtNodes, evaluate, nodeOf, toolBench } from './tool_bench.ts';
import type { Items, ToolBench } from './tool_bench.ts';

// ---- Gegenstellen -------------------------------------------------------------------------------------------------
let urls: string[] = [];
let quotes: string[] = [];
let listings: Record<string, JsonObject> = {};
let feed: JsonObject | null = null;
const http: HttpClient = { async request({ url: address }) {
  urls.push(address);
  const url = new URL(address);
  const reply = url.host !== 'query1.finance.yahoo.com' ? feed
    : url.pathname === '/v1/finance/search' ? { quotes: quotes.map((symbol) => ({ symbol })) }
    : { chart: { result: [listings[decodeURIComponent(url.pathname.split('/').at(-1)!)]].flatMap((meta) => (meta ? [{ meta }] : [])) } };
  if (!reply) throw new KernError('http', 'http_timeout');
  return { status: 200, contentType: 'application/json', body: Buffer.alloc(0), json: <T>() => reply as T };
} };

// ---- Aufbau -------------------------------------------------------------------------------------------------------
let b: ToolBench;
let m: Mocks;
let c: CronBench;
before(async () => {
  b = await toolBench('finance', 'finance', { http });
  m = await mocks();
  c = cronBench(b, m, { http });
  // Diese Registrier-Zeilen füllt sonst der Installer aus dem Manifest.
  for (const sql of [
    `INSERT INTO core.cron_labels (cron_key, package, scope) SELECT k, 'finance', 'household' FROM jsonb_array_elements_text($1::jsonb->'cron_labels'->'list') k
     UNION ALL SELECT k, 'finance', 'person' FROM jsonb_object_keys($1::jsonb->'cron_labels'->'person') k`,
    "INSERT INTO core.callback_handlers (prefix, handler_fn, package) SELECT k, v->>'handler_fn', 'finance' FROM jsonb_each($1::jsonb->'callback_handlers') e(k, v) WHERE k <> '_comment'",
    "INSERT INTO core.prompt_kinds (kind, answer_fn, on_reply, package) SELECT k, v->>'answer_fn', v->>'on_reply', 'finance' FROM jsonb_each($1::jsonb->'prompt_kinds') e(k, v) WHERE k <> '_comment'",
  ]) await b.admin.many(sql, [readFileSync(join(REPO, 'packages/finance/manifest.json'), 'utf8')]);
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('Lindenbank Giro', 'cash', 'EUR', 'active', 'Lindenbank'), ('Testbroker Cash Girokonto', 'cash', 'EUR', 'active', NULL)");
});
after(async () => { await m?.stop(); await b?.drop(); });
beforeEach(async () => {
  [urls, quotes, listings, feed] = [[], [], {}, null];
  await c.reset();
});

const many = (sql: string, values: Json[] = []) => b.admin.many<JsonObject>(sql, values);
interface Case { id: string; seed_sql: string[]; reset_sql: string[]; expect_sql?: { sql: string; expect: string }[] }
const CASES = new Map((JSON.parse(readFileSync(join(REPO, 'tests/agent/finance/cron_text_cases.json'), 'utf8')) as Case[]).map((one) => [one.id, one]));
// Ausgangslage eines Falls; danach ist sie wieder weg. lena heißt in der Familie der Werkbank anders.
async function inCase(id: string, work: () => Promise<void>, keepSwitches = false): Promise<void> {
  const one = CASES.get(id) ?? assert.fail(id);
  const own = (sql: string): string => sql.replaceAll("'lena'", "'kern_lena'").replaceAll('__OWNER_UID__', String(OWNER));
  for (const sql of [...one.reset_sql, ...one.seed_sql]) await runSql(b.db, own(sql));
  if (!keepSwitches) await many("UPDATE core.config SET value = 'true' WHERE package = 'finance' AND category = 'cron_enable'");
  try {
    await work();
    for (const { sql, expect } of one.expect_sql ?? []) {
      const got = Object.values((await many(own(sql)))[0]!)[0];
      // psql schreibt Wahrheitswerte als t und f.
      assert.equal(typeof got === 'boolean' ? String(got)[0] : got, expect, `${id}: ${sql}`);
    }
  } finally { for (const sql of one.reset_sql) await runSql(b.db, own(sql)); }
}
const query = async (workflow: string, name: string, $json: JsonObject = {}): Promise<JsonObject[]> => {
  const { query: sql, options } = nodeOf(builtNodes('finance', workflow), name).parameters;
  return many(sql!.replace(/^=/, ''), options?.queryReplacement ? [evaluate(options.queryReplacement, {}, { $json }) as Json] : []);
};
const forgetClaims = async () => { for (const sql of ['DELETE FROM core.notification_state', 'DELETE FROM core.proactive_budget', 'UPDATE finance.bank_todos SET first_sent_at = NULL']) await many(sql); };
async function shippedReminders(cron: string) {
  const workflow = `cron_${cron}`;
  await forgetClaims();
  const nodes = builtNodes('finance', workflow);
  const rows: JsonObject[] = [];
  for (const one of runCode(nodes, 'Split messages', await query(workflow, 'Claim due'))) rows.push(...await query(workflow, 'Load texts', one));
  await forgetClaims();
  return rows.length ? runCode(nodes, 'Build message', rows).map((row) => shippedSend('finance', workflow, 'Send owner', {}, row)) : [];
}
const failOnce = () => m.tgSwitch('fail', { method: 'sendMessage', times: 1 });

// ---- Einspruchsfrist ----------------------------------------------------------------------------------------------
test('Einspruchsfrist wie in n8n in der Sprache des Owners mit Abschalt-Knopf; danach still', async () => {
  await inCase('ctf_tax_objection', async () => {
    for (const lang of ['ko', 'de']) {
      await c.setLang(0, lang);
      const want = await shippedReminders('remind_tax_objection');
      const { sent, code } = await c.run('finance.remind_tax_objection');
      assert.deepEqual([sent, code, want.length], [want, undefined, 1], lang);
      assert.deepEqual(sent[0]!.buttons.flat().at(-1), [text('core.reminders.btn_off', lang), 'cron_off:remind_tax_objection']);
    }
    assert.deepEqual((await c.run('finance.remind_tax_objection')).sent, [], 'zweiter Lauf');
  });
});

test('Einspruchsfrist: Scheitert das Senden, ist der Merker frei, und der Lauf endet als Fehler; gesendet steht die Nachricht in beiden Gedächtnissen', async () => {
  await inCase('ctf_tax_objection_fail', async () => {
    await failOnce();
    const { sent, code } = await c.run('finance.remind_tax_objection');
    assert.equal(code, 'tax_objection_unsent');
    assert.ok(sent[0]!.text.startsWith(text('finance.dialog.tax_objection_title').split('{')[0]!));
  });
  await inCase('ctf_tax_objection', async () => {
    // Die Tabelle legt sonst der erste Lauf des Agenten an.
    for (const agent of ['finance', 'orchestrator']) await many(`CREATE TABLE IF NOT EXISTS agent.${agent}_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)`);
    assert.equal((await c.run('finance.remind_tax_objection')).code, undefined);
    for (const agent of ['finance', 'orchestrator']) {
      assert.ok((await many(`SELECT 1 AS x FROM agent.${agent}_chat_memory WHERE session_id = $1 AND message::text LIKE '%tax_objection_title%'`, [String(OWNER)])).length > 0, agent);
    }
  });
});

// ---- Morgen-Nachricht ---------------------------------------------------------------------------------------------
test('Morgen-Nachricht mit Sachen der Finanzen wie in n8n: Bild, sonst Text; Merker und Gedächtnis wie im Fall; danach still', async (t) => {
  const painter = await startRecorder();
  t.after(() => painter.stop());
  const [drawn, plain] = [cronBench(b, m, { painter }), cronBench(b, m)];
  for (const agent of ['finance_advisor', 'orchestrator']) await many(`CREATE TABLE IF NOT EXISTS agent.${agent}_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)`);
  await c.setLang(1, 'en');
  for (const [id, bench, lang, method] of [['ctf03', plain, 'ko', 'sendMessage'], ['ctf04', plain, 'de', 'sendMessage'], ['ctf08', plain, 'ko', 'sendMessage'], ['ctf_bank_todo', plain, 'ko', 'sendMessage'],
    ['ctf_docs_one', drawn, 'ko', 'sendPhoto'], ['ctf_docs_pensions', drawn, 'ko', 'sendPhoto'], ['ctf12', drawn, 'ko', 'sendPhoto'], ['ctf_morning_two', drawn, 'ko', 'sendMessage']] as const) {
    await inCase(id, async () => {
      await c.setLang(0, lang);
      const want = await bench.shippedMorning();
      const { sent, code, painted } = await bench.run('core.morning');
      // Die Nummer der Frage zählt nach dem Rückweg des Vergleichs weiter.
      for (const one of [...want, ...sent]) one.buttons = one.buttons.map((row) => row.map(([label, data]) => [label!, data!.replace(/^(open:m:price_up:)\d+$/, '$1n')]));
      assert.deepEqual([sent, code, sent.map((s) => [s.method, Number(s.chat)])], [want, undefined, [[method, id === 'ctf08' ? PARTNER : OWNER]]], id);
      assert.equal(painted.length, method === 'sendPhoto' ? 1 : 0, id);
      assert.deepEqual((await bench.run('core.morning')).sent, [], `${id}: zweiter Lauf`);
    }, true);
  }
});

test('Morgen-Nachricht: Foto ohne Antwort wird zum Text; lehnt Telegram ab, gilt nur der Tag als versucht', async (t) => {
  const painter = await startRecorder();
  t.after(() => painter.stop());
  const bench = cronBench(b, m, { painter });
  await inCase('ctf_docs_unclear', async () => {
    await m.tgSwitch('fail', { method: 'sendPhoto', code: 504 });
    try { assert.deepEqual((await bench.run('core.morning')).sent.map((s) => s.method), ['sendPhoto', 'sendPhoto', 'sendMessage']); } finally { await m.tgSwitch('fail', { method: 'sendPhoto', off: 1 }); }
  }, true);
  await inCase('ctf_morning_rejected', async () => {
    await failOnce();
    const { sent, code } = await bench.run('core.morning');
    assert.deepEqual([sent.length, code], [1, undefined]);
  }, true);
});

test('Preis gestiegen als einzige Sache am Morgen: die Frage selbst als Bild, ohne Maler als Text', async (t) => {
  const painter = await startRecorder();
  t.after(() => painter.stop());
  for (const [id, bench, method] of [['ctf_price_up', cronBench(b, m, { painter }), 'sendPhoto'], ['ctf_price_up_text', cronBench(b, m), 'sendMessage']] as const) {
    await inCase(id, async () => {
      const { sent, code } = await bench.run('core.morning');
      assert.deepEqual([code, sent.map((s) => [s.method, Number(s.chat)])], [undefined, [[method, OWNER]]], id);
      const labels = sent[0]!.buttons.flat().map(([label]) => label);
      for (const key of ['btn_take', 'btn_wrong']) assert.ok(labels.includes(text(`finance.price_up.${key}`)), `${id}: ${key}`);
      assert.deepEqual((await bench.run('core.morning')).sent, [], `${id}: höchstens eine am Tag`);
    }, true);
    await many("DELETE FROM agent.chat_prompts WHERE kind = 'price_up'");
  }
});

// ---- Konto wird knapp ---------------------------------------------------------------------------------------------
test('Konto wird knapp: offene Frage als Bild an den Owner, jede Lage einmal', async (t) => {
  const painter = await startRecorder();
  t.after(() => painter.stop());
  const bench = cronBench(b, m, { painter });
  await inCase('ctf_account_short', async () => {
    const { sent, code } = await bench.run('finance.remind_account_short');
    assert.deepEqual([code, sent.map((s) => [s.method, Number(s.chat)])], [undefined, [['sendPhoto', OWNER]]]);
    const labels = sent[0]!.buttons.flat().map(([label]) => label);
    for (const key of ['btn_what', 'btn_everyday_add']) assert.ok(labels.includes(text(`finance.account_short.${key}`)), key);
    assert.deepEqual((await bench.run('finance.remind_account_short')).sent, [], 'dieselbe Lage nur einmal');
  });
  await many("DELETE FROM agent.chat_prompts WHERE kind = 'account_short'");
});

// ---- Zinsen -------------------------------------------------------------------------------------------------------
const tapOn = (data: string) => b.admin.fn<JsonObject>('core.fn_dispatch_callback', { data, chat_id: String(OWNER), chat_type: 'private' });

test('Zinsen: tägliche bucht der Lauf still, für das andere Konto kommt die Frage wie in n8n (ctf02); der Knopf bucht genau den gezeigten Betrag', async () => {
  for (const [name, days, unit, auto] of [['Kern Tagesgeld', 40, 'month', false], ['Kern Täglich', 3, 'day', true]] as const) {
    await many(`WITH a AS (INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ($1, 'cash', 'EUR', 'active') RETURNING id),
        t AS (INSERT INTO finance.transactions (account_id, amount, transaction_date, category) SELECT id, 12000, current_date - 100, 'other' FROM a)
      INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, day_count_convention, valid_from, auto_post)
      SELECT id, 2.4, 1, $2, '30E/360', current_date - $3::int, $4 FROM a`, [name, unit, days, auto]);
  }
  const booked = (name: string) => many("SELECT t.amount::text FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id WHERE a.name = $1 AND t.category = 'interest'", [name]);
  const workflow = 'cron_remind_interest';
  const [ask] = (await query(workflow, 'Get open interest')).filter((row) => !row.auto_post);
  const items: Items = { 'Load texts': (await query(workflow, 'Load texts'))[0]!, 'Loop Over Items': ask! };
  const node = nodeOf(builtNodes('finance', workflow), 'Ask interest booked').parameters as unknown as { message: string; approvalOptions: { values: { approveLabel: string; disapproveLabel: string } } };
  const said = (value: string) => String(evaluate(value, items)).replace(/\\([_*`[])/g, '$1');

  await failOnce();
  const failed = await c.run('finance.remind_interest');
  assert.deepEqual([failed.sent.length, failed.code], [2, 'tg_400'], 'die Frage und der Alarm');
  const quiet = (await booked('Kern Täglich')).length;
  assert.ok(quiet > 0, 'die Buchungen des anderen Kontos laufen trotzdem');

  const { sent, code } = await c.run('finance.remind_interest');
  const { account_id, period_end, value_date, amount } = ask!;
  const book = `int:book:${account_id}:${period_end}:${value_date}:${amount}`;
  assert.deepEqual([code, sent], [undefined, [{ method: 'sendMessage', chat: String(OWNER), text: said(node.message),
    buttons: [[[said(node.approvalOptions.values.approveLabel), book], [said(node.approvalOptions.values.disapproveLabel), `int:other:${account_id}:${period_end}`]]] }]]);
  assert.equal((await booked('Kern Täglich')).length, quiet, 'jede Periode einmal');

  const other = await tapOn(sent[0]!.buttons[0]![1]![1]!);
  assert.equal((other.reply as JsonObject).text, text('finance.dialog.interest_defer').replace('{account}', String(ask!.account_label)));
  assert.equal((await tapOn(book)).ok, true);
  assert.deepEqual(await booked('Kern Tagesgeld'), [{ amount: Number(amount).toFixed(2) }]);
  assert.deepEqual((await c.run('finance.remind_interest')).sent, [], 'gebucht, keine Frage mehr');
});

// ---- Papiere ohne Kurs --------------------------------------------------------------------------------------------
const GAPS = 'cron_remind_missing_prices';
const ISIN = 'IE00TEST0009';
async function holding(o: { isin?: string | null; feed?: string; currency?: string; price?: number; source?: string; age?: number } = {}): Promise<number> {
  const { isin = ISIN, feed: provider = null, currency = 'EUR', price, source = 'yahoo', age = 40 } = o;
  await many('DELETE FROM finance.depot_holdings');
  await many('DELETE FROM finance.market_prices');
  await many("INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) SELECT 'Kern Depot', 'stocks_depot', 'EUR', 'active', id FROM finance.accounts WHERE name = 'Lindenbank Giro' AND NOT EXISTS (SELECT 1 FROM finance.accounts WHERE name = 'Kern Depot')");
  if (price) await many("INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('KERNX', $1, 'EUR', current_date - $2::int, $3)", [price, age, source]);
  return Number((await many(`INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency, provider_symbol)
    SELECT id, $1, 'KERNX', 'Fonds X', 2, 50, $2, $3 FROM finance.accounts WHERE name = 'Kern Depot' RETURNING id`, [isin, currency, provider]))[0]!.id);
}
const at = (regularMarketPrice: number, currency = 'EUR', more: JsonObject = {}): JsonObject => ({ regularMarketPrice, currency, exchangeName: 'GER', longName: 'Fonds X Aktie', ...more });
const search = (final: string) => m.scenarios([{ match: 'Yahoo Finance ticker symbols with exchange suffix', final }]);
const paths = () => urls.map((u) => decodeURIComponent(new URL(u).pathname.split('/').at(-1)!));

// Text des gebauten Ablaufs für eine Lücke; y und web = Antworten der Yahoo-Suche davor und nach der Web-Suche.
async function shippedGap(node: string, y: JsonObject = {}): Promise<JsonObject> {
  const nodes = builtNodes('finance', GAPS);
  const found = (await query(GAPS, 'Find gaps'))[0]!;
  await forgetClaims();
  const plan = runCode(nodes, 'Plan items', [found], { 'Find gaps': found });
  return runCode(nodes, node, [y], { 'Find gaps': found, 'Loop Over Items': plan[0]!, 'Plan items': plan })[0]!;
}
const resolved = (provider_symbol: string, market_price: number, adoptable: boolean, currency = 'EUR'): JsonObject => ({ provider_symbol, market_price, currency, adoptable, name: 'Fonds X Aktie', exchange: 'GER' });

test('Kurs fehlt: gefundene Notierung mit zwei Knöpfen, Text wie in n8n; „später“ und „übernehmen“ wirken, ein zweiter Tipp überschreibt nichts', async () => {
  const id = await holding({ price: 50, feed: 'ALT.DE' });
  [quotes, listings] = [['ALT.DE', 'NEU.DE'], { 'NEU.DE': at(52) }];
  const want = await shippedGap('Pick candidate', resolved('NEU.DE', 52, true));
  assert.equal(want.accept, true);
  const { sent, code, prompts } = await c.run('finance.remind_missing_prices');
  const button = (key: string): string => text(`finance.dialog.price_gap_btn_${key}`);
  assert.deepEqual([code, prompts, sent], [undefined, [], [{ method: 'sendMessage', chat: String(OWNER), text: want.text_card,
    buttons: [[[button('apply'), `pgap:a:${id}:NEU.DE:EUR:ALT.DE`], [button('later'), `pgap:l:${id}`]]] }]]);
  assert.deepEqual(await c.latches('finance:prices'), [String(id), 'card_today'].sort());
  assert.deepEqual((await c.run('finance.remind_missing_prices')).sent, [], 'sieben Tage still');

  const [apply, later] = sent[0]!.buttons[0]!.map(([, data]) => data!);
  const line = async (data: string) => ((await tapOn(data)).edit as JsonObject).append;
  const says = (key: string) => text(`finance.dialog.price_gap_${key}`).replace('{name}', 'Fonds X').replace('{symbol}', 'NEU.DE');
  assert.equal(await line(later!), says('later'));
  assert.equal(await line(apply!), says('applied_noprice'));
  assert.deepEqual(await many('SELECT provider_symbol, quote_currency FROM finance.depot_holdings WHERE id = $1', [id]), [{ provider_symbol: 'NEU.DE', quote_currency: 'EUR' }]);
  assert.equal(await line(apply!), says('already'));
});

test('Kurs fehlt: ein Symbol, das nicht in den Knopf passt, kommt ohne den Übernehmen-Knopf', async () => {
  const [long, old] = ['LANGESSYMBOLNEUES123456789.DE', 'LANGESSYMBOLALTES123456789.DE'];
  await holding({ price: 50, feed: old });
  [quotes, listings] = [[long], { [long]: at(52) }];
  const { sent } = await c.run('finance.remind_missing_prices');
  assert.ok(sent[0]!.text.includes(long));
  assert.deepEqual(sent[0]!.buttons.flat().map(([label]) => label), [text('finance.dialog.price_gap_btn_later')]);
});

test('Kurs fehlt: ohne annehmbaren Treffer hilft einmal die Web-Suche, höchstens drei Ticker aus der Antwort; sonst bleibt der Hinweis', async () => {
  // Ticker im Antwort-Teil zählen, der heutige und solche in Adressen nicht.
  const answer = 'Listed as ALT.DE, WEB.DE and WEB.F; see https://example.com/FALSCH.DE and www.example.org/AUCH.DE, also WEB.DE, WEB.L, VIERTER.PA.';
  for (const [name, setup, tickers, pick, y] of [
    ['Web-Treffer', () => { listings = { 'WEB.F': at(52) }; }, answer, 'Pick web candidate', resolved('WEB.F', 52, true)],
    ['Web-Treffer passt nicht', () => { listings = { 'WEB.DE': at(9_000) }; }, answer, 'Pick web candidate', resolved('WEB.DE', 9_000, false)],
    ['nur Yahoo, unpassend, Web-Suche leer', () => { [quotes, listings] = [['NEU.DE'], { 'NEU.DE': at(9_000) }]; }, 'Nothing found.', 'Pick candidate', resolved('NEU.DE', 9_000, false)],
    ['Web-Suche fällt aus', () => {}, null, 'Pick candidate', { provider_symbol: 'KERNX', market_price: null, adoptable: false }],
  ] as const) {
    await c.reset();
    [urls, quotes, listings] = [[], [], {}];
    await holding({ price: 50, feed: 'ALT.DE' });
    setup();
    if (tickers) await search(tickers); else await m.scenarios([{ match: 'Yahoo Finance ticker symbols with exchange suffix', final: 'x', http_status: 400 }]);
    const want = await shippedGap(pick, y);
    const { sent, prompts, code } = await c.run('finance.remind_missing_prices');
    assert.deepEqual([code, sent.map((s) => s.text), sent[0]!.buttons.length], [undefined, [want.accept ? want.text_card : want.text_none], want.accept ? 1 : 0], name);
    assert.equal(prompts.length, 1, name);
    assert.ok(JSON.stringify(prompts[0]).includes(`${ISIN} (Fonds X). List the symbols.`), name);
    if (tickers === answer) assert.deepEqual(paths().slice(-3), ['WEB.DE', 'WEB.F', 'WEB.L'], name);
  }
});

test('Kurs fehlt: ohne ISIN, mit Hand-Kurs und mit fehlendem Split sucht niemand (ctf06)', async (t) => {
  const quietly = async (want: JsonObject, name: string) => {
    const { sent, prompts } = await c.run('finance.remind_missing_prices');
    assert.deepEqual([sent.map((s) => [s.text, s.buttons]), prompts, urls], [[[want.text ?? want.text_none, []]], [], []], name);
  };
  await many('DELETE FROM finance.depot_holdings');
  await inCase('ctf06', async () => { await quietly(await shippedGap('Pick candidate'), 'ohne ISIN'); });
  await c.reset();
  await holding({ price: 50, source: 'user', age: 60 });
  const [{ manual }] = (await many('SELECT finance.fn_manual_rate_source() AS manual')) as [{ manual: string }];
  await many('UPDATE finance.market_prices SET source = $1', [manual]);
  await quietly(await shippedGap('Compose text only'), 'Hand-Kurs');

  // Einen fehlenden Split meldet die Datenbank nur nach einer langen Vorgeschichte; hier zählt, welcher der drei Sätze kommt.
  await many("ALTER FUNCTION finance.fn_split_missing(int) RENAME TO fn_split_missing_off");
  t.after(() => runSql(b.db, 'DROP FUNCTION finance.fn_split_missing(int); ALTER FUNCTION finance.fn_split_missing_off(int) RENAME TO fn_split_missing'));
  for (const [kind, isin_new, key] of [['split', null, 'split'], ['split', 'IE00TEST0010', 'split_isin'], ['exchange', 'IE00TEST0010', 'exchange']] as const) {
    await c.reset();
    await runSql(b.db, `CREATE OR REPLACE FUNCTION finance.fn_split_missing(p_holding int) RETURNS jsonb LANGUAGE sql STABLE AS $f$
      SELECT '${JSON.stringify({ date: '2026-11-02', depot: 'Anderes Depot', ratio_new: 2.5, ratio_old: 1, kind, isin_new })}'::jsonb $f$`);
    const want = await shippedGap('Compose text only');
    assert.ok(String(want.text).startsWith(text(`finance.dialog.price_gap_${key}_missing`).split('{')[0]!) && String(want.text).includes('2,5'), key);
    await quietly(want, key);
  }
});

test('Kurs-Dienst und Wechselkurse fallen aus: je eine Meldung wie in n8n, unabhängig voneinander (ctf09); ein Sende-Fehler beendet den Lauf als Fehler', async () => {
  await holding({ price: 50 });
  await many(`INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency)
    SELECT account_id, 'IE00TEST0011', 'KERNY', 'Fonds Y', 1, 10, 'EUR' FROM finance.depot_holdings`);
  await many("INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('KERNY', 10, 'EUR', current_date - 40, 'yahoo')");
  const shippedDown = async () => {
    const nodes = builtNodes('finance', GAPS);
    const found = (await query(GAPS, 'Find gaps'))[0]!;
    await forgetClaims();
    return [runCode(nodes, 'Compose FX feed down', [found], { 'Find gaps': found })[0]!.text, runCode(nodes, 'Plan items', [found], { 'Find gaps': found })[0]!.text];
  };
  const quote = "INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('KERNX', 50, 'EUR', current_date, 'yahoo'), ('KERNY', 10, 'EUR', current_date, 'yahoo')";
  await inCase('ctf09', async () => {
    // Der Fall gibt den Papieren einen frischen Kurs; hier soll auch deren Dienst fehlen.
    await many("DELETE FROM finance.market_prices WHERE source = 'ctf09'");
    const want = await shippedDown();
    const { sent, code } = await c.run('finance.remind_missing_prices');
    assert.deepEqual([code, sent.map((s) => s.text)], [undefined, want]);
    assert.deepEqual((await c.run('finance.remind_missing_prices')).sent, []);
    await forgetClaims();
    await failOnce();
    const failed = await c.run('finance.remind_missing_prices');
    assert.deepEqual([failed.code, failed.sent.slice(0, 2).map((s) => s.text)], ['tg_400', want], 'die zweite kommt trotzdem');
    await forgetClaims();
    await many(quote);
    await many('DELETE FROM finance.fx_rates');
    await many("UPDATE core.package_registry SET installed_at = now() - interval '30 days' WHERE package = 'finance'");
    const never = await c.run('finance.remind_missing_prices');
    assert.deepEqual(never.sent.map((s) => s.text), [`${text('finance.dialog.fx_feed_down_never')}\n\n${text('core.reminders.card_footer')}`]);
  });
});

// ---- Nachholen der Kurse ------------------------------------------------------------------------------------------
test('Nachholen: je Abruf nur bei dessen Schalter und nur, wenn heute etwas fehlt; ein Fehler im ersten hält den zweiten nicht auf', async () => {
  const CATCH = 'finance.refresh_catchup';
  await holding();
  listings = { [ISIN]: at(50), KERNX: at(50) };
  feed = { rates: { USD: 1.25 }, time_last_update_unix: Math.floor(Date.now() / 1000) };
  const fresh = async (fx: string, prices: string) => {
    await many('DELETE FROM finance.fx_rates');
    await many('DELETE FROM finance.market_prices');
    await c.setConfig('cron_enable', 'refresh_fx_rates', fx);
    await c.setConfig('cron_enable', 'refresh_market_prices', prices);
    urls = [];
  };
  const stored = async () => [await many('SELECT 1 AS x FROM finance.fx_rates'), await many('SELECT 1 AS x FROM finance.market_prices')].map((rows) => rows.length > 0);
  for (const [fx, prices] of [['true', 'true'], ['true', 'false'], ['false', 'true'], ['false', 'false']] as const) {
    await fresh(fx, prices);
    assert.deepEqual([(await c.run(CATCH)).code, await stored()], [undefined, [fx === 'true', prices === 'true']], `${fx}/${prices}`);
  }
  await fresh('true', 'true');
  await many('ALTER FUNCTION finance.fn_upsert_fx_rates(jsonb) RENAME TO fn_upsert_fx_rates_off');
  try { assert.deepEqual([(await c.run(CATCH)).code, await stored()], ['write_failed', [false, true]]); } finally { await many('ALTER FUNCTION finance.fn_upsert_fx_rates_off(jsonb) RENAME TO fn_upsert_fx_rates'); }
  assert.equal((await c.run(CATCH)).code, undefined);
  urls = [];
  const again = await c.run(CATCH);
  assert.deepEqual([again.ran, again.code, urls], [true, undefined, []], 'beides ist von heute');
});

// ---- Bank-Zettel im Chat ------------------------------------------------------------------------------------------
test('send_bank_todos: je Bank eine Nachricht wie in n8n, ohne Abschalt-Knopf; das Modell hört, wie viele ankamen', async () => {
  const workflow = 'tool_send_bank_todos';
  const nodes = builtNodes('finance', workflow);
  const nothing = Object.fromEntries((nodeOf(nodes, 'Return nothing').parameters.assignments!.assignments).map(({ name, value }) => [name, value === 'true' ? true : value === 'false' ? false : value]));
  assert.deepEqual(await b.result('send_bank_todos', {}), nothing);
  await inCase('ctf_bank_todo', async () => {
    await many(`WITH r AS (INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        SELECT 'CRONTEXT BT', b.id, a.id, -20, 'month', 5, current_date + 5, current_date + 5 FROM finance.accounts a, finance.accounts b WHERE a.name = 'Lindenbank Giro' AND b.name = 'Testbroker Cash Girokonto' RETURNING id)
      INSERT INTO finance.bank_todos (head_id, event) SELECT id, 'setup' FROM r`);
    const start = { chat_id: String(OWNER) };
    const { query: sql, options } = nodeOf(nodes, 'Read todos').parameters;
    const want = runCode(nodes, 'Build messages', await many(sql!.replace(/^=/, ''), [evaluate(options!.queryReplacement!, { Start: start }) as Json]))
      .map((row) => shippedSend('finance', workflow, 'Send todo', { Start: start }, row));
    assert.equal(want.length, 2);
    b.sent.length = 0;
    const note = (delivered: boolean[]) => runCode(nodes, 'Return sent', delivered.map((ok) => (ok ? { result: { message_id: 1 } } : { error: 'x' })))[0]!;
    assert.deepEqual(await b.result('send_bank_todos', {}), note([true, true]));
    assert.deepEqual(b.sent.map(({ method, chat, args: [message, o] }) => ({ method: method === 'sendText' ? 'sendMessage' : method, chat, text: message,
      buttons: (o as { buttons: { text: string; data: string }[][] }).buttons.map((row) => row.map((x) => [x.text, x.data])) })), want);
    for (const arrives of [[false, true], [false, false]]) {
      const left = [...arrives];
      const tg = { sendText: async () => { if (!left.shift()) throw new KernError('telegram', 'tg_502'); return [1]; } } as unknown as TelegramOut;
      assert.deepEqual(await b.result('send_bank_todos', {}, await b.context(OWNER, { tg })), note(arrives));
    }
  });
});
