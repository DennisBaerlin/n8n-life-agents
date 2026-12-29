// Zeitpläne des Grundpakets ohne den Wächter (monitor.test.ts). Maßstab der Nachrichten sind die Knoten der n8n-Abläufe
// (fixtures/shipped/core_crons.json), dazu die Fälle aller Pakete außer den Finanzen (tests/agent/*/cron_text_cases.json, finance_crons.test.ts).
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import learnContext from '../../../packages/core/kern/crons/learn_context.ts';
import morning from '../../../packages/core/kern/crons/morning.ts';
import { probeModel } from '../../../packages/core/kern/lib/llm_probe.ts';
import { noteProactiveTurn } from '../../../packages/core/kern/lib/proactive_note.ts';
import { textAccess } from '../src/card_text.ts';
import { makeErrorNotifier } from '../src/error_notify.ts';
import { netTask, previousReply } from '../src/ingress/net.ts';
import type { TgMessage } from '../src/ingress/types.ts';
import { attachmentTask } from '../src/ingress/update.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, Db, Json, JsonObject, ModelRequest, Queryable, ReadContext } from '../src/types.ts';
import { readList } from './case_runner.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench, TextCase } from './cron_bench.ts';
import { CHILD, freshDb, household, mocks, OWNER, ownModel, PARTNER, REPO, runSql, seedCronLabels, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import { builtNodes, coreValues, evaluate, nodeOf } from './tool_bench.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
let c: CronBench;
let adviceModel: string;
let v: ReturnType<typeof coreValues>;

const SECTIONS = `INSERT INTO finance.onboarding_state (section_key, ord, label, status) VALUES ('accounts', 1, 'Konten', 'completed');
  INSERT INTO career.onboarding_state (section_key, ord, label, person_id, status, for_roles) SELECT 'profile_basics', 1, 'Profil', p, 'completed', '{owner,partner}' FROM unnest(ARRAY['kern_erika', 'kern_lena']) p;`;
// Diese Zeilen legt sonst der Installer aus den Manifesten an.
const REGISTRY = `INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step, own_review_cron, alert_prompt_fn) VALUES
    ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true, false, 'finance.fn_advisor_alert_prompt'),
    ('career', 'career_planning', 'career.fn_advisor_review', 'agent.career_advisor', 'career', true, false, NULL),
    ('estate', 'estate_overview', 'estate.fn_advisor_review', 'agent.estate_advisor', 'estate', false, true, NULL);
  INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('plan_point', 'finance.fn_prompt_answer_account_short', 'finance');
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ('career_planning', 'per_user', 'own_user_only', 'career');
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('onboarding_nudge', 'core', 'person', true), ('advisor_resume', 'core', 'person', true), ('plan_rollout', 'core', 'household', true) ON CONFLICT DO NOTHING;
  UPDATE agent.core_contexts SET managed_by = 'agent' WHERE name = 'family';`;

before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await runSql(db, REGISTRY + SECTIONS);
  // Lena hat eine Lücke im Berufsplan: ein Punkt für Rückblick und Abweichungen.
  await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata) VALUES ('career_planning__kern_lena', 't', NULL, 'lazy', 'x', 'agent', $1::jsonb)`,
    [JSON.stringify({ facts: { target_roles: [{ title: 'Kern-Test Gärtnerin', required_skills: [{ name: 'Kern-Test Baumschnitt', level: 'advanced' }] }] } })]);
  m = await mocks();
  c = cronBench({ db, admin }, m);
  v = coreValues('core_crons', (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d);
  adviceModel = await ownModel(admin, 'advisor_review');
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cron_enable'");
});
after(async () => { await m?.stop(); await drop?.(); v?.check(); });
beforeEach(async () => { await c.reset(); await m.tgSwitch('fail', { method: 'sendMessage', off: 1 }); });

const shippedMorning = (what: string) => v.recorded(`morning: ${what}`, () => c.shippedMorning());

// ---- Rückblick ----------------------------------------------------------------------------------------------------
test('review: Bericht wie in n8n, ohne Ton, je Person mit Namen; setzt nie Merker, ohne Modell geht der fertige Text hinaus, Berater mit eigenem Zeitplan fehlen', async () => {
  const flow = 'agent.advisor.cron_review';
  // Ohne neue Abweichung setzte auch der Weg der täglichen Prüfung keinen Merker.
  assert.notDeepEqual((await admin.one<{ r: JsonObject }>("SELECT core.fn_advisor_review_read('career', 'kern_lena') AS r"))!.r.alerts, []);
  for (const [lang, answer, usable] of [['de', { final: 'Freundlich formuliert.' }, true], ['ko', { final: 'x', http_status: 400 }, false]] as const) {
    await c.setLang(0, lang);
    await m.scenarios([{ match: 'periodic advisor check-in', ...answer }]);
    const want = await v.recorded(`review: ${lang}`, async () => {
      const built = await c.shipped('core', flow, 'Evaluate advisors', 'Build message');
      const lead = (nodeOf(builtNodes('core', flow), 'Phrase message').parameters as unknown as { text: string }).text;
      return { text: String(built.det_text), sent: shippedSend('core', flow, 'Send review', { 'Build message': built }, { message: usable ? answer.final : built.det_text! }), task: evaluate(lead, {}, { $json: built }) };
    });
    assert.ok(want.text.includes('Lena:\n') && want.text.includes('----------'), want.text);
    const { sent, prompts, rows } = await c.run('core.review');
    assert.deepEqual(sent, [{ ...want.sent, silent: true }], lang);
    assert.deepEqual(prompts.map((p) => [p.task, p.model]), [[want.task, adviceModel]]);
    assert.equal(rows.find((r) => /^model_(call|error)$/.test(r.event))!.fields.wf, flow);
    assert.deepEqual(await admin.many('SELECT 1 FROM core.notification_state UNION ALL SELECT 1 FROM core.proactive_budget'), []);
  }
  await admin.many('UPDATE core.advisors SET own_review_cron = true');
  const none = await c.run('core.review');
  await admin.many("UPDATE core.advisors SET own_review_cron = (domain = 'estate')");
  assert.deepEqual([none.ran, none.sent, none.prompts], [true, [], []]);
});

// ---- Fälle der Pakete ---------------------------------------------------------------------------------------------
const casesDir = join(REPO, 'tests', 'agent');
const textCases = readdirSync(casesDir).filter((pkg) => pkg !== 'finance').flatMap((pkg) => readdirSync(join(casesDir, pkg)).filter((f) => /^cron_text_cases(_\w+)?\.json$/.test(f))
  .flatMap((f) => readList<TextCase>(join(casesDir, pkg, f))));
// Genau eine Nachricht, an den Empfänger in seiner Sprache, mit den Sätzen und Knöpfen des Falls.
async function playCase(x: TextCase, bench: CronBench, key: 'core.morning' | 'core.heartbeat_watch'): Promise<void> {
  const [chat, lang] = x.recipient === 'owner' ? [OWNER, x.owner_lang ?? 'ko'] : [PARTNER, 'en'];
  await bench.reset();
  await bench.setLang(0, x.owner_lang ?? 'ko');
  await bench.setLang(1, 'en');
  await bench.inCase(x, async () => {
    const { sent: all, ran, code, rows } = await bench.run(key);
    // Die Fälle kennen nur die zwei Erwachsenen.
    const sent = all.filter((s) => s.chat !== String(CHILD));
    assert.deepEqual([ran, code, sent.map((s) => s.chat)], [true, undefined, [String(chat)]], `${x.id} ${JSON.stringify([sent, rows])}`);
    for (const k of x.expect_keys ?? []) for (const part of text(k, lang).split(/\{\w+\}/)) assert.ok(sent[0]!.text.includes(part), `${x.id} ${k}: ${sent[0]!.text}`);
    const buttons = sent[0]!.buttons.flat();
    if (!x.expect_buttons) assert.deepEqual(buttons, [], x.id);
    for (const k of x.expect_buttons ?? []) assert.ok(buttons.some(([label]) => label === text(k, lang)), `${x.id} ${k}: ${JSON.stringify(buttons)}`);
    for (const start of x.expect_data ?? []) assert.ok(buttons.some(([, data]) => data!.startsWith(start)), `${x.id} ${start}: ${JSON.stringify(buttons)}`);
  });
}
const memoryOf = async (memory: string, part: string): Promise<number> =>
  (await admin.many(`SELECT 1 FROM agent.${memory}_chat_memory WHERE session_id = $1 AND strpos(message::text, $2) > 0`, [String(OWNER), part])).length;

// ---- Lernen -------------------------------------------------------------------------------------------------------
const LEARN = 'agent.guide.cron_learn_context';
// Wie nach einem Zug: Der Verteiler merkt sich die Nachricht, der Spezialist seinen Auftrag, nach einem Wechsel samt der vorigen Antwort (net.ts).
const say = async (said: string | null, chat = OWNER, task = said ?? '') => {
  for (const [memory, user] of [['orchestrator', said], ['guide', task]] as const) if (user !== null) await admin.fn('agent.fn_memory_append', { memory, session: String(chat), user });
};
const SWITCHED = previousReply({ agent: 'agent.monitor', agents: [], reply: 'Kern-Test geheim' }, 'guide');
const watermark = async () => (await admin.one<{ id: number }>("SELECT (SELECT last_seen_id FROM agent.guide_learn_watermark WHERE agent_name = 'guide') = (SELECT max(id) FROM agent.guide_chat_memory WHERE message->>'type' = 'human' AND session_id = $1) AS id", [String(OWNER)]))!.id;
const newest = async () => (await admin.one<{ source_id: number }>('SELECT source_id FROM core.fn_collect_chat_since() ORDER BY agent_name, source_id LIMIT 1'))!.source_id;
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

test('learn_context: Auftrag wie in n8n, speichert nur Vorschläge und schickt nichts; ohne Neues kein Modell', async () => {
  const model = await ownModel(admin, 'learn_context');
  const contexts = () => admin.many('SELECT name, content, metadata FROM agent.core_contexts ORDER BY name');
  const news = 'Kern-Test: Lena heißt jetzt Musterfrau, wir ziehen im Mai um.';
  await say(news, OWNER, news + SWITCHED);
  await say('Kern-Test Nachricht der Partnerin', PARTNER);
  await c.setLang(0, 'ko');
  const [before, source_id] = [await contexts(), await newest()];
  const want = await v.recorded('learn_context: Auftrag', async () => {
    const nodes = builtNodes('core', LEARN);
    const collected = (await admin.one<JsonObject>(nodeOf(nodes, 'Collect chat').parameters.query!.replace(/^=/, '')))!;
    return String(runCode(nodes, 'Build prompt', [{}], { 'Collect chat': [collected] })[0]!.prompt);
  });
  const from = { agent_name: 'guide', source_id };
  await m.scenarios([{ match: 'You extract DURABLE', final: `\`\`\`json\n${JSON.stringify([
    { target_kind: 'fact', context_name: 'family', person_slug: 'kern_lena', field: 'last_name', value: 'Musterfrau', ...from, rationale: 'Kern-Test Grund' },
    { target_kind: 'fact', context_name: 'family', person_slug: 'kern_lena', field: 'citizenship', value: 'deutsch', ...from },
    { target_kind: 'note', context_name: 'family', value: 'Kern-Test Umzug im Mai', ...from }])}\n\`\`\`` }]);

  const { sent, prompts, rows, ran } = await c.run('core.learn_context');
  assert.deepEqual([ran, sent], [true, []], JSON.stringify(rows));
  assert.ok(want.includes('ziehen im Mai um.') && want.includes('ko (한국어)') && !/geheim|Partnerin/.test(want), want);
  assert.deepEqual(prompts.map((p) => [p.task, p.model, p.max_tokens, p.has_system]), [[want, model, 16_000, false]]);
  assert.equal(rows.find((r) => r.event === 'model_call')!.fields.wf, LEARN);

  const stored = await admin.one<{ inserted: JsonObject[] }>("SELECT jsonb_agg(to_jsonb(g) ORDER BY id) AS inserted FROM agent.guide_learn_candidates g WHERE status = 'pending'");
  assert.equal(stored!.inserted.length, 3);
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
  const source_id = await newest();
  const note = (id: Json, value: string): JsonObject => ({ target_kind: 'note', context_name: 'family', value, agent_name: 'guide', source_id: id });
  const { target_kind: _kind, ...kindless } = note(source_id, 'Kern-Test ohne Art');
  await m.scenarios([{ match: 'You extract DURABLE', final: JSON.stringify([...['msg 123', 123.5, 1e20, { a: 1 }, [source_id]].map((id) => note(id, 'Kern-Test kaputt')), kindless, null, note(String(source_id), 'Kern-Test mag Seen')]) }]);
  const { sent, ran, code } = await c.run('core.learn_context');
  assert.deepEqual([ran, code, sent, await watermark(), (await proposals()).map((p) => p.proposed_value)], [true, undefined, [], true, ['Kern-Test mag Seen']]);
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

// ---- Morgen-Nachricht ---------------------------------------------------------------------------------------------
const daysAgo = async (days: number) => {
  for (const table of ['agent.guide_onboarding_state', 'finance.onboarding_state', 'career.onboarding_state']) await admin.many(`UPDATE ${table} SET status_changed_at = now() - make_interval(days => $1)`, [days]);
};
const sectionOpen = (table: string, open: boolean) => admin.many(`UPDATE ${table} SET status = $1`, [open ? 'unknown' : 'completed']);
// Als wäre der letzte Lauf so lange her.
const later = (days: number) => runSql(db, `UPDATE core.notification_state SET last_fired_at = last_fired_at - interval '${days} days'; DELETE FROM core.notification_state WHERE source = 'morning'; DELETE FROM core.proactive_budget;`);

test('morning: je Person eine Nachricht in ihrer Sprache wie in n8n; nicht angekommen gilt nicht als gesagt und kommt am nächsten Tag, heute gibt es keinen zweiten Versuch', async () => {
  await c.setLang(0, 'ko');
  await c.setLang(1, 'en');
  await sectionOpen('finance.onboarding_state', true);
  await sectionOpen('career.onboarding_state', true);
  await daysAgo(20);
  const both = await shippedMorning('beide Personen');
  assert.deepEqual(both.map((w) => [w.chat, w.buttons[0]![0]![1]]), [[String(OWNER), 'onboarding:finance:accounts'], [String(PARTNER), 'onboarding:career:profile_basics']]);
  assert.ok(both[1]!.text.startsWith(text('core.nudge.stage1', 'en').split('{step}')[0]!), both[1]!.text);
  // Die Attrappe zeichnet auch die abgelehnte Nachricht auf.
  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  const first = await c.run('core.morning');
  assert.deepEqual([first.sent, first.ran], [both, true]);
  assert.deepEqual([(await c.latches('onboarding_nudge')).length, (await c.run('core.morning')).sent], [1, []]);

  await later(1);
  const again = await shippedMorning('am nächsten Tag');
  assert.deepEqual(again, [both[0]]);
  assert.deepEqual((await c.run('core.morning')).sent, again);

  await later(8);
  const last = await shippedMorning('letzte Stufe');
  assert.deepEqual([last.length, last[1]!.text.startsWith(text('core.nudge.stage2', 'en').split('{step}')[0]!)], [2, true]);
  assert.deepEqual((await c.run('core.morning')).sent, last);
  await later(8);
  assert.deepEqual((await c.run('core.morning')).sent, [], 'nach der letzten Stufe ist Ruhe');
});

test('morning: Ein angefangener Plan geht der Einrichtung vor; eine kaputte Quelle hält die anderen nicht auf und meldet sich genau einmal', async () => {
  await runSql(db, `INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('finance', 'Kern-Test Plan', 'active', 1);
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version, updated_at, interview_state) VALUES ('finance', 'Kern-Test Entwurf', 'draft', 2, now() - interval '20 days',
      jsonb_build_object('emergency_reserve', jsonb_build_object('saved_at', now() - interval '20 days')));`);
  await sectionOpen('career.onboarding_state', true);
  await daysAgo(20);
  const want = await shippedMorning('angefangener Plan');
  assert.deepEqual(want.map((w) => [w.chat, w.buttons[0]![0]![1]!.replace(/\d+$/, 'n')]), [[String(OWNER), 'plan:resume:finance:n'], [String(PARTNER), 'onboarding:career:profile_basics']]);
  assert.deepEqual((await c.run('core.morning')).sent, want);

  await runSql(db, 'DELETE FROM core.notification_state; DELETE FROM core.proactive_budget;');
  await c.setConfig('advisor', 'resume_first_days', '14');
  const one = await shippedMorning('eine Quelle kaputt');
  const broken = await c.run('core.morning');
  const quiet = await c.run('core.morning');
  await c.setConfig('advisor', 'resume_first_days', '4');
  await admin.many("DELETE FROM agent.advisor_plans WHERE domain = 'finance'");
  await sectionOpen('career.onboarding_state', false);
  // Die Morgen-Nachricht kann ihre eigene Störung nicht melden: Die geht sofort hinaus.
  assert.deepEqual([one.length, broken.sent.slice(0, 1), broken.code, broken.sent.length, broken.sent[1]?.buttons, broken.alarms], [1, one, 'morning_source_failed', 2, [], []]);
  assert.deepEqual(broken.rows.filter((r) => r.event === 'db_error' && r.fields.code === 'morning_source_failed').map((r) => r.fields.where), ['core (plan)']);
  assert.deepEqual([quiet.sent, quiet.ran], [[], true]);
});

test('morning: Eine Frage gilt nur als gesagt, wenn genau sie hinausging; angehalten wird vor der nächsten Person', async () => {
  for (const [how, shown, want] of [['due', '12', true], ['due', '13', false], ['answered', '12', false]] as const) {
    const stop = new AbortController();
    const done: Json[] = [];
    const asked: unknown[] = [];
    const ctx = {
      signal: stop.signal, log: () => {}, db: { as: () => ({ one: async () => ({ how }) }) },
      duePrompt: async (...a: unknown[]) => { asked.push(a); return { sent: true, prompt_id: shown }; },
      write: async ({ fn }: { fn: string }, params: JsonObject) => { if (fn !== 'core.fn_morning_claim') done.push(params.sent!); return { items: [{ chat_id: '7', prompt_id: 12, latches: [] }], errors: [] }; },
    } as unknown as CronContext;
    await morning.run(ctx);
    stop.abort();
    await assert.rejects(morning.run(ctx));
    assert.deepEqual([done, asked], [[want], how === 'due' ? [['7', 'morning']] : []], `${how} ${shown}`);
  }
});

test('morning: Der nächste Schritt zum Plan kommt für sich allein mit Fußzeile; nicht angekommen gilt nicht als gesagt', async () => {
  await sectionOpen('finance.onboarding_state', false);
  await sectionOpen('career.onboarding_state', false);
  await c.setLang(1, 'en');
  await runSql(db, `DELETE FROM agent.advisor_plans; INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version) VALUES ('career', 'kern_lena', 'Kern-Test Beruf', 'active', 1);
    INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text) VALUES ('career', 'career', 'kern_lena', 'goals', 'other', 'Kern-Test Eintrag');`);
  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  const failed = await c.run('core.morning');
  assert.deepEqual([failed.sent.map((s) => s.chat), failed.ran, await c.latches('plan_rollout')], [[String(PARTNER)], true, []]);
  await later(1);
  const { sent, ran } = await c.run('core.morning');
  assert.deepEqual([sent, ran], [failed.sent, true]);
  assert.ok(sent[0]!.text.endsWith(`\n\n${text('core.morning.footer', 'en')}`) && sent[0]!.buttons.length > 0, sent[0]!.text);
  await later(1);
  assert.deepEqual((await c.run('core.morning')).sent, [], 'angekommen kommt er nicht noch einmal');
  await runSql(db, 'DELETE FROM agent.handoff_tasks; DELETE FROM agent.advisor_plans;');
});

test('morning: Eine gemerkte Störung steht dort wie in n8n', async () => {
  const alert = makeErrorNotifier({ db, tg: { sendText: () => assert.fail('sofort gesendet') } as unknown as CronContext['tg'], log: () => {}, ownerChatId: String(OWNER), timeZone: 'Europe/Berlin' });
  await alert('cron kern.test', new KernError('http', 'http_timeout'));
  // Die Uhrzeit ist die dieses Laufs.
  const timeless = <T extends { text: string }>(messages: T[]): T[] => messages.map((x) => ({ ...x, text: x.text.replace(/\b\d\d:\d\d\b/, 'hh:mm') }));
  const want = await v.recorded('morning: gemerkte Störung', async () => timeless(await c.shippedMorning()));
  assert.deepEqual([want.length, want[0]?.chat, want[0]?.text.includes(text('core.note.error_head'))], [1, String(OWNER), true], JSON.stringify(want));
  assert.deepEqual(timeless((await c.run('core.morning')).sent), want);
});

test('morning: jede Sache für sich allein, mit den Sätzen und Knöpfen ihres Falls', async () => {
  // Eigene Datenbank: Was die Tests davor offen lassen, stünde sonst mit in der Nachricht.
  const own = await freshDb();
  try {
    await household(own.admin);
    for (const pkg of ['core', 'finance', 'career', 'estate']) await seedCronLabels(own.admin, pkg);
    // Ein geltender Plan, ohne seine nächsten Schritte, eine fertige Vorsorge-Einrichtung und ein Depot, auf das ein Sparziel zeigt.
    await runSql(own.db, `${REGISTRY}${SECTIONS}
      UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'plan_rollout';
      INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('finance', 'Kern-Test Plan', 'active', 1);
      INSERT INTO estate.onboarding_state (section_key, ord, label, status) VALUES ('documents', 1, 'Dokumente', 'completed');
      WITH cash AS (INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('Testbroker Cash', 'cash', 'EUR', 'active') RETURNING id)
      INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) SELECT 'Testbroker Depot', 'stocks_depot', 'EUR', 'active', id FROM cash;`);
    const bench = cronBench(own, m);
    for (const x of textCases.filter((one) => one.workflow === 'core.cron_morning')) {
      await bench.setConfig('cron_enable', 'drift_check', String(x.cron_enable === 'drift_check'));
      await playCase(x, bench, 'core.morning');
    }
  } finally { await own.drop(); }
});

test('kein Fall ohne Lauf: jeder nennt einen Zeitplan, den ein Test hier spielt', () => {
  assert.deepEqual(textCases.filter((x) => !['core.cron_morning', 'core.cron_heartbeat_watch'].includes(x.workflow ?? '')).map((x) => x.id), []);
});

// ---- Lebenszeichen ------------------------------------------------------------------------------------------------
test('heartbeat_watch: Fälle des n8n-Laufs; genau ein Versuch je Nachricht, ein Sendefehler lässt den Lauf nicht scheitern', async () => {
  const cases = textCases.filter((x) => x.workflow === 'core.cron_heartbeat_watch');
  assert.equal(cases.length, 5);
  for (const x of cases) {
    // Bei einem 5xx versuchte es das Senden sonst dreimal.
    if (x.tg_fail) await m.tgSwitch('fail', { method: x.tg_fail, code: 500 });
    await playCase(x, c, 'core.heartbeat_watch');
  }
});

test('Außerhalb des Fensters kommt ein Zeitplan ohne Ton', async () => {
  const [from, until] = new Date().getUTCHours() < 12 ? ['21', '22'] : ['3', '4'];
  await c.setConfig('general', 'reminders_from', from);
  await c.setConfig('general', 'reminders_until', until);
  await m.scenarios([{ match: 'ping', final: 'o' }]);
  await pause('-1 minute');
  const { sent } = await c.run('core.llm_probe');
  assert.deepEqual([sent.length > 0, sent.every((s) => s.silent)], [true, true]);
});

// ---- Nachschau in der KI-Pause ------------------------------------------------------------------------------------
async function pause(next: string): Promise<string> {
  await runSql(db, 'DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;');
  const { id } = (await admin.one<{ id: string }>("INSERT INTO core.llm_incidents (kind, next_probe_at) VALUES ('spend_limit', now() + $1::interval) RETURNING id::text", [next]))!;
  await admin.many(`INSERT INTO agent.llm_held_messages (update_id, incident_id, chat_id, from_id, message_id, kind, payload, sent_at) VALUES (1, $1, $2, $2, 1, 'text', '{"message":{"text":"Kern-Test Frage"}}', now())`, [id, PARTNER]);
  return id;
}
const incident = () => admin.one<JsonObject>('SELECT closed_at IS NULL AS open, probe_step, next_probe_at > now() AS later FROM core.llm_incidents');

test('llm_probe: Ohne fällige Pause keine Anfrage; eine Antwort, auch abgeschnitten, beendet sie, und jede Nachricht geht für sich hinaus', async (t) => {
  const provider = await startRecorder(m.modelUrl);
  t.after(() => provider.stop());
  const bench = cronBench({ db, admin }, { ...m, modelUrl: provider.url });
  const model = await ownModel(admin, 'orchestrator');
  await m.scenarios([{ match: 'ping', final: 'o', stop_reason: 'max_tokens' }]);
  await pause('5 minutes');
  const early = await bench.run('core.llm_probe');
  assert.deepEqual([early.ran, early.sent, provider.calls], [true, [], []]);

  const id = await pause('-1 minute');
  // Die Attrappe zeichnet auch die abgelehnte Nachricht auf.
  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  const { sent, ran, code } = await bench.run('core.llm_probe');
  assert.deepEqual([ran, code, sent.map((s) => [s.chat, s.buttons.flat().map(([, data]) => data)])], [true, undefined, [[String(PARTNER), [`llm:replay:${id}`, `llm:drop:${id}`]], [String(OWNER), []]]]);
  assert.equal((await incident())!.open, false);
  const { body } = provider.calls[0]!;
  assert.deepEqual([provider.calls.length, body.model, body.max_tokens, body.thinking, body.output_config, body.messages], [1, model, 1, undefined, { effort: 'low' }, [{ role: 'user', content: 'ping' }]]);
});

test('llm_probe: Antwortet das Modell nicht, bleibt der Zeitplan still und plant neu; nach dem Knopf kommt „noch gesperrt“, auch vor der Zeit', async (t) => {
  const real = AbortSignal.timeout.bind(AbortSignal);
  t.mock.method(AbortSignal, 'timeout', (ms: number) => real(ms === 30_000 ? 1_000 : ms));
  for (const answer of [{ final: 'x', http_status: 400 }, { final: 'x', delay_ms: 5_000 }]) {
    await pause('-1 minute');
    await m.scenarios([{ match: 'ping', ...answer }]);
    const { sent, ran, code } = await c.run('core.llm_probe');
    assert.deepEqual([sent, ran, code, await incident()], [[], true, undefined, { open: true, probe_step: 1, later: true }], JSON.stringify(answer));
  }
  const id = await pause('5 minutes');
  const said: unknown[] = [];
  const tg = { sendText: async (...message: unknown[]) => { said.push(message); return [1]; } } as unknown as CronContext['tg'];
  await probeModel({ db, tg, model: { create: async () => { throw new KernError('model', 'overloaded'); } } }, 'button');
  assert.deepEqual(said, [[String(OWNER), text('core.llm_pause.still_blocked'), { buttons: [[{ text: text('core.llm_pause.btn_check_again'), data: `llm:check:${id}` }]], unasked: true }]]);
});

test('llm_probe: Bei vollem Nachrichten-Budget kommt die Entwarnung trotzdem, und sie verbraucht keinen Platz', async () => {
  await runSql(db, `DELETE FROM core.proactive_budget; INSERT INTO core.proactive_budget (person_id, day, slot, class)
    SELECT p, core.fn_today(), 'kern_test_' || n, 'normal' FROM unnest(ARRAY['kern_erika', 'kern_lena']) p, generate_series(1, core.fn_config_require('core', 'general', 'proactive_daily_max')::int) n`);
  const budget = () => admin.many('SELECT person_id, day::text, slot, class FROM core.proactive_budget ORDER BY 1, 2, 3');
  const before = await budget();
  assert.deepEqual(await admin.many("SELECT p, core.fn_proactive_has_room(p, 'llm_probe') AS room FROM unnest(ARRAY['kern_erika', 'kern_lena']) p"), [{ p: 'kern_erika', room: false }, { p: 'kern_lena', room: false }]);
  await m.scenarios([{ match: 'ping', final: 'o' }]);
  await pause('-1 minute');
  const { sent, code } = await c.run('core.llm_probe');
  assert.deepEqual([code, sent.map((s) => s.chat)], [undefined, [String(PARTNER), String(OWNER)]]);
  assert.deepEqual([(await incident())!.open, await budget()], [false, before]);
  await runSql(db, 'DELETE FROM core.proactive_budget; DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;');
});

test('llm_probe: Endet der Lauf während der Anfrage, zählt das nicht als Antwort des Anbieters', async () => {
  await pause('-1 minute');
  const run = new AbortController();
  const model = { create: async (): Promise<never> => { run.abort(new KernError('run', 'stopped')); throw run.signal.reason; } };
  await assert.rejects(probeModel({ db, tg: {} as CronContext['tg'], model, signal: run.signal }, 'cron'), { code: 'stopped' });
  assert.equal((await incident())!.probe_step, 0);
  await runSql(db, 'DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;');
});

// ---- Gedächtnis ---------------------------------------------------------------------------------------------------
test('noteProactiveTurn: steht beim Berater und beim Verteiler; ein Fehler beim einen hält den anderen nicht auf und wirft nie', async () => {
  const msg = [{ kind: 'tpl', value: 'core.advisor.drift_title' }];
  for (const memory of ['finance_advisor', 'orchestrator']) {
    await admin.fn('agent.fn_memory_append', { memory, session: '1', user: 'x' });
    await admin.many(`DELETE FROM agent.${memory}_chat_memory`);
  }
  const noted = async () => Promise.all(['finance_advisor', 'orchestrator'].map(async (name) =>
    (await admin.many<{ message: string }>(`SELECT message::text FROM agent.${name}_chat_memory WHERE session_id = $1`, [String(OWNER)])).filter((r) => r.message.includes('core.advisor.drift_title')).length));
  for (const [fails, want] of [[false, [1, 1]], [true, [1, 2]]] as const) {
    const write: CronContext['write'] = async (call, params) => { if (fails && !params.via) throw new KernError('run', 'write_failed'); return admin.fn(call.fn, params); };
    await noteProactiveTurn({ write }, { chatId: String(OWNER), agent: 'agent.finance_advisor', msg });
    assert.deepEqual(await noted(), want);
  }
  assert.equal((await admin.many("SELECT 1 FROM agent.orchestrator_chat_memory WHERE message::text LIKE '%Call_agent_finance_advisor_%'")).length > 0, true);
});

test('Schalter aus: Keiner läuft', async () => {
  for (const [name, key] of [['review', 'plan_review'], ['learn_context', 'learn_context']] as const) {
    await c.setConfig('cron_enable', key, 'false');
    const { sent, ran, rows } = await c.run(`core.${name}`);
    assert.deepEqual([sent, ran, rows.find((r) => r.event === 'schedule_skipped')?.fields.reason], [[], false, 'switched_off'], name);
    await c.setConfig('cron_enable', key, 'true');
  }
});
