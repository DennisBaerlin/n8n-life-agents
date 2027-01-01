// Wächter: die vier Werkzeuge und der stündliche Zeitplan. Maßstab für Texte, Karten und Nachrichten ist der n8n-Ablauf (fixtures/shipped/monitor.json).
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { webValue } from '../../../packages/core/kern/lib/monitor_value.ts';
import { KernError } from '../src/types.ts';
import type { ContentBlock, JsonObject, ModelReply, ModelRequest } from '../src/types.ts';
import { cronBench } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { CHILD, hang, mocks, OWNER, ownModel, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
let m: Mocks;
let c: CronBench;
let acquirer: string;
before(async () => {
  b = await toolBench('core', 'monitor', { shipped: 'monitor' });
  acquirer = await ownModel(b.admin, 'monitor_acquisition');
  m = await mocks();
  c = cronBench(b, m);
  // Trägt sonst der Installer aus dem Manifest ein (seed_data.sh).
  await b.admin.many("INSERT INTO core.monitor_acquisition_methods (method, acquire_fn, validate_fn, package) VALUES ('fx_rate', 'finance.fn_monitor_acquire_fx_rate', 'finance.fn_monitor_validate_fx_rate', 'finance') ON CONFLICT DO NOTHING");
  await b.admin.many("INSERT INTO finance.currencies (code, name) VALUES ('EUR', 'Euro'), ('USD', 'US-Dollar'), ('CHF', 'Franken') ON CONFLICT DO NOTHING");
  await b.admin.many("INSERT INTO finance.fx_rates (as_of, base_currency, quote_currency, rate) VALUES (current_date, 'EUR', 'USD', 1.1), (current_date, 'EUR', 'CHF', 0.9) ON CONFLICT (base_currency, quote_currency, as_of) DO UPDATE SET rate = EXCLUDED.rate");
});
after(async () => { await m?.stop(); await b?.drop(); });

const CREATE = 'create_monitor_trigger';
const SET = 'set_monitor_trigger';
const DELETE = 'delete_monitor_trigger';
const PKG = { package: 'core' };

type Row = JsonObject & { id: number };
const trigger = async (label: string): Promise<Row | undefined> => (await b.admin.one<{ r: Row }>('SELECT to_jsonb(t) AS r FROM agent.monitor_triggers t WHERE label = $1', [label]))?.r;
const add = async (row: JsonObject): Promise<Row> => (await b.admin.one<{ r: Row }>(`INSERT INTO agent.monitor_triggers SELECT (jsonb_populate_record(NULL::agent.monitor_triggers,
    jsonb_build_object('id', nextval('agent.monitor_triggers_id_seq'), 'domain', 'general', 'acquisition_method', 'none', 'acquisition_spec', '{}'::jsonb, 'warn_days_before', 0, 'check_interval', '1 day',
      'next_check_at', now() - interval '1 minute', 'status', 'armed', 'fail_streak', 0, 'created_at', now(), 'updated_at', now(), 'origin', 'user', 'package', 'core') || $1::jsonb)).*
  RETURNING to_jsonb(monitor_triggers) AS r`, [JSON.stringify(row)]))!.r;
const day = async (offset: number): Promise<string> => (await b.admin.one<{ d: string }>('SELECT (core.fn_today() + $1::int)::text AS d', [offset]))!.d;

// ---- Wert aus dem Netz --------------------------------------------------------------------------------------------
const usage = { input_tokens: 1, cache_creation_input_tokens: 0, ephemeral_1h_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 1, web_search_requests: 1 };
const said = (answer: string, stop: ModelReply['stop'] = 'end_turn'): ModelReply => ({ content: [{ type: 'text', text: answer }], stop, usage, ms: 1 });
const FOUND = { ok: true, value: 4188.5, unit: 'USD/t', as_of: '2026-02-03', source_url: 'https://example.com/kurs' };
function web(reply: ModelReply | Error) {
  const asked: ModelRequest[] = [];
  return { asked, model: { close: async () => {}, async create(req: ModelRequest) { asked.push(req); if (reply instanceof Error) throw reply; return reply; } } };
}
const LOST: ContentBlock = { type: 'web_search_tool_result', content: { type: 'web_search_tool_result_error', error_code: 'unavailable' } };
const OTHER_UNIT = { ...FOUND, unit: 'EUR/t' };
const PROMPT = 'What is the current example price in USD per tonne?';

test('Web-Wert: Auftrag und Auswertung wie in n8n; ein Ausfall des Modells oder der Ablauf der 120 Sekunden wird ein Ergebnis, ein Abbruch nicht', async (t) => {
  const body = await b.recorded('Web-Wert: Auftrag');
  const value = async (reply: ModelReply | Error) => {
    const { asked, model } = web(reply);
    const got = await webValue(await b.context(OWNER, { model }), { usageName: 'x', model: 'claude-sonnet-5-5', prompt: PROMPT });
    const { usageName, signal, maxTokens, effort, webSearch, noThinking, ...rest } = asked[0]!;
    assert.deepEqual({ ...rest, max_tokens: maxTokens, output_config: { effort }, tools: [{ type: 'web_search_20260209', name: 'web_search', max_uses: webSearch?.maxUses }] }, body);
    assert.deepEqual([usageName, noThinking, signal !== undefined], ['x', true, true]);
    return got;
  };
  const found = JSON.stringify(FOUND);
  for (const reply of [said(found), said(`Text davor \`{\`} ${found}`), said(`Hier: ${found} und danach {`), said(`\`\`\`json\n${found}\n\`\`\``), said('kein JSON'), said('{"ok": true, "value": 1'), said('{ok: true}'),
    said('{"ok": false, "reason": "no date"}'), said('{"ok": false}'), said('{"ok": true, "value": "4,5"}'), said('{"ok": true, "value": 0}'), said(' '), said(found, 'max_tokens'), said(found, 'refusal'), said(found, 'pause_turn'),
    { ...said(found), content: [LOST, ...said(found).content] }, { ...said(found), content: [LOST, { type: 'web_search_tool_result', content: [] } as ContentBlock, ...said(found).content] }]) {
    const want = await b.recorded(`Web-Wert: ${reply.stop} ${JSON.stringify(reply.content)}`);
    assert.deepEqual(await value(reply), want, JSON.stringify(reply.content));
  }
  assert.deepEqual(await value({ ...said(found), content: [LOST, ...said(found).content] }), { ok: false, reason: 'web search failed: unavailable' });
  assert.deepEqual(await value(new KernError('model', 'overloaded')), { ok: false, reason: 'overloaded' });
  const run = new AbortController();
  const stopping = { close: async () => {}, create: (req: ModelRequest) => { setTimeout(() => { run.abort(new KernError('run', 'stopped')); }, 20); return hang(req); } };
  await assert.rejects(webValue(await b.context(OWNER, { model: stopping, signal: run.signal }), { usageName: 'x', model: 'x', prompt: PROMPT }), { code: 'stopped' });

  const real = AbortSignal.timeout.bind(AbortSignal);
  const limits: number[] = [];
  t.mock.method(AbortSignal, 'timeout', (ms: number) => { limits.push(ms); return real(20); });
  b.log.length = 0;
  assert.deepEqual(await webValue(await b.context(OWNER, { model: { create: hang, close: async () => {} } }), { usageName: 'x', model: 'y', prompt: PROMPT }), { ok: false, reason: 'timeout' });
  assert.deepEqual([limits, b.log.map((r) => [r.event, r.fields.wf, r.fields.model, r.fields.code])], [[120_000], [['model_error', 'x', 'y', 'timeout']]]);
});

// ---- Anlegen ------------------------------------------------------------------------------------------------------
const long = 'Beispiel '.repeat(40);
// Bis 200 Zeichen steht ein Text ganz auf der Karte, darüber folgt ein Hinweis.
const PROMPT_200 = PROMPT.padEnd(200, '.');
const SQL_201 = `SELECT 0 ${'+0'.repeat(96)}`;
const CREATES: { name: string; input: JsonObject; probe?: JsonObject; stored: JsonObject; result?: JsonObject; full?: boolean }[] = [
  { name: 'Schwelle aus dem Netz, mit Quelle und Grenzen', probe: FOUND,
    input: { label: 'Preis', domain: 'finance', trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_prompt: `${PROMPT} ${long}`, comparator: 'gte', threshold_value: '5000,5', expected_unit: 'USD/t',
      min_plausible: '100', max_plausible: '20000', max_jump_pct: '30', check_interval: '12 hours', action_note: 'Plan prüfen' },
    stored: { domain: 'finance', package: 'core', acquisition_method: 'web_search', comparator: 'gte', threshold_value: 5000.5, last_value: 4188.5, min_plausible: 100, max_plausible: 20000, max_jump_pct: 30, action_note: 'Plan prüfen' } },
  { name: 'Schwelle aus dem Netz, Quelle ohne Datum', probe: { ...FOUND, as_of: '' },
    input: { label: 'Preis unten', trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_prompt: PROMPT_200, comparator: 'lte', threshold_value: '10', expected_unit: 'USD/t', max_plausible: '20000', check_interval: '1 day' },
    stored: { domain: 'general', comparator: 'lte', max_plausible: 20000, acquisition_spec: { prompt: PROMPT_200 } }, full: false },
  { name: 'Schwelle mit Methode eines Pakets', input: { label: 'Kurs', trigger_type: 'threshold', acquisition_method: 'fx_rate', acquisition_params: '{"base":"eur","quote":"usd"}', comparator: 'lte', threshold_value: '1', check_interval: '1 week' },
    stored: { acquisition_method: 'fx_rate', acquisition_spec: { base: 'EUR', quote: 'USD' }, last_value: 1.1 } },
  { name: 'Rückgang: Höchststand aus der Datenbank', input: { label: 'Rückgang', trigger_type: 'drawdown', acquisition_method: 'sql', acquisition_sql: 'SELECT 80.50', history_sql: "SELECT CURRENT_DATE - 10, 100 UNION ALL SELECT CURRENT_DATE - 5, 90",
    drawdown_pct: '20', expected_unit: 'EUR', check_interval: '2 days' }, stored: { reference_value: 100, drawdown_pct: 20, last_value: 80.5 }, result: { reference_value: 100 } },
  { name: 'Termin ohne Vorwarnung', input: { label: 'Termin', trigger_type: 'date', due_date: 'in 2 weeks', check_interval: '1 month' }, stored: { warn_days_before: 0, anchor_day: null } },
  { name: 'Termin mit Vorwarnung', input: { label: 'Termin warnt', trigger_type: 'date', acquisition_method: 'none', due_date: 'in 3 weeks', warn_days_before: '5', check_interval: '1 year', action_note: 'Unterlagen' }, stored: { warn_days_before: 5 } },
  { name: 'Hinweis in krummem Rhythmus', input: { label: 'Hinweis', trigger_type: 'recurring_info', first_check: 'tomorrow', check_interval: '90 minutes' }, stored: { check_interval: '01:30:00' } },
  { name: 'Vorschlag: eigener Titel, ohne Quelle und ohne wiederholten Text', input: { label: 'Ordner sichten', domain: 'general', trigger_type: 'recurring_info', first_check: 'in 5 days', check_interval: '2 weeks', action_note: ' ordner sichten ', proposal_reason: long },
    stored: { action_note: 'ordner sichten' } },
  { name: 'Vorschlag für einen Termin mit eigenem Text', input: { label: 'Vertrag', domain: 'general', trigger_type: 'date', due_date: 'in 10 days', warn_days_before: '2', check_interval: '1 day', action_note: 'Kündigen', proposal_reason: 'Passt.' }, stored: { warn_days_before: 2 } },
  { name: 'Begründung an einem Wert-Wächter zählt nicht als Vorschlag', input: { label: 'Zahl', trigger_type: 'threshold', acquisition_method: 'sql', acquisition_sql: SQL_201, comparator: 'gte', threshold_value: '3', check_interval: '3 months', proposal_reason: 'x' },
    stored: { last_value: 0 }, full: true },
];
for (const { name, input, probe, stored, result, full } of CREATES) test(`Anlegen, ${name}: Karte wie in n8n, danach steht genau das in der Tabelle`, async () => {
  const { asked, model } = web(said(JSON.stringify(probe)));
  const parked = await b.sameCard(CREATE, { ...input, ...PKG }, await b.context(OWNER, probe ? { model } : {}));
  assert.deepEqual(asked.map((r) => [r.usageName, r.model]), probe ? [['agent.tool_create_monitor_trigger', acquirer]] : []);
  const repeatKey = await b.recorded(`${name}: Wiederhol-Sperre`);
  assert.equal(parked.request.summary.repeat_key, repeatKey, 'Wiederhol-Sperre');
  if (full !== undefined) assert.equal(parked.request.summary.lines.some((l) => l.value === 'core.note.monitor_full_text'), full);
  // Ohne chat_id prüfte die fn beim Schreiben nicht, ob der Absender das darf.
  assert.deepEqual([parked.request.tier, 'proposal_reason' in parked.request.params, parked.request.params.chat_id, await trigger(input.label as string)], ['owner_info', false, String(OWNER), undefined]);
  const done = await b.commit(parked);
  const row = (await trigger(input.label as string))!;
  for (const [key, value] of Object.entries(stored)) assert.deepEqual(row[key], value, key);
  // Was auf der Karte steht, wird gespeichert: Datum und erster Lauf.
  if (input.due_date) assert.equal(row.due_date, parked.request.params.due_date);
  if (input.first_check) assert.ok(String(row.next_check_at).startsWith(String(parked.request.params.first_check)));
  assert.deepEqual([done.ok, done.trigger_id, done.status, done.reference_value], [true, row.id, 'armed', result?.reference_value]);
  assert.ok(done.next_check_at && done.check_interval && done.armed_count);
});

test('Anlegen, Absage vor der Karte wie in n8n; ein Chat der Tests bekommt seinen eigenen Bereich', async () => {
  await add({ label: 'Doppelt', trigger_type: 'recurring_info' });
  await b.sameRefusal(CREATE, { label: 'doppelt', trigger_type: 'recurring_info', check_interval: '1 day', ...PKG }, 'Already exists');
  const base = { label: 'Neu', check_interval: '1 day', ...PKG };
  for (const input of [
    { trigger_type: 'date', due_date: '2020-01-01' }, { trigger_type: 'date' }, { trigger_type: 'recurring_info', first_check: 'irgendwann' }, { trigger_type: 'recurring_info', first_check: 'yesterday' },
    { trigger_type: 'threshold', acquisition_method: 'fx_rate', acquisition_params: '{kaputt', comparator: 'gte', threshold_value: '1' },
    { trigger_type: 'threshold', acquisition_method: 'sql', acquisition_sql: 'SELECT 5', min_plausible: '10', comparator: 'gte', threshold_value: '1' },
    { trigger_type: 'threshold', acquisition_method: 'sql', acquisition_sql: 'SELECT 500', max_plausible: '100', comparator: 'gte', threshold_value: '1' },
  ]) await b.sameRefusal(CREATE, { ...base, ...input }, 'Probe failed');
  for (const bad of [{ ok: false, reason: 'no date' }, OTHER_UNIT]) await b.sameRefusal(CREATE, { ...base, trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_prompt: PROMPT, expected_unit: 'USD/t' }, 'Probe failed',
    await b.context(OWNER, { model: web(said(JSON.stringify(bad))).model }));

  const late = await b.result(CREATE, { ...base, trigger_type: 'drawdown', acquisition_method: 'sql', acquisition_sql: 'SELECT 5', drawdown_pct: '20' });
  assert.deepEqual([late.ok, late.card_sent, String(late.error).startsWith('drawdown with sql needs history_sql')], [false, false, true]);
  assert.deepEqual([await trigger('Neu'), b.alerts], [undefined, []]);

  const own = await b.context(OWNER, { chatId: 'test_e2e_monitor' });
  assert.equal((await b.card(CREATE, { ...base, domain: 'finance', trigger_type: 'recurring_info' }, own)).request.params.domain, '__e2e_monitor__');
});

test('Bekannter Fehler, gleich wie in n8n: „next 31st“ bleibt nach einem kurzen Monat auf dem 28.; ein Komma in einer Grenze bricht den Test ab und alarmiert', async () => {
  const signature = 'core.fn_today(timestamptz)';
  const { def } = (await b.admin.one<{ def: string }>(`SELECT pg_get_functiondef('${signature}'::regprocedure) AS def`))!;
  await b.admin.many("CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT now()) RETURNS date LANGUAGE sql STABLE AS $$ SELECT date '2035-02-10' $$");
  try {
    const parked = await b.sameCard(CREATE, { label: 'Monatsende', trigger_type: 'recurring_info', first_check: 'next 31st', check_interval: '1 month', ...PKG });
    assert.equal(parked.request.params.first_check, '2035-02-28');
    await b.commit(parked);
    assert.equal((await trigger('Monatsende'))!.anchor_day, 28);
  } finally { await b.admin.many(def); }

  const spec = { acquisition_method: 'sql', acquisition_spec: { query: 'SELECT 5' }, comparator: 'gte', threshold_value: 9, trigger_type: 'threshold' };
  await add({ label: 'Komma', ...spec });
  for (const [tool, input] of [[CREATE, { label: 'Komma neu', trigger_type: 'threshold', acquisition_method: 'sql', acquisition_sql: 'SELECT 5', comparator: 'gte', threshold_value: '9', check_interval: '1 day', ...PKG }],
    [SET, { label: 'Komma', acquisition_sql: 'SELECT 6' }]] as const) {
    b.alerts.length = 0;
    await assert.rejects(b.result(tool, { ...input, min_plausible: '1,5' }), { code: 'db_22p02' });
    assert.deepEqual(b.alerts, [`core:${tool}: db_22p02`]);
  }
  b.alerts.length = 0;
});

// ---- Ändern -------------------------------------------------------------------------------------------------------
test('Ändern: Karte wie in n8n; der Test sieht die gespeicherte Quelle mit den neuen Angaben, gespeichert werden nur die geänderten', async () => {
  // Mit den alten Grenzen, dem alten Sprung oder der alten Einheit fiele jede neue Quelle durch.
  await add({ label: 'Alles', trigger_type: 'threshold', acquisition_method: 'sql', acquisition_spec: { query: 'SELECT 5' }, comparator: 'gte', threshold_value: 9, last_value: 5, max_plausible: 6, max_jump_pct: 1 });
  await add({ label: 'Paar', domain: 'finance', trigger_type: 'threshold', acquisition_method: 'fx_rate', acquisition_spec: { base: 'EUR', quote: 'USD' }, comparator: 'gte', threshold_value: 2, min_plausible: 0.5, status: 'fired', fired_at: '2026-12-01', fail_streak: 2 });
  await add({ label: 'Netz', trigger_type: 'drawdown', acquisition_method: 'web_search', acquisition_spec: { prompt: 'alt' }, expected_unit: 'USD/t', min_plausible: 5000, drawdown_pct: 10, reference_value: 9000 });
  await add({ label: 'Frist', trigger_type: 'date', due_date: '2026-01-10', status: 'fired', fired_at: '2026-01-10', check_interval: '1 month', anchor_day: null });

  const all = await b.sameCard(SET, { label: 'alles', new_label: 'Alles neu', comparator: 'lte', threshold_value: '1,5', acquisition_sql: 'SELECT 7.50', expected_unit: 'EUR', min_plausible: '1', max_plausible: '10', max_jump_pct: '80',
    check_interval: '1 day', action_note: 'Neu', status: 'disabled' });
  assert.equal(all.request.tier, 'owner_approval');
  const done = await b.commit(all);
  const stored = (await trigger('Alles neu'))!;
  assert.deepEqual([stored.comparator, stored.threshold_value, stored.acquisition_spec, stored.min_plausible, stored.max_plausible, stored.max_jump_pct, stored.action_note, stored.status, stored.expected_unit],
    ['lte', 1.5, { query: 'SELECT 7.50' }, 1, 10, 80, 'Neu', 'disabled', 'EUR']);
  assert.deepEqual([done.ok, done.trigger_id, done.status, Boolean(done.next_check_at), Boolean(done.check_interval)], [true, stored.id, 'disabled', true, true]);

  // Nur Richtung oder nur Grenze: Die Karte nennt trotzdem die ganze Bedingung, das Übrige mit dem heutigen Wert.
  await add({ label: 'Halb', trigger_type: 'threshold', acquisition_method: 'sql', acquisition_spec: { query: 'SELECT 5' }, comparator: 'lte', threshold_value: 75.5, expected_unit: 'EUR' });
  for (const [input, op, value] of [[{ comparator: 'gte' }, 'gte', '75.5'], [{ threshold_value: '60' }, 'lte', '60']] as const) {
    const { request: { summary } } = await b.sameCard(SET, { label: 'Halb', ...input });
    assert.deepEqual(summary.lines[1]!.params, { op: { kind: 'enum', enum: 'core.enum.comparator', value: op }, value, unit: ' EUR' });
  }
  const pair = await b.sameCard(SET, { label: 'Paar', domain: 'finance', acquisition_params: '{"quote":"CHF"}', status: 'armed' });
  assert.ok(pair.request.summary.lines.some((l) => l.label === 'core.label.probe_new_source' && Number(l.params?.value) === 0.9), 'der Test kennt auch die gespeicherte Basis');
  assert.deepEqual([pair.request.params.acquisition_params, pair.request.summary.lines.filter((l) => l.label === 'core.label.rearm').length], [{ quote: 'CHF' }, 1]);
  await b.commit(pair);
  const armed = (await trigger('Paar'))!;
  assert.deepEqual([armed.acquisition_spec, armed.status, armed.fail_streak], [{ base: 'EUR', quote: 'CHF' }, 'armed', 0]);

  const { asked, model } = web(said(JSON.stringify(OTHER_UNIT)));
  const net = await b.sameCard(SET, { label: 'Netz', acquisition_prompt: PROMPT, expected_unit: 'EUR/t', min_plausible: '4000', drawdown_pct: '15', reset_peak: 'true' }, await b.context(OWNER, { model }));
  assert.deepEqual([asked[0]!.usageName, asked[0]!.model, (asked[0]!.messages[0]!.content as string).endsWith(`. ${PROMPT}`)], ['agent.tool_set_monitor_trigger', acquirer, true]);
  await b.commit(net);
  assert.deepEqual([(await trigger('Netz'))!.acquisition_spec, (await trigger('Netz'))!.reference_value], [{ prompt: PROMPT }, null]);

  const due = await b.sameCard(SET, { label: 'Frist', due_date: 'in 6 weeks', warn_days_before: '3', status: 'armed' });
  await b.commit(due);
  assert.deepEqual([(await trigger('Frist'))!.due_date, (await trigger('Frist'))!.status], [due.request.params.due_date, 'armed']);
});

test('Ändern, Absage vor der Karte wie in n8n', async () => {
  await add({ label: 'Absage', trigger_type: 'threshold', acquisition_method: 'fx_rate', acquisition_spec: { base: 'EUR', quote: 'USD' }, comparator: 'gte', threshold_value: 2, last_value: 100, max_jump_pct: 10 });
  await add({ label: 'Vorbei', trigger_type: 'date', due_date: '2026-01-10', status: 'fired', fired_at: '2026-01-10' });
  await b.sameRefusal(SET, { label: 'Gibt es nicht', new_label: 'x' }, 'Not found');
  await b.sameRefusal(SET, { label: 'Absage', domain: 'finance', new_label: 'x' }, 'Not found');
  for (const due_date of ['2020-01-01', 'bald']) await b.sameRefusal(SET, { label: 'Vorbei', due_date }, 'Due date rejected');
  // Kaputte Angaben, ein unbekanntes Paar und ein Sprung gegen den letzten gespeicherten Wert.
  for (const acquisition_params of ['{kaputt', '{"quote":"XXQ"}', '{"quote":"CHF"}']) await b.sameRefusal(SET, { label: 'Absage', acquisition_params }, 'Probe failed');
  // Gespeicherte Grenzen und Einheit gelten auch für eine neue Quelle.
  await add({ label: 'Grenze', trigger_type: 'threshold', acquisition_method: 'sql', acquisition_spec: { query: 'SELECT 50' }, comparator: 'gte', threshold_value: 90, min_plausible: 10, max_plausible: 100 });
  for (const value of [5, 500]) await b.sameRefusal(SET, { label: 'Grenze', acquisition_sql: `SELECT ${value}` }, 'Probe failed');
  await add({ label: 'Einheit', trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_spec: { prompt: 'alt' }, comparator: 'gte', threshold_value: 90, expected_unit: 'USD/t' });
  await b.sameRefusal(SET, { label: 'Einheit', acquisition_prompt: PROMPT }, 'Probe failed', await b.context(OWNER, { model: web(said(JSON.stringify(OTHER_UNIT))).model }));
  const passed = await b.result(SET, { label: 'Vorbei', status: 'armed' });
  assert.deepEqual([passed.ok, passed.card_sent, /^The date 2026-01-10 of this reminder has passed/.test(String(passed.error))], [false, false, true]);
  assert.deepEqual(b.alerts, []);
});

// ---- Löschen, Auflisten -------------------------------------------------------------------------------------------
test('Löschen: Karte und Absage wie in n8n, die Prüfungen gehen mit; ein Wächter des Systems bleibt', async () => {
  const { id } = await add({ label: 'Weg', domain: 'finance', trigger_type: 'recurring_info', status: 'disabled' });
  await b.admin.many('INSERT INTO agent.monitor_observations (trigger_id, ok) VALUES ($1, true), ($1, false)', [id]);
  await b.sameRefusal(DELETE, { label: 'Weg' }, 'Not found');
  const parked = await b.sameCard(DELETE, { label: 'weg', domain: 'finance' });
  assert.deepEqual([parked.request.tier, (await trigger('Weg'))?.id], ['owner_approval', id], 'vor dem Ja ist nichts gelöscht');
  assert.deepEqual([await b.commit(parked), await trigger('Weg')], [{ ok: true, trigger_id: id, observations_deleted: 2 }, undefined]);
  await add({ label: 'System', trigger_type: 'recurring_info', origin: 'core' });
  assert.match(String((await b.result(DELETE, { label: 'System' })).error), /^this is a core system trigger and cannot be deleted/);
});

test('Ein Kind scheitert an jedem Werkzeug schon vor der Karte, auch ohne das Tor des Agenten', async () => {
  await add({ label: 'Tabu', trigger_type: 'recurring_info' });
  await b.sameRefusal(CREATE, { label: 'Vom Kind', trigger_type: 'recurring_info', check_interval: '1 day', ...PKG }, 'Probe failed', CHILD);
  for (const [tool, input] of [[SET, { label: 'Tabu', action_note: 'x' }], [DELETE, { label: 'Tabu' }]] as const) {
    const refused = await b.result(tool, input, CHILD);
    assert.deepEqual([refused.ok, String(refused.error).split(':')[0]], [false, 'household_only'], tool);
  }
});

test('Auflisten: jeder Status des Bereichs, ohne Freitext; leer ist eine leere Liste', async () => {
  await add({ label: 'Liste', domain: 'career', trigger_type: 'date', due_date: '2030-01-01', status: 'disabled', action_note: 'geheim' });
  const { triggers, count } = await b.result('list_monitor_triggers', { domain: 'career' }) as { triggers: JsonObject[]; count: number };
  assert.equal(count, 1);
  assert.deepEqual(Object.keys(triggers[0]!).sort(), ['label', 'spec', 'status', 'trigger_type']);
  assert.deepEqual([triggers[0]!.label, triggers[0]!.status, JSON.stringify(triggers).includes('geheim')], ['Liste', 'disabled', false]);
  assert.deepEqual(await b.result('list_monitor_triggers', { domain: 'estate' }), { count: 0, triggers: [] });
});

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
const CHECK = 'core.check_triggers';
const FLOW = 'agent.monitor.cron_check_triggers';
const WEB_TASK = 'Kern-Test Wert aus dem Netz';
const window = async (from: number, until: number) => { await c.setConfig('general', 'reminders_from', String(from)); await c.setConfig('general', 'reminders_until', String(until)); };
beforeEach(async () => {
  await c.reset();
  await b.admin.many("UPDATE agent.monitor_triggers SET status = 'disabled'");
  await b.admin.many("DELETE FROM agent.monitor_triggers WHERE label LIKE 'T %'");
  await window(0, 24);
});
const sql = (label: string, query: string, more: JsonObject = {}): JsonObject => ({ label, trigger_type: 'threshold', acquisition_method: 'sql', acquisition_spec: { query }, comparator: 'gte', threshold_value: 3, ...more });

// Was die Auswertung dieses Laufs zurückgab; daraus baut der Knoten des gebauten Ablaufs seine Nachricht.
async function evaluated(): Promise<JsonObject> {
  const row = await b.admin.one<{ content: JsonObject }>("SELECT s.content FROM agent.run_steps s JOIN agent.runs r USING (run_id) WHERE r.name = $1 AND s.kind = 'write_finished' ORDER BY r.started_at DESC, s.seq LIMIT 1", [CHECK]);
  return row!.content;
}
async function shippedMessage(r: JsonObject): Promise<string> {
  return b.recorded('Nachricht des Zeitplans');
}

test('Zeitplan: eine Nachricht wie in n8n über alle Arten; ausgelöst wird einmal, ein stiller Lauf sendet nichts', async () => {
  const net = { trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_spec: { prompt: WEB_TASK }, expected_unit: 'USD/t', comparator: 'lte', threshold_value: 5000 };
  for (const lang of ['de', 'ko']) {
    await b.admin.many("DELETE FROM agent.monitor_triggers WHERE label LIKE 'T %'");
    await b.admin.many('DELETE FROM core.proactive_budget');
    await c.setLang(0, lang);
    for (const row of [
      { label: 'T Frist', domain: 'finance', trigger_type: 'date', due_date: await day(0), action_note: 'Unterlagen {url}' }, { label: 'T Vorwarnung', trigger_type: 'date', due_date: await day(3), warn_days_before: 5, action_note: 'Bald' },
      { label: 'T Netz', ...net }, sql('T Schwelle', 'SELECT 1234567.891', { last_value: 2, expected_unit: 'EUR' }), sql('T Rückgang', 'SELECT 70', { trigger_type: 'drawdown', comparator: null, threshold_value: null, drawdown_pct: 20, reference_value: 100 }),
      { label: 'T Hinweis', trigger_type: 'recurring_info', action_note: 'Lesen' }, { ...sql('T Bericht', 'SELECT 0.5'), trigger_type: 'recurring_info', comparator: null, threshold_value: null },
      { ...sql('T Stand', 'x'), trigger_type: 'recurring_info', comparator: null, threshold_value: null, acquisition_method: 'web_search', acquisition_spec: { prompt: WEB_TASK }, expected_unit: 'USD/t' },
      sql('T Problem', 'SELECT NULL::numeric', { fail_streak: 2 }), sql('T Ruhig', 'SELECT 1'),
    ]) await add(row);
    await m.scenarios([{ match: WEB_TASK, final: JSON.stringify(FOUND) }]);
    const { sent, prompts, ran, rows } = await c.run(CHECK);
    const r = await evaluated();
    assert.deepEqual([ran, r.checked, (r.fired as Row[]).length, (r.info as Row[]).length, (r.problems as Row[]).length], [true, 10, 4, 4, 1], JSON.stringify(rows));
    assert.deepEqual(sent, [{ method: 'sendMessage', chat: String(OWNER), text: await shippedMessage(r), buttons: [] }], lang);
    assert.ok(sent[0]!.text.startsWith(text('core.monitor.title', lang)));
    assert.deepEqual([prompts.length, prompts[0]!.model], [2, acquirer]);
    assert.ok(rows.filter((x) => x.event === 'model_call').every((x) => x.fields.wf === FLOW));
    assert.deepEqual([(await trigger('T Netz'))!.status, (await trigger('T Netz'))!.last_value, (await trigger('T Ruhig'))!.status], ['fired', 4188.5, 'armed']);
  }
  await b.admin.many("UPDATE agent.monitor_triggers SET next_check_at = now() - interval '1 minute' WHERE label IN ('T Frist', 'T Netz', 'T Ruhig')");
  const again = await c.run(CHECK);
  assert.deepEqual([again.sent, again.prompts, again.ran, (await evaluated()).checked], [[], [], true, 1]);
});

// Was Wächter-Agent und Verteiler nach dem Senden über die Meldung wissen: je Gedächtnis die Einträge der neuesten Notiz.
async function noted(): Promise<(JsonObject[] | undefined)[]> {
  return Promise.all(['monitor', 'orchestrator'].map(async (name) => {
    const rows = await b.admin.many<{ content: string }>(`SELECT message->>'content' AS content FROM agent.${name}_chat_memory WHERE session_id = $1 AND message->>'content' LIKE '%core.monitor.%' ORDER BY id DESC LIMIT 1`, [String(OWNER)]);
    const raw = rows[0] && JSON.parse(rows[0].content) as JsonObject[];
    return raw?.[0]?.output ? JSON.parse(String(raw[0].output)) as JsonObject[] : raw;
  }));
}
const forgetNotes = async () => { for (const name of ['monitor', 'orchestrator']) {
  await b.admin.fn('agent.fn_memory_append', { memory: name, session: '1', user: 'x' });
  await b.admin.many(`DELETE FROM agent.${name}_chat_memory`);
} };

test('Zeitplan: Die Meldung steht danach im Gedächtnis von Wächter und Verteiler, damit „erinnere mich nochmal“ sie trifft; ein überlanger Name verhindert es nicht; nach gescheitertem Senden steht dort nichts', async () => {
  await forgetNotes();
  const long = await add({ label: `T Siehe https://example.com x${'📄'.repeat(60)}`, trigger_type: 'date', due_date: await day(0) });
  const due = await add({ label: 'T Antrag abgeben', trigger_type: 'date', due_date: await day(0) });
  const info = await add({ label: 'T Hinweis', trigger_type: 'recurring_info', action_note: 'Lesen' });
  const problem = await add(sql('T Problem', 'SELECT NULL::numeric', { fail_streak: 2 }));
  await m.tgSwitch('fail', { method: 'sendMessage', code: 500, times: 1 });
  await c.run(CHECK);
  assert.deepEqual(await noted(), [undefined, undefined]);
  await b.admin.many('DELETE FROM core.proactive_budget');
  await b.admin.many("UPDATE agent.monitor_triggers SET next_check_at = now() - interval '1 minute' WHERE label LIKE 'T %'");
  assert.equal((await c.run(CHECK)).sent.length, 1);
  for (const note of await noted()) {
    const entry = (row: Row) => note!.find((n) => (n.params as JsonObject).id === row.id);
    assert.deepEqual(entry(due), { kind: 'tpl', value: 'core.monitor.fired', params: { id: due.id, label: 'T Antrag abgeben', due_date: due.due_date } });
    assert.deepEqual([entry(info)?.value, entry(problem)?.value, entry(long)?.value], ['core.monitor.info', 'core.monitor.problems', 'core.monitor.fired']);
    assert.equal(note!.length, 4);
  }
});

test('Zeitplan, Web-Abruf scheitert: ein Fehlversuch steht am Wächter, die anderen laufen; außerhalb des Fensters geht die Nachricht ohne Ton hinaus', async () => {
  const { hour } = (await b.admin.one<{ hour: number }>('SELECT extract(hour FROM now())::int AS hour'))!;
  const [from, until] = hour < 12 ? [22, 24] : [0, 1];
  await window(from!, until!);
  await add({ label: 'T Netz', trigger_type: 'threshold', acquisition_method: 'web_search', acquisition_spec: { prompt: WEB_TASK }, expected_unit: 'USD/t', comparator: 'gte', threshold_value: 1 });
  await add(sql('T Schwelle', 'SELECT 5'));
  await add({ label: 'T Frist', trigger_type: 'date', due_date: await day(0) });
  await m.scenarios([{ match: WEB_TASK, final: 'x', http_status: 400, delay_ms: 400 }]);
  const { sent, ran } = await c.run(CHECK);
  assert.deepEqual([ran, sent.length, sent[0]?.silent, sent[0]?.text.includes('T Schwelle'), sent[0]?.text.includes('T Frist')], [true, 1, true, true, false]);
  const net = (await trigger('T Netz'))!;
  assert.deepEqual([net.fail_streak, net.status, (await b.admin.one("SELECT reason FROM agent.monitor_observations WHERE trigger_id = $1", [net.id]))], [1, 'armed', { reason: 'upstream_error' }]);
  // Auswahl und Auswertung haben dieselbe Uhr: Die Antwort des Modells dauerte länger als der Abstand.
  const clock = await b.admin.one<{ same: boolean }>(`SELECT s.created_at - t.last_checked_at >= interval '400 milliseconds' AS same FROM agent.monitor_triggers t, agent.run_steps s JOIN agent.runs r USING (run_id)
    WHERE t.id = $1 AND r.name = $2 AND s.kind = 'write_started' ORDER BY s.created_at DESC LIMIT 1`, [net.id, CHECK]);
  assert.equal(clock!.same, true);
});

test('Zeitplan, Senden scheitert: genau ein Versuch, der Lauf ist gescheitert, Ausgelöstes ist wieder scharf, Probleme sind vorgemerkt, Hinweise kommen am nächsten Tag', async () => {
  await add({ label: 'T Frist', trigger_type: 'date', due_date: await day(0) });
  await add(sql('T Schwelle', 'SELECT 5'));
  await add(sql('T Problem', 'SELECT NULL::numeric', { fail_streak: 2 }));
  await add({ label: 'T Hinweis', trigger_type: 'recurring_info' });
  await m.tgSwitch('fail', { method: 'sendMessage', code: 500, times: 1 });
  const failed = await c.run(CHECK);
  assert.deepEqual([failed.ran, failed.code, failed.sent.filter((s) => s.text.startsWith(text('core.monitor.title'))).length], [false, 'monitor_alert_unsent', 1]);
  assert.deepEqual([failed.sent.length, failed.alarms], [1, [`cron ${CHECK} monitor_alert_unsent`]]);
  const state = await b.admin.many("SELECT label, status, next_check_at <= now() AS due, problem_pending_at IS NOT NULL AS pending FROM agent.monitor_triggers WHERE label LIKE 'T %' ORDER BY label");
  assert.deepEqual(state, [{ label: 'T Frist', status: 'armed', due: true, pending: false }, { label: 'T Hinweis', status: 'armed', due: true, pending: false },
    { label: 'T Problem', status: 'armed', due: false, pending: true }, { label: 'T Schwelle', status: 'armed', due: false, pending: false }]);
  assert.equal((await b.admin.one<{ state: string }>('SELECT state FROM agent.runs WHERE name = $1 ORDER BY started_at DESC LIMIT 1', [CHECK]))!.state, 'failed');
  const next = await c.run(CHECK);
  assert.deepEqual(['T Frist', 'T Problem', 'T Hinweis'].map((l) => next.sent[0]!.text.includes(l)), [true, true, false]);
  await b.admin.many('DELETE FROM core.proactive_budget');
  assert.equal((await c.run(CHECK)).sent[0]?.text.includes('T Hinweis'), true, 'der Platz von heute ist frei');
});

test('Zeitplan: Scheitert das Laden der Texte oder fehlt das Modell, ist nichts ausgelöst und nichts weitergestellt; abgeschaltet prüft er nichts', async () => {
  await add(sql('T Schwelle', 'SELECT 5'));
  const before = await trigger('T Schwelle');
  const fn = (from: string, to: string) => b.admin.many(`ALTER FUNCTION core.${from}(jsonb) RENAME TO ${to}`);
  const key = (from: string, to: string) => b.admin.many("UPDATE core.config SET key = $2 WHERE category = 'model' AND key = $1", [from, to]);
  for (const [breakIt, repair] of [[() => fn('fn_ui_texts_for', 'fn_ui_texts_for_weg'), () => fn('fn_ui_texts_for_weg', 'fn_ui_texts_for')],
    [() => key('monitor_acquisition', 'monitor_acquisition_weg'), () => key('monitor_acquisition_weg', 'monitor_acquisition')]] as const) {
    await breakIt();
    const broken = await c.run(CHECK);
    await repair();
    assert.deepEqual([broken.ran, Boolean(broken.code), broken.sent.some((s) => s.text.includes('T Schwelle')), await trigger('T Schwelle')], [false, true, false, before]);
  }
  await c.setConfig('feature', 'monitor_triggers', 'false');
  const off = await c.run(CHECK);
  await c.setConfig('feature', 'monitor_triggers', 'true');
  assert.deepEqual([off.ran, off.sent, await trigger('T Schwelle')], [true, [], before]);
  assert.equal((await c.run(CHECK)).sent.length, 1);
});
