// Zeitpläne des Grundpakets ohne den Wächter (monitor.test.ts). Maßstab der Nachrichten sind die Knoten der gebauten n8n-Abläufe,
// Vorlage der Lebenszeichen-Fälle ist tests/agent/core/cron_text_cases.json.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import learnContext from '../../../packages/core/kern/crons/learn_context.ts';
import { noteProactiveTurn } from '../../../packages/core/kern/lib/proactive_note.ts';
import { textAccess } from '../src/card_text.ts';
import { netTask, previousReply } from '../src/ingress/net.ts';
import type { TgMessage } from '../src/ingress/types.ts';
import { attachmentTask } from '../src/ingress/update.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, Db, Json, JsonObject, ModelRequest, Queryable, ReadContext } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { freshDb, household, mocks, OWNER, ownModel, PARTNER, REPO, runSql, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { builtNodes, evaluate, nodeOf } from './tool_bench.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
let c: CronBench;

const SECTIONS = `INSERT INTO finance.onboarding_state (section_key, ord, label, status) VALUES ('accounts', 1, 'Konten', 'completed');
  INSERT INTO career.onboarding_state (section_key, ord, label, person_id, status, for_roles) SELECT 'profile_basics', 1, 'Profil', p, 'completed', '{owner,partner}' FROM unnest(ARRAY['kern_erika', 'kern_lena']) p;`;
// Diese Zeilen legt sonst der Installer aus den Manifesten an.
const REGISTRY = `INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step, own_review_cron) VALUES
    ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true, false),
    ('career', 'career_planning', 'career.fn_advisor_review', 'agent.career_advisor', 'career', true, false),
    ('estate', 'estate_overview', 'estate.fn_advisor_review', 'agent.estate_advisor', 'estate', false, true);
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ('career_planning', 'per_user', 'own_user_only', 'career');
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('onboarding_nudge', 'core', 'person', true), ('advisor_resume', 'core', 'person', true);
  UPDATE agent.core_contexts SET managed_by = 'agent' WHERE name = 'family';`;

before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await runSql(db, REGISTRY + SECTIONS);
  m = await mocks();
  c = cronBench({ db, admin }, m);
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cron_enable'");
  await c.setConfig('general', 'reminders_from', '0');
  await c.setConfig('general', 'reminders_until', '24');
});
after(async () => { await m?.stop(); await drop?.(); });
beforeEach(async () => { await c.reset(); await m.tgSwitch('fail', { method: 'sendMessage', off: 1 }); });

const query = async (workflow: string, node: string, params?: JsonObject): Promise<JsonObject> =>
  (await admin.one<JsonObject>(nodeOf(builtNodes('core', workflow), node).parameters.query!.replace(/^=/, ''), params && [JSON.stringify(params)]))!;
const alarms = (sent: { buttons: unknown[] }[]): number => sent.filter((s) => s.buttons.length === 0).length;

// ---- Rückblick ----------------------------------------------------------------------------------------------------
test('review: Bericht wie in n8n, ohne Ton, je Person mit Namen; setzt nie Merker, ohne Modell geht der fertige Text hinaus, Berater mit eigenem Zeitplan fehlen', async () => {
  const flow = 'agent.advisor.cron_review';
  const model = await ownModel(admin, 'advisor_review');
  await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata) VALUES ('career_planning__kern_lena', 't', NULL, 'lazy', 'x', 'agent', $1::jsonb)`,
    [JSON.stringify({ facts: { target_roles: [{ title: 'Kern-Test Gärtnerin', required_skills: [{ name: 'Kern-Test Baumschnitt', level: 'advanced' }] }] } })]);
  // Ohne neue Abweichung setzte auch der Weg der täglichen Prüfung keinen Merker.
  assert.notDeepEqual((await admin.one<{ r: JsonObject }>("SELECT core.fn_advisor_review_read('career', 'kern_lena') AS r"))!.r.alerts, []);
  for (const [lang, answer, usable] of [['de', { final: 'Freundlich formuliert.' }, true], ['ko', { final: 'x', http_status: 400 }, false]] as const) {
    await c.setLang(0, lang);
    await m.scenarios([{ match: 'periodic advisor check-in', ...answer }]);
    const want = await c.shipped('core', flow, 'Evaluate advisors', 'Build message');
    assert.ok(String(want.det_text).includes('Lena:\n') && String(want.det_text).includes('----------'), String(want.det_text));
    const { sent, prompts, rows } = await c.run('core.review');
    assert.deepEqual(sent, [{ ...shippedSend('core', flow, 'Send review', { 'Build message': want }, { message: usable ? answer.final : want.det_text! }), silent: true }], lang);
    const lead = (nodeOf(builtNodes('core', flow), 'Phrase message').parameters as unknown as { text: string }).text;
    assert.deepEqual(prompts.map((p) => [p.task, p.model]), [[evaluate(lead, {}, { $json: want }), model]]);
    assert.equal(rows.find((r) => /^model_(call|error)$/.test(r.event))!.fields.wf, flow);
    assert.deepEqual(await admin.many('SELECT 1 FROM core.notification_state UNION ALL SELECT 1 FROM core.proactive_budget'), []);
  }
  await admin.many('UPDATE core.advisors SET own_review_cron = true');
  const none = await c.run('core.review');
  await admin.many("UPDATE core.advisors SET own_review_cron = (domain = 'estate')");
  assert.deepEqual([none.ran, none.sent, none.prompts], [true, [], []]);
});

// ---- Lernen -------------------------------------------------------------------------------------------------------
const LEARN = 'agent.guide.cron_learn_context';
// Wie nach einem Zug: Der Verteiler merkt sich die Nachricht, der Spezialist seinen Auftrag, nach einem Wechsel samt der vorigen Antwort (net.ts).
const say = async (said: string | null, chat = OWNER, task = said ?? '') => {
  for (const [memory, user] of [['orchestrator', said], ['guide', task]] as const) if (user !== null) await admin.fn('agent.fn_memory_append', { memory, session: String(chat), user });
};
const SWITCHED = previousReply({ agent: 'agent.monitor', agents: [], reply: 'Kern-Test geheim' }, 'guide');
const watermark = async () => (await admin.one<{ id: number }>("SELECT (SELECT last_seen_id FROM agent.guide_learn_watermark WHERE agent_name = 'guide') = (SELECT max(id) FROM agent.guide_chat_memory WHERE message->>'type' = 'human' AND session_id = $1) AS id", [String(OWNER)]))!.id;
const proposals = () => admin.many<{ id: string; proposed_value: string; status: string }>('SELECT id, proposed_value, status FROM agent.guide_learn_candidates ORDER BY id');

test('learn_context: Vom Gedächtnis des Kerns gehen nur Worte des Owners ans Modell, ohne Wechsel-Block und Datei-Marken', async () => {
  const file = { document: { file_id: 'kern-datei', file_name: 'brief.pdf' } } as unknown as TgMessage;
  await say('Kern-Test: Frage nach einem Wechsel', OWNER, `Kern-Test: Frage nach einem Wechsel${SWITCHED}`);
  await say(attachmentTask({ ...file, caption: 'Kern-Test: Unser neuer Vertrag' }));
  await say(attachmentTask(file));
  await say('Kern-Test: abgegeben', OWNER, netTask({ agent: 'guide', sentence: null }, { task: 'Kern-Test: abgegeben', sender: { lang: 'de' } } as unknown as ReadContext));
  await say(null, OWNER, 'Kern-Test: fester Auftrag eines Knopfs');
  await say('Kern-Test Nachricht der Partnerin', PARTNER);
  assert.deepEqual((await admin.many<{ content: string }>('SELECT content FROM core.fn_collect_chat_since() ORDER BY source_id')).map((r) => r.content), ['Kern-Test: Frage nach einem Wechsel', 'Kern-Test: Unser neuer Vertrag']);
  await admin.many('DELETE FROM agent.guide_chat_memory');
});

test('learn_context: Auftrag und Karten wie in n8n, speichert nur Vorschläge; ohne Neues kein Modell', async () => {
  const model = await ownModel(admin, 'learn_context');
  const contexts = () => admin.many('SELECT name, content, metadata FROM agent.core_contexts ORDER BY name');
  const news = 'Kern-Test: Lena heißt jetzt Musterfrau, wir ziehen im Mai um.';
  await say(news, OWNER, news + SWITCHED);
  await say('Kern-Test Nachricht der Partnerin', PARTNER);
  await c.setLang(0, 'ko');
  const [before, nodes, collected] = [await contexts(), builtNodes('core', LEARN), await query(LEARN, 'Collect chat')];
  const [{ source_id }] = JSON.parse(String(collected.rows)) as [{ source_id: number }];
  const from = { agent_name: 'guide', source_id };
  await m.scenarios([{ match: 'You extract DURABLE', final: `\`\`\`json\n${JSON.stringify([
    { target_kind: 'fact', context_name: 'family', person_slug: 'kern_lena', field: 'last_name', value: 'Musterfrau', ...from, rationale: 'Kern-Test Grund' },
    { target_kind: 'fact', context_name: 'family', person_slug: 'kern_lena', field: 'citizenship', value: 'deutsch', ...from },
    { target_kind: 'note', context_name: 'family', value: 'Kern-Test Umzug im Mai', ...from }])}\n\`\`\`` }]);

  const { sent, prompts, rows, ran } = await c.run('core.learn_context');
  assert.equal(ran, true, JSON.stringify(rows));
  const want = String(runCode(nodes, 'Build prompt', [{}], { 'Collect chat': [collected] })[0]!.prompt);
  assert.ok(want.includes('ziehen im Mai um.') && want.includes('ko (한국어)') && !/geheim|Partnerin/.test(want), want);
  assert.deepEqual(prompts.map((p) => [p.task, p.model, p.max_tokens, p.has_system]), [[want, model, 16_000, false]]);
  assert.equal(rows.find((r) => r.event === 'model_call')!.fields.wf, LEARN);

  const stored = await admin.one<{ inserted: JsonObject[] }>("SELECT jsonb_agg(to_jsonb(g) ORDER BY id) AS inserted FROM agent.guide_learn_candidates g WHERE status = 'pending'");
  assert.equal(stored!.inserted.length, 3);
  const recorded = { new_pending: 3, inserted: JSON.stringify(stored!.inserted) };
  const cards = runCode(nodes, 'Build cards', [{}], { 'Collect chat': [collected], 'Record candidates': [recorded] });
  assert.deepEqual(sent, [shippedSend('core', LEARN, 'Send intro', { 'Collect chat': collected, 'Record candidates': recorded }), ...cards.map((card) => shippedSend('core', LEARN, 'Send card', {}, card))]);
  assert.deepEqual(stored!.inserted.map((s) => s.kind), ['update', 'new', 'new']);
  assert.deepEqual(await contexts(), before, 'erst der Tipp auf „Ja, merken“ ändert den Haushalt');
  assert.equal(await watermark(), true);

  const again = await c.run('core.learn_context');
  assert.deepEqual([again.ran, again.sent, again.prompts], [true, [], []]);
});

test('learn_context: Fällt das Modell aus oder antwortet es unbrauchbar, rückt die Marke trotzdem vor, und niemand bekommt etwas', async (t) => {
  // Ein Modell, das nicht rechtzeitig antwortet: dieselbe Grenze, nur kürzer.
  const real = AbortSignal.timeout.bind(AbortSignal);
  t.mock.method(AbortSignal, 'timeout', (ms: number) => real(ms === 600_000 ? 1_000 : ms));
  const known = (await proposals()).length;
  for (const [answer, error] of [[{ final: 'x', http_status: 400 }, 'upstream_error'], [{ final: '[]', delay_ms: 5_000 }, 'timeout'], [{ final: 'Nichts Neues.' }, undefined], [{ final: '{"a": 1}' }, undefined], [{ final: '[]' }, undefined]] as const) {
    await say('Kern-Test: noch eine Nachricht');
    assert.equal(await watermark(), false);
    await m.scenarios([{ match: 'You extract DURABLE', ...answer }]);
    const { sent, prompts, rows, ran } = await c.run('core.learn_context');
    assert.deepEqual([ran, sent, prompts.length, rows.find((r) => r.event === 'model_error')?.fields.code, await watermark(), (await proposals()).length], [true, [], 1, error, true, known], JSON.stringify(answer));
  }
});

test('learn_context: Ein Vorschlag mit unlesbarer Nummer der Nachricht oder ohne Art fällt weg; der brauchbare bleibt, und die Marke rückt vor', async () => {
  // Sonst hielte die Tagesgrenze den Vorschlag zurück.
  await admin.many('DELETE FROM agent.guide_learn_candidates');
  await say('Kern-Test: Wir mögen Seen');
  const [{ source_id }] = JSON.parse(String((await query(LEARN, 'Collect chat')).rows)) as [{ source_id: number }];
  const note = (id: Json, value: string): JsonObject => ({ target_kind: 'note', context_name: 'family', value, agent_name: 'guide', source_id: id });
  const { target_kind: _kind, ...kindless } = note(source_id, 'Kern-Test ohne Art');
  await m.scenarios([{ match: 'You extract DURABLE', final: JSON.stringify([...['msg 123', 123.5, 1e20, { a: 1 }, [source_id]].map((id) => note(id, 'Kern-Test kaputt')), kindless, null, note(String(source_id), 'Kern-Test mag Seen')]) }]);
  const { sent, ran, code } = await c.run('core.learn_context');
  assert.deepEqual([ran, code, sent.length, sent[1]?.text.includes('Kern-Test mag Seen'), await watermark(), (await proposals()).at(-1)?.proposed_value], [true, undefined, 2, true, true, 'Kern-Test mag Seen']);
});

test('learn_context: Endet der Lauf, endet auch die Anfrage ans Modell', async () => {
  await say('Kern-Test: letzte Nachricht vor dem Stopp');
  const run = new AbortController();
  let reason: unknown;
  const ctx = { ...textAccess(admin), db, signal: run.signal, write: async () => { throw run.signal.reason; },
    model: { create: async (req: ModelRequest) => { run.abort(new KernError('run', 'stopped')); reason = req.signal!.reason; throw reason; } } } as unknown as CronContext;
  await assert.rejects(learnContext.run(ctx), { code: 'stopped' });
  assert.equal(reason, run.signal.reason);
});

test('learn_context: Scheitert eine Karte, endet der Lauf mit einem Alarm; die Vorschläge bleiben gespeichert', async () => {
  await admin.many('DELETE FROM agent.guide_learn_candidates');
  await say('Kern-Test: Wir mögen Musterstadt und Beispielberg');
  const [{ source_id }] = JSON.parse(String((await query(LEARN, 'Collect chat')).rows)) as [{ source_id: number }];
  await m.scenarios([{ match: 'You extract DURABLE', final: JSON.stringify(['Musterstadt', 'Beispielberg'].map((place) => ({ target_kind: 'note', context_name: 'family', value: `Kern-Test mag ${place}`, agent_name: 'guide', source_id }))) }]);
  await m.tgSwitch('fail', { method: 'sendMessage', skip: 1, times: 1 });
  const { sent, ran, code } = await c.run('core.learn_context');
  assert.deepEqual([ran, code, sent.filter((s) => s.text.includes('Beispielberg')), alarms(sent)], [false, 'tg_400', [], 1]);
  assert.deepEqual((await proposals()).map((p) => p.status), ['pending', 'pending']);
});

// ---- Erinnerungen -------------------------------------------------------------------------------------------------
const daysAgo = async (days: number) => {
  for (const table of ['agent.guide_onboarding_state', 'finance.onboarding_state', 'career.onboarding_state']) await admin.many(`UPDATE ${table} SET status_changed_at = now() - make_interval(days => $1)`, [days]);
};
const sectionOpen = (table: string, open: boolean) => admin.many(`UPDATE ${table} SET status = $1`, [open ? 'unknown' : 'completed']);
// Merker altern lassen, als wäre die erste Erinnerung eine Woche her.
const weekLater = () => runSql(db, "UPDATE core.notification_state SET last_fired_at = last_fired_at - interval '8 days'; DELETE FROM core.proactive_budget;");
// Rechnet mit den Abfragen des gebauten Ablaufs und nimmt dessen Merker wieder zurück.
async function undone<T>(work: () => Promise<T>): Promise<T> {
  const state = await admin.many<JsonObject>('SELECT * FROM core.notification_state');
  const result = await work();
  await runSql(db, 'DELETE FROM core.notification_state; DELETE FROM core.proactive_budget;');
  await admin.many('INSERT INTO core.notification_state SELECT * FROM jsonb_populate_recordset(NULL::core.notification_state, $1::jsonb)', [JSON.stringify(state)]);
  return result;
}

const shippedNudges = () => undone(async () => {
  const flow = 'agent.guide.cron_onboarding_nudge';
  const found = await query(flow, 'Find nudges');
  const messages = [];
  for (const nudge of runCode(builtNodes('core', flow), 'Split nudges', [found])) {
    messages.push(shippedSend('core', flow, 'Send nudge', { 'Split nudges': nudge, 'Load card texts': await query(flow, 'Load card texts', nudge) }));
  }
  return messages;
});

test('onboarding_nudge: je Person in ihrer Sprache wie in n8n, erst Stufe 1, dann die letzte; ein Sendefehler hält die nächste Person nicht auf', async () => {
  await c.setLang(0, 'ko');
  await c.setLang(1, 'en');
  await sectionOpen('finance.onboarding_state', true);
  await sectionOpen('career.onboarding_state', true);
  await daysAgo(20);
  for (const stage of ['core.nudge.stage1', 'core.nudge.stage2']) {
    const want = await shippedNudges();
    assert.deepEqual(want.map((w) => [w.chat, w.buttons[0]![0]![1]]), [[String(OWNER), 'onboarding:finance:accounts'], [String(PARTNER), 'onboarding:career:profile_basics']]);
    assert.ok(want[1]!.text.startsWith(text(stage, 'en').split('{step}')[0]!) && want[1]!.text.includes(`(${text('career.package.name', 'en')})`), want[1]!.text);
    // Die Attrappe zeichnet auch die abgelehnte Nachricht auf.
    await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
    const { sent, ran } = await c.run('core.onboarding_nudge');
    assert.deepEqual([sent, ran], [want, true], stage);
    const again = await c.run('core.onboarding_nudge');
    assert.deepEqual([again.sent, again.ran], [[], true], 'die Stufe ist verbraucht, auch die nicht zugestellte');
    await weekLater();
  }
  assert.deepEqual((await c.run('core.onboarding_nudge')).sent, [], 'nach der letzten ist Ruhe');
});

test('onboarding_nudge: Der Haushalt kommt vor den Bereichen und nur an den Owner, ohne Bereich in Klammern', async () => {
  await sectionOpen('agent.guide_onboarding_state', true);
  await daysAgo(20);
  const want = await shippedNudges();
  const { sent } = await c.run('core.onboarding_nudge');
  for (const table of ['agent.guide_onboarding_state', 'finance.onboarding_state', 'career.onboarding_state']) await sectionOpen(table, false);
  assert.deepEqual(sent, want);
  assert.deepEqual(sent.map((s) => [s.chat, s.text]), [[String(OWNER), text('core.nudge.stage1').replace('{step}', text('core.onboarding.household'))]]);
});

test('resume_nudge: Erinnerung an den Plan-Entwurf wie in n8n mit Thema und Knöpfen; ein Sendefehler verbraucht die Stufe, eine falsche Einstellung meldet genau ein Alarm', async () => {
  const flow = 'agent.advisor.cron_resume_nudge';
  const nodes = builtNodes('core', flow);
  await runSql(db, `INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('finance', 'Kern-Test Plan', 'active', 1);
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version, updated_at, interview_state) VALUES ('finance', 'Kern-Test Entwurf', 'draft', 2, now() - interval '20 days',
      jsonb_build_object('emergency_reserve', jsonb_build_object('saved_at', now() - interval '20 days')));
    INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, updated_at) VALUES ('career', 'kern_erika', 'Kern-Test Beruf', 'draft', 1, now() - interval '20 days');`);
  await c.setLang(0, 'ko');
  // In der ersten Runde warten zwei Entwürfe; ohne die Reihenfolge aus den Manifesten käme career zuerst.
  for (const [stage, broken] of [['core.advisor_resume.stage1_revision', false], ['core.advisor_resume.stage2_revision', true]] as const) {
    const [item, ...more] = runCode(nodes, 'Split reminders', [await undone(() => query(flow, 'Find reminders'))]);
    assert.ok(item && !more.length, stage);
    const message = runCode(nodes, 'Build message', [await query(flow, 'Load texts', { chat_id: item.chat_id!, ui_keys: item.keys! })], { 'Split reminders': [item] })[0]!;
    if (broken) await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
    const { sent, ran } = await c.run('core.resume_nudge');
    assert.deepEqual([sent, ran], [[shippedSend('core', flow, 'Send reminder', { 'Build message': message })], true], stage);
    assert.ok(sent[0]!.text.startsWith(text(stage, 'ko').split('{')[0]!) && sent[0]!.text.includes(text('finance.plan_section.emergency_reserve', 'ko')), sent[0]!.text);
    assert.match(sent[0]!.buttons[0]![0]![1]!, /^plan:resume:finance:\d+$/);
    await admin.many("DELETE FROM agent.advisor_plans WHERE domain = 'career'");
    assert.deepEqual((await c.run('core.resume_nudge')).sent, []);
    await weekLater();
  }
  await c.setConfig('advisor', 'resume_first_days', '14');
  const wrong = await c.run('core.resume_nudge');
  await c.setConfig('advisor', 'resume_first_days', '4');
  assert.deepEqual([wrong.ran, wrong.code, wrong.sent.length, alarms(wrong.sent)], [false, 'write_failed', 1, 1]);
});

// ---- Lebenszeichen ------------------------------------------------------------------------------------------------
interface TextCase { id: string; name: string; owner_lang?: string; tg_fail?: string; seed_sql: string[]; reset_sql: string[]; expect_keys: string[]; expect_sql: { sql: string; expect: string }[] }
const watchCases = (JSON.parse(readFileSync(join(REPO, 'tests/agent/core/cron_text_cases.json'), 'utf8')) as TextCase[]).filter((x) => /^ctw\d+$/.test(x.id));

test('heartbeat_watch: Fälle des n8n-Laufs; genau ein Versuch je Nachricht, ein Sendefehler lässt den Lauf nicht scheitern', async () => {
  assert.equal(watchCases.length, 5);
  for (const x of watchCases) {
    const lang = x.owner_lang ?? 'ko';
    await runSql(db, x.reset_sql.concat(x.seed_sql).join('\n'));
    await c.setLang(0, lang);
    // Bei einem 5xx versuchte es das Senden sonst dreimal.
    if (x.tg_fail) await m.tgSwitch('fail', { method: x.tg_fail, code: 500 });
    const { sent, ran, rows } = await c.run('core.heartbeat_watch');
    assert.deepEqual([ran, sent.length, sent[0]?.chat, sent[0]?.buttons], [true, 1, String(OWNER), []], `${x.id} ${JSON.stringify(rows)}`);
    for (const key of x.expect_keys) for (const part of text(key, lang).split(/\{\w+\}/)) assert.ok(sent[0]!.text.includes(part), `${x.id} ${key}: ${sent[0]!.text}`);
    for (const { sql, expect } of x.expect_sql) assert.equal(String(Object.values((await admin.one(sql))!)[0]), expect, `${x.id} ${sql}`);
  }
  await runSql(db, 'DELETE FROM core.heartbeats; DELETE FROM core.heartbeat_observer;');
});

// ---- Gedächtnis ---------------------------------------------------------------------------------------------------
test('noteProactiveTurn: steht beim Berater und beim Verteiler; ein Fehler beim einen hält den anderen nicht auf und wirft nie', async () => {
  const msg = [{ kind: 'tpl', value: 'core.advisor.drift_title' }];
  for (const memory of ['finance_advisor', 'orchestrator']) await admin.fn('agent.fn_memory_append', { memory, session: '1', user: 'x' });
  const noted = async () => Promise.all(['finance_advisor', 'orchestrator'].map(async (name) =>
    (await admin.many<{ message: string }>(`SELECT message::text FROM agent.${name}_chat_memory WHERE session_id = $1`, [String(OWNER)])).filter((r) => r.message.includes('core.advisor.drift_title')).length));
  for (const [fails, want] of [[false, [1, 1]], [true, [1, 2]]] as const) {
    const write: CronContext['write'] = async (call, params) => { if (fails && !params.via) throw new KernError('run', 'write_failed'); return admin.fn(call.fn, params); };
    await noteProactiveTurn({ write }, { chatId: String(OWNER), agent: 'agent.finance_advisor', msg });
    assert.deepEqual(await noted(), want);
  }
  assert.equal((await admin.many("SELECT 1 FROM agent.orchestrator_chat_memory WHERE message::text LIKE '%Call_agent_finance_advisor_%'")).length > 0, true);
});

test('Schalter aus: Keiner der vier läuft', async () => {
  for (const [name, key] of [['review', 'plan_review'], ['learn_context', 'learn_context'], ['onboarding_nudge', 'onboarding_nudge'], ['resume_nudge', 'advisor_resume']] as const) {
    await c.setConfig('cron_enable', key, 'false');
    const { sent, ran, rows } = await c.run(`core.${name}`);
    assert.deepEqual([sent, ran, rows.find((r) => r.event === 'schedule_skipped')?.fields.reason], [[], false, 'switched_off'], name);
    await c.setConfig('cron_enable', key, 'true');
  }
});
