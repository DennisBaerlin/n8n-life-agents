// Erinnerungen der Finanzen und ihr Teil der Morgen-Nachricht, das Nachholen der Kurse und der Bank-Zettel im Chat. Maßstab der Texte sind die letzten n8n-Abläufe
// (fixtures/shipped/finance_crons.json), für die Morgen-Nachricht der des Kerns (morning_finance.json). Die Ausgangslagen der Morgen-Nachricht kommen aus tests/agent/finance/cron_text_cases.json. Yahoo
// und der Kurs-Dienst sind Attrappen.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { HttpClient, Json, JsonObject, TelegramOut } from '../src/types.ts';
import { makeRoutes } from '../src/ingress/callbacks/routes.ts';
import { cronBench, readable, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { collectLog, commandIngress, kern, mocks, OWNER, PARTNER, REPO, runSql, tapUpdate, text, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import { namedValues } from './shipped_names.ts';
import type { NamedValues } from './shipped_names.ts';
import { builtNodes, coreValues, evaluate, nodeOf, toolBench } from './tool_bench.ts';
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
let v: NamedValues;
let m: Mocks;
let c: CronBench;
before(async () => {
  b = await toolBench('finance', 'finance', { http, shipped: 'finance_crons' });
  v = namedValues(b, {});
  m = await mocks();
  c = cronBench(b, m, { http });
  // Diese Registrier-Zeilen füllt sonst der Installer aus dem Manifest.
  for (const sql of [
    `INSERT INTO core.cron_labels (cron_key, package, scope) SELECT k, 'finance', 'household' FROM jsonb_array_elements_text($1::jsonb->'cron_labels'->'list') k
     UNION ALL SELECT k, 'finance', 'person' FROM jsonb_object_keys($1::jsonb->'cron_labels'->'person') k`,
    "INSERT INTO core.callback_handlers (prefix, handler_fn, package) SELECT k, v->>'handler_fn', 'finance' FROM jsonb_each($1::jsonb->'callback_handlers') e(k, v) WHERE k <> '_comment'",
    "INSERT INTO core.prompt_kinds (kind, answer_fn, on_reply, package) SELECT k, v->>'answer_fn', v->>'on_reply', 'finance' FROM jsonb_each($1::jsonb->'prompt_kinds') e(k, v) WHERE k <> '_comment'",
  ]) await b.admin.many(sql, [readFileSync(join(REPO, 'packages/finance/manifest.json'), 'utf8')]);
  await b.admin.many("INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package) VALUES ('open', 'core.fn_handle_open_cb', true, 'core'), ('q', 'core.fn_answer_chat_prompt', true, 'core') ON CONFLICT DO NOTHING");
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('Lindenbank Giro', 'cash', 'EUR', 'active', 'Lindenbank'), ('Testbroker Cash Girokonto', 'cash', 'EUR', 'active', NULL)");
});
after(async () => { await m?.stop(); await b?.drop(); });
beforeEach(async () => {
  [urls, quotes, listings, feed] = [[], [], {}, null];
  await c.reset();
});

const many = (sql: string, values: Json[] = []) => b.admin.many<JsonObject>(sql, values);
interface Case { id: string; seed_sql: string[]; reset_sql: string[]; expect_sql?: { sql: string; expect: string }[] }
// Zeitpläne, die nur noch der Dienst fährt: ein Bescheid, dessen Frist in den nächsten sieben Tagen endet, und ein Konto, das eine geplante Abbuchung unter den Puffer zieht.
const OBJECTION = {
  reset_sql: ["DELETE FROM core.notification_state WHERE source = 'finance:tax_objection'", "DELETE FROM core.proactive_budget WHERE slot = 'tax_objection'", 'DELETE FROM finance.tax_assessments WHERE tax_year = 1999'],
  seed_sql: [`INSERT INTO finance.tax_assessments (kind, tax_year, assessment_date, assessed_total, paid_total, refunded_total, created_at) SELECT 'income_tax', 1999, max(d)::date, 1000, 1000, 0, now() - interval '2 days'
    FROM generate_series(core.fn_today() - 45, core.fn_today() - 20, interval '1 day') d WHERE finance.fn_tax_objection_deadline(d::date) BETWEEN core.fn_today() AND core.fn_today() + 7`],
};
const objectionMark = (expr: string, expect: string) => [{ sql: `SELECT ${expr} FROM core.notification_state WHERE source = 'finance:tax_objection' AND key = (SELECT id::text FROM finance.tax_assessments WHERE tax_year = 1999)`, expect }];
const SHORT = "(SELECT id FROM finance.accounts WHERE name LIKE '__ctfas%')";
const OWN_CASES: Case[] = [
  { id: 'ctf_tax_objection', ...OBJECTION, expect_sql: objectionMark("state || ' ' || (expires_at IS NULL)::text", 'fired true') },
  { id: 'ctf_tax_objection_fail', ...OBJECTION, expect_sql: objectionMark('state', 'ok') },
  { id: 'ctf_account_short', reset_sql: ["DELETE FROM agent.chat_prompts WHERE status IN ('open', 'queued') OR kind = 'account_short'", "DELETE FROM core.notification_state WHERE source IN ('finance:account_short', 'advisor:finance')",
    ...['recurring_payments', 'bank_statements', 'account_balances'].map((table) => `DELETE FROM finance.${table} WHERE account_id IN ${SHORT}`), "DELETE FROM finance.accounts WHERE name LIKE '__ctfas%'"],
    seed_sql: ["SELECT core.fn_should_notify('finance:account_short', h->>'key') FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) h",
      "INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('__ctfas Giro', 'cash', 'EUR', 'active', 'Musterbank')",
      `INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in) SELECT id, current_date - 35, current_date - 5, 0, 0, 'EUR', 0, 0, 0, 0 FROM finance.accounts WHERE id IN ${SHORT}`,
      `INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from) SELECT '__ctfas Miete', id, -250, 'month', current_date + 3, current_date + 3 FROM finance.accounts WHERE id IN ${SHORT}`],
    expect_sql: [{ sql: "SELECT count(*)::text FROM agent.chat_prompts WHERE kind = 'account_short' AND message_id IS NOT NULL", expect: '1' }] },
];
const CASES = new Map([...JSON.parse(readFileSync(join(REPO, 'tests/agent/finance/cron_text_cases.json'), 'utf8')) as Case[], ...OWN_CASES].map((one) => [one.id, one]));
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
  // Die Frist rückt auf den nächsten Werktag, und der Fall sucht sich den Bescheid dazu: Beider Abstand zu heute wechselt.
  const [due] = await many('SELECT assessment_date::text AS assessed, finance.fn_tax_objection_deadline(assessment_date)::text AS day FROM finance.tax_assessments WHERE tax_year = 1999');
  await forgetClaims();
  const want = await v.recorded(`${workflow}: Nachrichten`, async () => {
    const nodes = builtNodes('finance', workflow);
    const rows: JsonObject[] = [];
    for (const one of runCode(nodes, 'Split messages', await query(workflow, 'Claim due'))) rows.push(...await query(workflow, 'Load texts', one));
    return rows.length ? runCode(nodes, 'Build message', rows).map((row) => shippedSend('finance', workflow, 'Send owner', {}, row)) : [];
  }, { Frist: due!.day, Bescheid: due!.assessed });
  await forgetClaims();
  return want;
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
  const morning = coreValues('morning_finance', (await b.admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d);
  // Der letzte Monat und der Monat nach der letzten Rate liegen nicht jeden Tag gleich weit weg.
  const { last, month } = (await b.admin.one<{ last: string; month: string }>(`SELECT d::text AS last, to_char(d, 'YYYY"년 "FMMM"월"') AS month FROM (SELECT date_trunc('month', core.fn_today())::date - 1 AS d) x`))!;
  const timeless = (line: string): string => line.replaceAll(last, '{{Ende des Vormonats}}').replaceAll(month, '{{Vormonat}}').replace(/20\d\d년 \d+월부터/g, '{{Monat danach}}');
  await c.setLang(1, 'en');
  for (const [id, bench, lang, method] of [['ctf03', plain, 'ko', 'sendMessage'], ['ctf04', plain, 'de', 'sendMessage'], ['ctf08', plain, 'ko', 'sendMessage'], ['ctf_bank_todo', plain, 'ko', 'sendMessage'], ['ctf06', plain, 'ko', 'sendMessage'], ['ctf09', plain, 'ko', 'sendMessage'],
    ['ctf_docs_one', drawn, 'ko', 'sendPhoto'], ['ctf_docs_pensions', drawn, 'ko', 'sendPhoto'], ['ctf12', drawn, 'ko', 'sendPhoto'], ['ctf_morning_two', drawn, 'ko', 'sendMessage']] as const) {
    await inCase(id, async () => {
      await c.setLang(0, lang);
      const want = await morning.recorded(id, async () => (await bench.shippedMorning()).map((one) => ({ ...one, text: timeless(one.text) })));
      const { sent, code, painted } = await bench.run('core.morning');
      // Die Nummer der Frage zählt nach dem Rückweg des Vergleichs weiter.
      for (const one of [...want, ...sent]) one.buttons = one.buttons.map((row) => row.map(([label, data]) => [label!, data!.replace(/^(open:m:price_up:)\d+$/, '$1n')]));
      assert.deepEqual([sent.map((one) => ({ ...one, text: timeless(one.text) })), code, sent.map((s) => [s.method, Number(s.chat)])], [want, undefined, [[method, id === 'ctf08' ? PARTNER : OWNER]]], id);
      assert.equal(painted.length, method === 'sendPhoto' ? 1 : 0, id);
      assert.deepEqual((await bench.run('core.morning')).sent, [], `${id}: zweiter Lauf`);
    }, true);
  }
  morning.check();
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
    assert.deepEqual(labels, [text('finance.account_short.btn_what'), text('finance.account_short.btn_everyday_add'), text('core.list.show_text'), text('core.reminders.btn_off')]);
    const data = sent[0]!.buttons.flat().map(([, d]) => d!);
    assert.ok(['plan:ask:finance:account_short:', 'q:', 'q:', 'cron_off:remind_account_short'].every((start, i) => data[i]!.startsWith(start)), data.join(' '));
    assert.ok(sent[0]!.text.includes(text('finance.account_short.everyday_none')), 'der Auszug zeigt keine Alltagsausgaben');
    assert.deepEqual((await bench.run('finance.remind_account_short')).sent, [], 'dieselbe Lage nur einmal');
  });
  await many("DELETE FROM agent.chat_prompts WHERE kind = 'account_short'");
});

// ---- Zinsen -------------------------------------------------------------------------------------------------------
test('Zinsen: Wer selbst bucht, bekommt jede Periode einmal gebucht, ohne Nachricht; nach dem anderen Konto fragt die Morgen-Nachricht (ctf02)', async () => {
  for (const [name, days, unit, auto] of [['Kern Tagesgeld', 40, 'month', false], ['Kern Täglich', 3, 'day', true], ['Kern Gesperrt', 3, 'day', true]] as const) {
    await many(`WITH a AS (INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ($1, 'cash', 'EUR', 'active') RETURNING id),
        t AS (INSERT INTO finance.transactions (account_id, amount, transaction_date, category) SELECT id, 12000, current_date - 100, 'other' FROM a)
      INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, day_count_convention, valid_from, auto_post)
      SELECT id, 2.4, 1, $2, '30E/360', current_date - $3::int, $4 FROM a`, [name, unit, days, auto]);
  }
  const booked = async (name: string) => (await many("SELECT t.id FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id WHERE a.name = $1 AND t.category = 'interest'", [name])).length;
  const [{ id: locked }] = (await many("SELECT id FROM finance.accounts WHERE name = 'Kern Gesperrt'")) as [{ id: number }];
  // Fällige Perioden wie im gebauten Ablauf: auf dem gesperrten Konto und auf den anderen, dazu der älteste Tag des gesperrten.
  const { own, blocked, oldest } = await v.recorded('Zinsen: offene Perioden', async () => {
    const due = await query('cron_remind_interest', 'Get open interest');
    const [first, ...rest] = due.filter((row) => row.account_id === locked);
    return { own: due.length - rest.length - 1, blocked: rest.length + 1, oldest: first!.value_date };
  });
  assert.ok(own > 0 && blocked > 0);

  // Scheitert nur die älteste Periode eines Kontos, warten seine späteren mit, sonst ginge sie verloren. Das andere Konto hält das nicht auf.
  assert.ok(blocked > 1);
  await many(`ALTER TABLE finance.transactions ADD CONSTRAINT kern_locked CHECK (account_id <> ${locked} OR category <> 'interest' OR transaction_date <> '${oldest}'::date) NOT VALID`);
  const failed = await c.run('finance.remind_interest');
  await many('ALTER TABLE finance.transactions DROP CONSTRAINT kern_locked');
  assert.deepEqual([failed.sent, failed.ran, failed.alarms.length, await booked('Kern Täglich'), await booked('Kern Gesperrt')], [[], false, 1, own, 0]);
  const { sent, code } = await c.run('finance.remind_interest');
  assert.deepEqual([sent, code, await booked('Kern Täglich'), await booked('Kern Gesperrt'), await booked('Kern Tagesgeld')], [[], undefined, own, blocked, 0]);
  await c.reset();
  await inCase('ctf02', async () => {
    const asked = await c.run('core.morning');
    assert.deepEqual([asked.code, asked.sent.length, asked.sent[0]?.chat, asked.sent[0]?.buttons.flat().length], [undefined, 1, String(OWNER), 3]);
  }, true);
  await many("DELETE FROM finance.account_interest_rates WHERE account_id IN (SELECT id FROM finance.accounts WHERE name LIKE 'Kern %')");
});

// ---- Knopf „Neuen Kurs suchen lassen“ -----------------------------------------------------------------------------
const SEARCH = 'sub_search_price';
const ISIN = 'IE00TEST0009';
async function holding(o: { isin?: string | null; feed?: string } = {}): Promise<string> {
  const { isin = ISIN, feed: provider = null } = o;
  await many('DELETE FROM finance.depot_holdings');
  await many('DELETE FROM finance.market_prices');
  await many("INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) SELECT 'Kern Depot', 'stocks_depot', 'EUR', 'active', id FROM finance.accounts WHERE name = 'Lindenbank Giro' AND NOT EXISTS (SELECT 1 FROM finance.accounts WHERE name = 'Kern Depot')");
  await many("INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('KERNX', 50, 'EUR', current_date - 40, 'yahoo')");
  return String((await many(`INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency, provider_symbol)
    SELECT id, $1, 'KERNX', 'Fonds X', 2, 50, 'EUR', $2 FROM finance.accounts WHERE name = 'Kern Depot' RETURNING id`, [isin, provider]))[0]!.id);
}
const at = (regularMarketPrice: number, currency = 'EUR', more: JsonObject = {}): JsonObject => ({ regularMarketPrice, currency, exchangeName: 'GER', longName: 'Fonds X Aktie', ...more });
const paths = () => urls.map((u) => decodeURIComponent(new URL(u).pathname.split('/').at(-1)!));

// Der ganze Weg eines Tipps, vom Update bis zur letzten Nachricht.
let updateId = 9000;
async function tapped(data: string, broken: string[] = []) {
  const [messages, models, id] = [m.tgCalls().length, m.modelCalls().length, ++updateId];
  const { log, rows } = collectLog();
  const k = await kern({ db: b.db, packagesDir: join(REPO, 'packages'), agents: [], crons: [], mocks: m, http, log, ingress: { ...commandIngress({}), routes: makeRoutes() } });
  try {
    await m.tgPush(tapUpdate(id, OWNER, data));
    await until(async () => (await many('SELECT state FROM agent.tg_updates WHERE update_id = $1', [id]))[0]?.state === 'done', 'Tipp erledigt');
  } finally { await k.stop({ waitMs: 0 }); }
  assert.deepEqual(rows.filter((r) => /error|failed/.test(r.event)).map((r) => r.event), broken);
  const calls = m.tgCalls().slice(messages);
  return { sent: readable(calls.filter((x) => x.method === 'sendMessage')), marked: calls.filter((x) => x.method === 'editMessageText').map((x) => String(x.body.text)), prompts: m.modelCalls().slice(models) };
}

// Antwort des gebauten Ablaufs. listed und found = was die Notierungs-Suche zuerst und nach der Web-Suche fand, web = deren Text. Die Datenbank steht danach wie vorher.
const shippedSearch = (what: string, holding_id: string, listed: JsonObject, web?: JsonObject, found?: JsonObject) => v.recorded(`Kurs suchen: ${what}`, () => builtSearch(holding_id, listed, web, found));
async function builtSearch(holding_id: string, listed: JsonObject, web: JsonObject = {}, found: JsonObject = {}) {
  const nodes = builtNodes('finance', SEARCH);
  const args = (step: string) => ({ chat_id: String(OWNER), args: JSON.stringify({ holding_id, step }) });
  const items: Items = { Start: args('search'), 'Resolve Yahoo symbol': listed, 'Resolve web tickers': null };
  items['Read request'] = runCode(nodes, 'Read request', [{}], items)[0]!;
  let out: { text: string; question: boolean; tickers: string[]; query: string } | undefined;
  await b.db.tx('host', async (q) => {
    const row = async (name: string) => {
      const { query: sql, options } = nodeOf(nodes, name).parameters;
      return (await q.one<JsonObject>(sql!.replace(/^=/, ''), [evaluate(options!.queryReplacement!, items) as Json]))!;
    };
    items['Load gap'] = await row('Load gap');
    let { r } = await row('Result search') as { r: JsonObject };
    let tickers: string[] = [];
    if (r.try_web === true) {
      const parsed = runCode(nodes, 'Parse tickers', [web], items)[0]!;
      tickers = String(parsed.tickers).split(',').filter(Boolean);
      if (tickers.length) items['Resolve web tickers'] = found;
      ({ r } = await row('Result web') as { r: JsonObject });
    }
    const told = await q.fn<{ question: boolean; messages?: { text: string }[] }>('core.fn_tap_result', { chat_id: String(OWNER), tap: '', result: r });
    const card = told.question ? await q.one<{ t: string }>("SELECT core.fn_ui_text(card->'lines'->0->>'key', 'de', card->'lines'->0->'params') AS t FROM agent.chat_prompts WHERE id = $1::bigint", [r.prompt_id!]) : null;
    const { query } = nodeOf(nodes, 'Web search').parameters.workflowInputs!.value as { query: string };
    out = { text: card?.t ?? told.messages![0]!.text, question: told.question, tickers, query: String(evaluate(query, items)) };
    throw new Error('zurück');
  }).catch((err: unknown) => { if (!out) throw err; });
  return out!;
}
const resolved = (provider_symbol: string, market_price: number | null, adoptable: boolean): JsonObject => ({ provider_symbol, market_price, currency: 'EUR', adoptable, name: 'Fonds X Aktie', exchange: 'GER' });
const running = () => text('finance.price_search.running').replace('{name}', 'Fonds X');

test('Kurs suchen: Ansage, dann die gefundene Notierung als Frage wie im gebauten Ablauf; „nutzen“ übernimmt sie, holt den Kurs und nennt ihn', async () => {
  const id = await holding({ feed: 'ALT.DE' });
  [quotes, listings] = [['ALT.DE', 'NEU.DE'], { 'NEU.DE': at(52) }];
  const want = await shippedSearch('Yahoo-Treffer', id, resolved('NEU.DE', 52, true));
  assert.equal(want.question, true);
  const { sent, prompts } = await tapped(`open:m:price_gap:${id}`);
  assert.deepEqual([sent.map((s) => s.text), prompts], [[running(), want.text], []]);
  const [use, later] = sent[1]!.buttons.flat().map(([, data]) => data!);
  assert.deepEqual(sent[1]!.buttons.flat().map(([label]) => label), ['apply', 'later'].map((key) => text(`finance.dialog.price_gap_btn_${key}`)));
  assert.ok(later);

  const applied = await tapped(use!);
  assert.deepEqual(await many('SELECT provider_symbol, quote_currency FROM finance.depot_holdings WHERE id = $1', [id]), [{ provider_symbol: 'NEU.DE', quote_currency: 'EUR' }]);
  assert.deepEqual(await many("SELECT price::float8 AS price FROM finance.market_prices WHERE symbol = 'KERNX' AND as_of = current_date"), [{ price: 52 }]);
  assert.equal(applied.sent.length, 1);
  assert.ok(applied.sent[0]!.text.includes('52,00') && applied.sent[0]!.text.includes('Fonds X'), applied.sent[0]!.text);
  // Der alte Knopf in der Morgen-Nachricht hat nichts mehr zu suchen.
  assert.deepEqual((await tapped(`open:m:price_gap:${id}`)).sent, []);
});

test('Kurs suchen: Antwortet der Kurs-Dienst nach der Übernahme nicht, sagt die Antwort das', async () => {
  const id = await holding({ feed: 'ALT.DE' });
  [quotes, listings] = [['NEU.DE'], { 'NEU.DE': at(52) }];
  const { sent } = await tapped(`open:m:price_gap:${id}`);
  listings = {};
  const applied = await tapped(sent[1]!.buttons.flat()[0]![1]!);
  assert.deepEqual(applied.sent.map((s) => s.text), [text('finance.price_search.applied_noprice').replaceAll('{name}', 'Fonds X')]);
});

test('Kurs suchen: Ohne annehmbaren Treffer hilft einmal die Web-Suche, höchstens drei Ticker aus der Antwort; ohne ISIN sucht niemand', async () => {
  // Ticker im Antwort-Teil zählen, der heutige und solche in Adressen nicht.
  const answer = 'Listed as ALT.DE, WEB.DE and WEB.F; see https://example.com/FALSCH.DE and www.example.org/AUCH.DE, also WEB.DE, WEB.L, VIERTER.PA.';
  const none = resolved('KERNX', null, false);
  for (const [name, setup, says, listed, found] of [
    ['Web-Treffer', () => { listings = { 'WEB.F': at(52) }; }, answer, none, resolved('WEB.F', 52, true)],
    ['Web-Treffer passt nicht', () => { listings = { 'WEB.DE': at(9_000) }; }, answer, none, resolved('WEB.DE', 9_000, false)],
    ['nur Yahoo, unpassend, Web-Suche leer', () => { [quotes, listings] = [['NEU.DE'], { 'NEU.DE': at(9_000) }]; }, 'Nothing found.', resolved('NEU.DE', 9_000, false), {}],
    ['Web-Suche fällt aus', () => {}, null, none, {}],
  ] as const) {
    await c.reset();
    await many('DELETE FROM agent.chat_prompts');
    [urls, quotes, listings] = [[], [], {}];
    const id = await holding({ feed: 'ALT.DE' });
    setup();
    await m.scenarios([{ match: 'Yahoo Finance ticker symbols with exchange suffix', final: says ?? 'x', ...(says ? {} : { http_status: 400 }) }]);
    const want = await shippedSearch(name, id, listed, says ? { ok: true, results: says } : { ok: false }, found);
    const { sent, prompts } = await tapped(`open:m:price_gap:${id}`, says ? [] : ['model_error', 'tool_error']);
    assert.deepEqual([sent.map((s) => s.text), sent[1]?.buttons.length !== 0], [[running(), want.text], want.question], name);
    assert.equal(prompts.length, 1, name);
    assert.ok(JSON.stringify(prompts[0]).includes(JSON.stringify(want.query).slice(1, -1)), name);
    if (says === answer) assert.deepEqual([want.tickers, paths().slice(-3)], [['WEB.DE', 'WEB.F', 'WEB.L'], ['WEB.DE', 'WEB.F', 'WEB.L']], name);
  }
  await many('DELETE FROM agent.chat_prompts');
  await c.reset();
  urls = [];
  const id = await holding({ isin: null });
  const want = await shippedSearch('ohne ISIN', id, resolved('KERNX', null, false));
  const { sent, prompts } = await tapped(`open:m:price_gap:${id}`);
  assert.deepEqual([sent.map((s) => s.text), prompts, urls, want.tickers], [[running(), want.text], [], [], []]);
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
  const nodes = () => builtNodes('finance', workflow);
  const nothing = await v.recorded(`${workflow}: Return nothing`, () => Object.fromEntries((nodeOf(nodes(), 'Return nothing').parameters.assignments!.assignments).map(({ name, value }) => [name, value === 'true' ? true : value === 'false' ? false : value])));
  assert.deepEqual(await b.result('send_bank_todos', {}), nothing);
  await inCase('ctf_bank_todo', async () => {
    await many(`WITH r AS (INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        SELECT 'CRONTEXT BT', b.id, a.id, -20, 'month', 5, current_date + 5, current_date + 5 FROM finance.accounts a, finance.accounts b WHERE a.name = 'Lindenbank Giro' AND b.name = 'Testbroker Cash Girokonto' RETURNING id)
      INSERT INTO finance.bank_todos (head_id, event) SELECT id, 'setup' FROM r`);
    const start = { chat_id: String(OWNER) };
    const want = await v.recorded(`${workflow}: Nachrichten`, async () => {
      const { query: sql, options } = nodeOf(nodes(), 'Read todos').parameters;
      return runCode(nodes(), 'Build messages', await many(sql!.replace(/^=/, ''), [evaluate(options!.queryReplacement!, { Start: start }) as Json]))
        .map((row) => shippedSend('finance', workflow, 'Send todo', { Start: start }, row));
    });
    assert.equal(want.length, 2);
    b.sent.length = 0;
    const note = (delivered: boolean[]) => v.recorded(`${workflow}: Return sent ${delivered.join(', ')}`, () => runCode(nodes(), 'Return sent', delivered.map((ok) => (ok ? { result: { message_id: 1 } } : { error: 'x' })))[0]!);
    assert.deepEqual(await b.result('send_bank_todos', {}), await note([true, true]));
    assert.deepEqual(b.sent.map(({ method, chat, args: [message, o] }) => ({ method: method === 'sendText' ? 'sendMessage' : method, chat, text: message,
      buttons: (o as { buttons: { text: string; data: string }[][] }).buttons.map((row) => row.map((x) => [x.text, x.data])) })), want);
    for (const arrives of [[false, true], [false, false]]) {
      const left = [...arrives];
      const tg = { sendText: async () => { if (!left.shift()) throw new KernError('telegram', 'tg_502'); return [1]; } } as unknown as TelegramOut;
      assert.deepEqual(await b.result('send_bank_todos', {}, await b.context(OWNER, { tg })), await note(arrives));
    }
  });
});
