// Zwillings-Probe der festen Menüs: Dieselbe Datenbank füttert die gebauten n8n-Abläufe (ihre eigenen Abfragen, Code- und Sende-Knoten)
// und die Fassung im Kern; verglichen werden Text, Knöpfe und Empfänger.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { makeRenderer, textAccess } from '../src/card_text.ts';
import { makeIngress } from '../src/ingress/ingress.ts';
import type { IngressParts } from '../src/ingress/ingress.ts';
import { costMessage, sendCost } from '../src/ingress/menus/cost.ts';
import type { CostReport } from '../src/ingress/menus/cost.ts';
import { sendLanguagePicker } from '../src/ingress/menus/language.ts';
import type { Menu } from '../src/ingress/menus/menu.ts';
import { onboardingMenu, sendOnboarding } from '../src/ingress/menus/onboarding.ts';
import type { DoneArea, OnboardingState } from '../src/ingress/menus/onboarding.ts';
import { sendPersonaPicker } from '../src/ingress/menus/persona.ts';
import { sendReminders } from '../src/ingress/menus/reminders.ts';
import { rolloutNext } from '../src/ingress/menus/rollout.ts';
import type { RolloutDeps } from '../src/ingress/menus/rollout.ts';
import { sharePlan } from '../src/ingress/menus/share_plan.ts';
import type { Turn } from '../src/ingress/turn.ts';
import { KernError } from '../src/types.ts';
import type { Db, FnName, Json, JsonObject, Queryable, Renderer, Sender, TelegramOut } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import { CHILD, collectLog, commandIngress, freshDb, household, OWNER, PARTNER, REPO, runSql, seedRegistries, STRANGER, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { builtNodes, evaluate, nodeOf } from './tool_bench.ts';
import type { Items } from './tool_bench.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let bench: ReturnType<typeof cronBench>;

const LANGS = [['de', 'de-DE'], ['en', 'en-GB'], ['ko', 'ko-KR']] as const;
const PARTNER_2 = 900504;

before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await admin.many(`UPDATE agent.core_contexts SET metadata = jsonb_set(jsonb_set(metadata, '{facts,persons,1,language}', '"en"'), '{facts,persons,3}', $1::jsonb) WHERE name = 'family'`,
    [JSON.stringify({ person_id: 'kern_tom', first_name: 'Tom', last_name: 'Beispiel', role: 'partner', birth_date: '1984-01-02', telegram_user_id: PARTNER_2, language: 'de', persona: 'butler', as_of: '2026-06-11' })]);
  for (const pkg of ['core', 'finance', 'career', 'estate']) {
    await seedRegistries(admin, pkg);
    // Wie _seed_cron_labels (provisioning/lib/seed_data.sh).
    const { cron_labels } = JSON.parse(readFileSync(join(REPO, 'packages', pkg, 'manifest.json'), 'utf8')) as { cron_labels: JsonObject };
    await admin.many(`INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory)
      SELECT k, $1, 'household', true, false FROM jsonb_array_elements_text($2::jsonb->'list') k
      UNION ALL SELECT k, $1, 'household', true, true FROM jsonb_array_elements_text($2::jsonb->'mandatory') k
      UNION ALL SELECT k, $1, 'person', (v->>'default_enabled')::boolean, false FROM jsonb_each($2::jsonb->'person') e(k, v) WHERE k <> '_comment'`, [pkg, JSON.stringify(cron_labels)]);
  }
  await admin.many("UPDATE core.advisors SET readiness_fn = 'finance.fn_plan_readiness', gaps_fn = 'finance.fn_plan_gap_count' WHERE domain = 'finance'");
  bench = cronBench({ db, admin }, undefined as unknown as Mocks);
});
after(async () => { await drop?.(); });

interface Out { chat: string; text: string; buttons: (string | undefined)[][][] }
const flat = (m: Menu): Pick<Out, 'text' | 'buttons'> => ({ text: m.text, buttons: m.buttons.map((row) => row.map((b) => [b.text, b.data])) });

// blocked: Chats, die nichts annehmen. host ersetzt einzelne Lesewege.
function menus(o: { blocked?: number[]; host?: (real: Queryable) => Partial<Queryable>; handoffPicture?: RolloutDeps['handoffPicture'] } = {}) {
  const sent: Out[] = [];
  const calls: { fn: string; params: JsonObject }[] = [];
  const { log, rows } = collectLog();
  const real = db.as('host');
  const host: Queryable = { many: (...a) => real.many(...a), one: (...a) => real.one(...a), fn: (fn, params) => { calls.push({ fn, params }); return real.fn(fn, params); }, ...o.host?.(real) };
  const tg = { sendText: async (chat: string, body: string, { buttons = [] }: { buttons?: Menu['buttons'] } = {}) => {
    if (o.blocked?.includes(Number(chat))) throw new KernError('telegram', 'tg_403');
    sent.push({ chat, ...flat({ text: body, buttons }) });
    return [1];
  } } as unknown as TelegramOut;
  const d: RolloutDeps = { db: { ...db, as: (role) => { assert.equal(role, 'host'); return host; } }, tg, log, texts: textAccess(real).texts, handoffPicture: o.handoffPicture };
  return { d, sent, calls, rows };
}
const failing = (match: string) => (real: Queryable): Partial<Queryable> => ({
  one: (sql, params) => (sql.includes(match) ? Promise.reject(new KernError('db', 'db_unreachable')) : real.one(sql, params)),
  fn: (name, params) => (name.includes(match) ? Promise.reject(new KernError('db', 'db_unreachable')) : real.fn(name, params)),
});

// Die eigene Abfrage eines gebauten Knotens mit seinen eigenen Werten.
async function query(flow: string, node: string, items: Items, $json: JsonObject = {}): Promise<JsonObject> {
  const p = nodeOf(builtNodes('core', flow), node).parameters;
  return (await admin.one<JsonObject>(p.query!.replace(/^=/, ''), [evaluate(p.options!.queryReplacement!, items, { $json })]))!;
}
const pick = ({ chat, text: body, buttons }: Out): Out => ({ chat, text: body, buttons });

// ---- Einrichtung --------------------------------------------------------------------------------------------------
const ONBOARDING = 'core.sub_send_onboarding_menu';
function shippedOnboarding(row: JsonObject, start: JsonObject): Out {
  const [built] = runCode(builtNodes('core', ONBOARDING), 'Build menu', [row], { Start: [start] });
  return pick(shippedSend('core', ONBOARDING, built!.area ? `Send area ${String(built!.area)}` : 'Send overview', { Start: start, 'Build menu': built! }, built));
}

test('onboarding: die reine Bau-Funktion ist der Zwilling des gebauten Textes, über Rolle, Stand, Pakete, Plan, Bereich und Fertig-Karte', async () => {
  const keys = (await admin.many<{ key: string }>("SELECT key FROM core.ui_texts WHERE lang = 'en'")).map((r) => r.key);
  const catalogs = await Promise.all(LANGS.map(async ([lang, locale]): Promise<{ t: Record<string, string>; r: Renderer }> => {
    const t = (await admin.one<{ t: Record<string, string> }>('SELECT core.fn_ui_texts($1, $2::text[]) AS t', [lang, keys]))!.t;
    return { t, r: makeRenderer({ lang, locale, t }, {}) };
  }));
  const seeded = (await admin.one<{ r: OnboardingState['overview'] }>('SELECT core.fn_onboarding_overview($1) AS r', [String(OWNER)]))!.r.sections!;
  assert.ok(seeded.length > 10 && seeded.some((s) => s.per_user) && seeded.some((s) => !s.per_user));
  const done: Record<string, (s: { package: string; key: string }, i: number) => string> = {
    nothing: () => 'unknown', core: (s) => (s.package === 'core' ? 'completed' : 'unknown'),
    mixed: (s, i) => (s.package === 'core' ? 'completed' : ['completed', 'skipped', 'unknown'][i % 3]!),
    gates: (s) => (['emergency_reserve', 'monthly_check'].includes(s.key) ? 'unknown' : 'completed'), all: (_s, i) => (i % 4 ? 'completed' : 'skipped'),
  };
  const views: OnboardingState['overview'][] = [{}];
  for (const role of ['owner', 'partner', 'child', null]) for (const status of Object.values(done)) for (const active of [['finance', 'career', 'estate'], ['career']]) {
    views.push({ ok: true, viewer_role: role, active_packages: active, sections: seeded.map((s, i) => ({ ...s, status: status(s, i), for_roles: s.per_user && i % 2 ? ['owner', 'partner'] : null })) });
  }
  const plan = (domain: string, state: string, more: JsonObject = {}): OnboardingState['plans'][number] =>
    ({ domain, state, open: 0, part: null, parts_total: null, handoffs_open: 0, ready: true, missing: [], can_write: true, ...more }) as OnboardingState['plans'][number];
  const plans: OnboardingState['plans'][] = [
    [], [plan('finance', 'none'), plan('career', 'draft', { part: 2, parts_total: 5 })], [plan('finance', 'draft', { parts_total: 5 }), plan('career', 'complete')],
    [plan('finance', 'gaps', { open: 3 }), plan('career', 'none')], [plan('finance', 'enter', { handoffs_open: 1 })], [plan('finance', 'enter', { handoffs_open: 4 }), plan('career', 'none', { can_write: false })],
    [plan('finance', 'none', { ready: false, missing: [{ key: 'income', section: 'liabilities' }, { key: 'nameless', section: 'goals' }] })], [plan('finance', 'none', { ready: false, missing: [{ key: 'nameless', section: 'gone' }] })], [plan('finance', 'none', { ready: false, missing: [{ key: 'expenses', section: 'liabilities' }] })],
    [plan('finance', 'complete', { can_write: false }), plan('career', 'complete', { can_write: false })],
  ];
  const steps: OnboardingState['step'][] = [
    {}, { ok: true, kind: 'section', button: 'Weiter', data: 'onboarding:finance:accounts', example: 'Was steht an?' }, { ok: true, kind: 'plan', domain: 'finance', button: 'Plan', data: 'plan:finance' },
    { ok: true, kind: 'plan', domain: 'career' }, { ok: true, kind: 'none', example: null },
  ];
  const targets: [string | undefined, DoneArea | undefined][] = [
    [undefined, undefined], ['finance', undefined], ['estate', undefined], ['career', undefined], ['gone', undefined],
    [undefined, { area: 'finance', mode: 'done' }], [undefined, { area: 'core', mode: 'skipped' }], [undefined, { area: 'career', mode: 'all' }],
  ];
  const texts = new Set<string>();
  let n = 0;
  for (const overview of views) for (const rows of plans) for (const [area, card] of targets) {
    // Schritt und Sprache wechseln mit; teilerfremde Längen bringen jedes Paar zusammen.
    const step = steps[n % 5]!;
    const { t, r } = catalogs[n++ % 3]!;
    const mine = flat(onboardingMenu({ overview, plans: rows, step }, r, area, card));
    const theirs = shippedOnboarding({ overview, plans: rows, step, example: step.example ?? null, t } as unknown as JsonObject, { chat_id: String(OWNER), area: area ?? '', done_area: card?.area ?? '', done_mode: card?.mode ?? '' });
    assert.deepEqual(mine, { text: theirs.text, buttons: theirs.buttons }, JSON.stringify({ overview: { ...overview, sections: overview.sections?.map((s) => s.status).join() }, rows, step, area, card }));
    texts.add(mine.text);
  }
  assert.ok(texts.size > 500, `nur ${texts.size} verschiedene Texte`);
});

test('onboarding: der Sender liest dieselben Stände, je Betrachter und Sprache; ein Lesefehler lässt alles offen, statt das Menü zu verhindern', async () => {
  await admin.many("UPDATE finance.onboarding_state SET status = 'completed' WHERE section_key NOT IN ('goals', 'monthly_check')");
  for (const [chat, areas] of [[OWNER, ['', 'finance', 'career', 'estate']], [PARTNER, ['', 'finance', 'career']], [CHILD, ['']], [STRANGER, ['']], [-100123, ['']]] as const) {
    for (const area of areas) {
      const { d, sent } = menus();
      await sendOnboarding(d, String(chat), area);
      const start = { chat_id: String(chat), area, done_area: '', done_mode: '' };
      const row = await query(ONBOARDING, 'Read onboarding status', { Start: start });
      assert.deepEqual(sent, [shippedOnboarding(row, start)], `${chat} ${area}`);
    }
  }
  const { d, sent, rows } = menus({ host: (real) => ({ ...failing('fn_onboarding_overview')(real), fn: () => Promise.reject(new KernError('db', 'db_unreachable')) }) });
  await sendOnboarding(d, String(OWNER));
  assert.ok(sent[0]!.text.includes(text('core.onboarding.menu.tap_next')) && !sent[0]!.text.includes('✅'));
  assert.deepEqual(rows.map((r) => r.fields.where).sort(), ['menu_onboarding_overview', 'menu_onboarding_step']);
});

test('onboarding: Die Antwort eines Laufs erreicht das Menü mit der Kopfzeile eines fertigen Bereichs', async () => {
  const { d, sent } = menus();
  const base = { ...d, painterUrl: 'http://127.0.0.1:1' } as unknown as Parameters<typeof makeIngress>[0];
  const parts = { ...commandIngress({}), finishTurn: async (_t, _o, _x, deps) => {
    assert.equal(deps.painterUrl, base.painterUrl);
    await deps.menus.onboarding(String(OWNER), undefined, { area: 'finance', mode: 'done' });
  } } satisfies IngressParts;
  await makeIngress(base, parts).finishTurn({} as Turn, { kind: 'done', output: '', steps: [] }, { runId: '', sender: {} as Sender });
  assert.ok(sent[0]!.text.startsWith(text('core.onboarding.menu.done_area').replace('{area}', text('finance.package.name'))), sent[0]!.text);
});

// ---- Erinnerungen -------------------------------------------------------------------------------------------------
test('reminders: Zwilling je Betrachter mit Zeitplan-Texten, Pause, Pflicht und fehlendem Paket; Lesefehler ohne Knöpfe, fehlende Einstellung laut', async () => {
  const flow = 'core.sub_send_reminders_menu';
  const shipped = async (chat: number, failed = false): Promise<Out> => {
    const start = { chat_id: String(chat) };
    const items = { Start: start, 'Read texts': await query(flow, 'Read texts', { Start: start }) };
    const [built] = runCode(builtNodes('core', flow), 'Build menu', [failed ? {} : await query(flow, 'Read reminders', items)], { Start: [start], 'Read texts': [items['Read texts']] });
    if (failed) return { chat: String(chat), text: String(built!.text), buttons: [] };
    return pick(shippedSend('core', flow, built!.owner ? 'Send owner menu' : 'Send member menu', { ...items, 'Build menu': built! }, built));
  };
  const plans = ['5 8 * * *', '30 7 * * 1-5', '0 9 1,15 * *', '0 9 2 1,4,7,10 *', '*/5 * * * *', '0 9 1 2 *', '0 9 * * 6', '0 9 * 3 *', '0 9 1 * 1'];
  const crons = await admin.many<{ key: string }>("SELECT c.key FROM core.config c JOIN core.cron_labels l ON l.cron_key = c.key WHERE c.category = 'schedule' ORDER BY l.scope DESC, c.key");
  for (const [i, { key }] of crons.entries()) await bench.setConfig('schedule', key, plans[i % plans.length]!);
  await bench.setConfig('cron_enable', 'remind_loan_end', 'false');
  await admin.many("UPDATE core.package_registry SET status = 'inactive' WHERE package = 'career'");
  await admin.many("INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('kern_lena', core.fn_today() + 3)");
  for (const chat of [OWNER, PARTNER, PARTNER_2, STRANGER]) {
    const { d, sent } = menus();
    await sendReminders(d, String(chat));
    assert.deepEqual(sent, [await shipped(chat)], String(chat));
  }
  await admin.many("UPDATE core.package_registry SET status = 'active' WHERE package = 'career'");

  const broken = menus({ host: failing('fn_reminders_overview') });
  await sendReminders(broken.d, String(PARTNER));
  assert.deepEqual(broken.sent, [await shipped(PARTNER, true)]);
  const missing = menus({ host: failing('fn_config_require') });
  await assert.rejects(sendReminders(missing.d, String(OWNER)), { code: 'db_unreachable' });
  assert.deepEqual(missing.sent, []);
});

// ---- Auswahlen ----------------------------------------------------------------------------------------------------
test('language, persona: Zwilling je Empfänger und Person, mit Vorschlag, unbekannter Person und jetziger Persönlichkeit', async () => {
  for (const p of [
    { personId: 'kern_lena', chatId: String(PARTNER), mode: 'self' as const, suggest: 'en' }, { personId: 'kern_lena', chatId: String(PARTNER), mode: 'self' as const },
    { personId: 'kern_lena', chatId: String(OWNER), mode: 'other' as const, suggest: 'en' }, { personId: 'kern_nobody', chatId: String(PARTNER), mode: 'other' as const },
  ]) {
    const { d, sent } = menus();
    await sendLanguagePicker(d, p);
    const Start = { person_id: p.personId, chat_id: p.chatId, mode: p.mode, suggest: p.suggest ?? '' };
    const row = await query('core.sub_send_language_picker', 'Load picker text', { Start });
    assert.deepEqual(sent, [pick(shippedSend('core', 'core.sub_send_language_picker', 'Send language picker', { Start }, row))]);
  }
  for (const [personId, chat] of [['kern_erika', OWNER], ['kern_lena', PARTNER], ['kern_tom', PARTNER_2]] as const) {
    const { d, sent } = menus();
    await sendPersonaPicker(d, personId, String(chat));
    const Start = { person_id: personId, chat_id: String(chat) };
    const row = await query('core.sub_send_persona_picker', 'Load picker text', { Start });
    assert.deepEqual(sent, [pick(shippedSend('core', 'core.sub_send_persona_picker', 'Send persona picker', { Start }, row))], personId);
  }
});

// ---- Kosten -------------------------------------------------------------------------------------------------------
test('cost: Zwilling des gebauten Textes in jeder Sprache; der Sender zeigt leeren und gefüllten Stand, dem Mitglied nur den Hinweis, nach einem Lesefehler die Ausrede', async () => {
  const flow = 'core.sub_send_cost_report';
  const [rich, plain]: CostReport[] = [{
    ok: true, data_since: '2026-12-09', converted: { currency: 'EUR', as_of: '2026-12-24', d7_total: 10.5, d30_total: '40.2', projected_month: 50 },
    periods: { d7: { total_usd: 12.345, avg_per_day_usd: 1.76, change_pct: 12.5 }, d30: { total_usd: 1234.5, projected_month_usd: 2000, days_covered: 17, unpriced_requests: 2 } },
    by_workflow: [{ workflow: 'agent.finance', usd_d7: 7, usd_d30: 9 }, { workflow: 'agent.a-very.long_name<here>', usd_d7: null, usd_d30: 1 }, { other: true, usd_d7: 1, usd_d30: 2 }],
    by_model: [{ model: 'claude-sonnet-5-5', usd_d7: 3, usd_d30: 4 }, { model: 'claude-opus-6', usd_d7: 1, usd_d30: 1 }, { model: '', usd_d7: 0, usd_d30: 0 }],
    kinds_d7: [{ kind: 'input', usd: 3, pct: 40 }, { kind: 'cache_read', usd: 0, pct: 0 }, { kind: 'output', usd: 2, pct: 60 }],
    insights: { cold_starts_d7: 3, cold_start_usd_d7: 1.2, top_day: '2026-12-20', top_day_usd: 4, cache_hit_pct_d7: 88 },
  }, {
    ok: true, data_since: '2026-10-01', by_workflow: [], by_model: [], kinds_d7: [], insights: { cold_starts_d7: 0, top_day: null, cache_hit_pct_d7: null },
    periods: { d7: { total_usd: 0, avg_per_day_usd: null, change_pct: -3 }, d30: { total_usd: 0, projected_month_usd: 0, days_covered: 30, unpriced_requests: 0 } },
  }];
  const shipped = async (chat: number, rep?: CostReport): Promise<Out> => {
    const Start = { chat_id: String(chat) };
    const row = rep ? { rep: rep as unknown as JsonObject } : await query(flow, 'Read report', { Start });
    const [built] = runCode(builtNodes('core', flow), 'Build message', [row], { Start: [Start], 'Read texts': [await query(flow, 'Read texts', { Start })] });
    return { chat: String(chat), text: String(built!.text), buttons: [] };
  };
  const labels = { finance: 'Finanzen <1>' };
  for (const [lang] of LANGS) {
    await bench.setLang(0, lang);
    await admin.many("UPDATE core.ui_texts SET text = 'Finanzen <1>' WHERE key LIKE '%.wf.finance'");
    const costKeys = (await admin.many<{ key: string }>("SELECT key FROM core.ui_texts WHERE key LIKE 'core.cost.%' AND lang = 'en'")).map((r) => r.key);
    const r = await textAccess(admin).texts({ chatId: String(OWNER), keys: costKeys });
    for (const rep of [rich!, plain!]) assert.equal(costMessage(rep, labels, r), (await shipped(OWNER, rep)).text, lang);
  }
  await bench.setLang(0, 'de');
  const send = async (chat: number, o?: Parameters<typeof menus>[0]): Promise<Out[]> => { const { d, sent } = menus(o); await sendCost(d, String(chat)); return sent; };
  assert.deepEqual(await send(OWNER), [await shipped(OWNER)]);
  await admin.many(`INSERT INTO core.llm_usage (id, ts, wf, model, keepalive, input_tokens, output_tokens, status)
    SELECT '100000000000' || i || '-aaaaaa-00000' || i, now() - make_interval(days => i), 'agent.finance', 'claude-sonnet-5-5', false, 1000000, 100000, 200 FROM generate_series(1, 3) i`);
  const [filled] = await send(OWNER);
  assert.deepEqual(filled, await shipped(OWNER));
  assert.ok(filled!.text.includes('Finanzen &lt;1&gt;') && filled!.text.includes('Sonnet 5.5'));
  assert.deepEqual(await send(PARTNER), [await shipped(PARTNER)]);
  assert.deepEqual(await send(OWNER, { host: failing('fn_get_llm_cost_report') }), [{ chat: String(OWNER), text: text('core.cost.load_failed'), buttons: [] }]);
});

// ---- Plan teilen --------------------------------------------------------------------------------------------------
test('share_plan: jeder Erwachsene in seiner Sprache, ein Ausfall hält die anderen nicht auf, nur Zugestelltes gilt als informiert', async () => {
  const flow = 'core.sub_share_plan';
  await admin.many("INSERT INTO agent.advisor_plans (domain, plan_name, status, version, plan_md, change_summary, change_summary_lang) VALUES ('finance', 'Kern-Test', 'active', 3, 'x', 'Kern-Test: Rate {n} angepasst.', 'de')");
  await bench.setConfig('cron_enable', 'plan_news', 'true');
  const p = { domain: 'finance', version: 3, chatId: String(OWNER) };
  const Start = { domain: p.domain, version: '3', chat_id: p.chatId };
  const shipped: Out[] = [];
  for (const target of runCode(builtNodes('core', flow), 'Split targets', [{}], { Start: [Start], 'Load targets': [await query(flow, 'Load targets', { Start })] })) {
    const items = { Start, 'Split targets': target, 'Load member texts': await query(flow, 'Load member texts', {}, target) };
    shipped.push(pick(shippedSend('core', flow, 'Send plan news', items)));
  }
  assert.deepEqual(shipped.map((s) => s.chat), [String(PARTNER), String(PARTNER_2)]);

  for (const [o, bad] of [[{ ...p, chatId: String(PARTNER) }, 'owner_only'], [{ ...p, version: 2 }, 'stale']] as const) {
    const { d, sent } = menus();
    assert.deepEqual(await sharePlan(d, o), { ok: false, sent: 0, failed: 0, already: 0, none: false, reason: bad });
    assert.deepEqual(sent, []);
  }
  const first = menus({ blocked: [PARTNER] });
  assert.deepEqual(await sharePlan(first.d, p), { ok: true, sent: 1, failed: 1, already: 0, none: false, reason: undefined });
  const second = menus();
  assert.deepEqual(await sharePlan(second.d, p), { ok: true, sent: 1, failed: 0, already: 1, none: false, reason: undefined });
  assert.deepEqual([...second.sent, ...first.sent], shipped);
  const third = menus();
  assert.deepEqual(await sharePlan(third.d, p), { ok: true, sent: 0, failed: 0, already: 2, none: false, reason: undefined });
  assert.deepEqual(third.sent, []);
});

// ---- Geführte Abfolge ---------------------------------------------------------------------------------------------
const ROLLOUT = 'core.sub_plan_rollout_next';
async function shippedStep(step: JsonObject, footer: string): Promise<Out> {
  const nodes = builtNodes('core', ROLLOUT);
  const [split] = runCode(nodes, 'Split messages', [{ r: JSON.stringify({ messages: [step] }) }], { Start: [{ footer_key: footer }] });
  const [built] = runCode(nodes, 'Build message', [await query(ROLLOUT, 'Load texts', {}, split)], { 'Split messages': [split!] });
  return pick(shippedSend('core', ROLLOUT, (built!.buttons as Json[]).length >= 2 ? 'Send two' : 'Send one', { 'Build message': built! }));
}

// Merker, die für immer gelten; der Claim reserviert sie nur auf Zeit.
const kept = async (source: string): Promise<string[]> =>
  (await admin.many<{ key: string }>("SELECT key FROM core.notification_state WHERE source = $1 AND state = 'fired' AND expires_at IS NULL ORDER BY key", [source])).map((r) => r.key);

test('rollout: ein echter Schritt gilt erst nach der Zustellung und steht dann im Gedächtnis; skip fragt die Datenbank nicht', async () => {
  await runSql(db, "DELETE FROM core.notification_state; UPDATE agent.advisor_plans SET synced_at = NULL WHERE domain = 'finance'");
  await bench.setConfig('cron_enable', 'plan_rollout', 'true');
  const p = { chatId: String(OWNER), footerKey: 'core.reminders.card_footer', skip: false, agent: 'agent.finance_advisor' };
  const skipped = menus();
  await rolloutNext(skipped.d, { ...p, skip: true });
  assert.deepEqual([skipped.sent, skipped.calls], [[], []]);

  const foreign = menus();
  await rolloutNext(foreign.d, { ...p, agent: 'agent.career_advisor' });
  assert.deepEqual([foreign.sent, await bench.latches('plan_rollout')], [[], []], 'Die Antwort gehört nicht zu diesem Plan');

  const failed = menus({ blocked: [OWNER] });
  await rolloutNext(failed.d, p);
  assert.deepEqual(await kept('plan_rollout'), []);
  assert.deepEqual(failed.calls.map((c) => c.fn), ['core.fn_plan_rollout_claim']);

  const ok = menus();
  await rolloutNext(ok.d, p);
  assert.deepEqual(await kept('plan_rollout'), ['finance:household:3:0']);
  const msg = [{ kind: 'tpl', value: 'core.rollout.scan_offer' }];
  assert.deepEqual(ok.sent, [await shippedStep({ chat_id: p.chatId, msg, buttons: [{ text_key: 'core.rollout.btn_scan', data: 'plan:scan:finance:3' }] }, p.footerKey)]);
  assert.deepEqual(ok.calls.slice(1), [{ agent: 'agent.finance_advisor' }, { agent: 'orchestrator', via: 'agent.finance_advisor' }].map((to) => ({ fn: 'agent.fn_note_proactive_turn', params: { chat_id: p.chatId, ...to, msg } })));
  const again = menus();
  await rolloutNext(again.d, p);
  assert.deepEqual(again.sent, []);
});

test('rollout: Der tägliche Nachzügler braucht einen Tages-Platz; ohne Platz geht nichts hinaus, und der Merker ist frei', async () => {
  await runSql(db, "DELETE FROM core.notification_state; DELETE FROM core.proactive_budget; UPDATE agent.advisor_plans SET synced_at = NULL WHERE domain = 'finance'");
  await bench.setConfig('cron_enable', 'plan_rollout', 'true');
  const p = { chatId: String(OWNER), footerKey: 'core.reminders.card_footer', skip: false, budget: true };
  await admin.many("SELECT core.fn_proactive_claim(NULL, 'kern_' || n, 'priority') FROM generate_series(1, 9) n");
  const full = menus();
  await rolloutNext(full.d, p);
  assert.deepEqual([full.sent, full.calls, await bench.latches('plan_rollout')], [[], [{ fn: 'core.fn_plan_rollout_claim', params: { chat_id: p.chatId, agent: '', run_started_at: '', budget: 'true' } }], []]);
  await admin.many('DELETE FROM core.proactive_budget');
  const free = menus();
  await rolloutNext(free.d, p);
  assert.deepEqual([free.sent.length, await admin.many('SELECT slot FROM core.proactive_budget')], [1, [{ slot: 'plan_rollout' }]]);
});

test('rollout: jede Form einer Nachricht wie in n8n; Bild zuerst, ohne Bild der Text; mehrere Merker; kein Fehler dringt nach außen', async () => {
  const buttons = [{ text_key: 'core.rollout.btn_scan', data: 'a:1' }, { text_key: 'finance.plan_step.btn_gaps', params: { open: 4 }, data: 'a:2' }, { text_key: 'core.rollout.btn_check', data: 'a:3' }];
  const nested = [{ kind: 'tpl', value: 'core.nudge.shell', params: { step: { kind: 'tpl', value: 'core.rollout.fix_offer', params: { n: 2 } } } }, { kind: 'tpl', value: 'core.rollout.check_offer', params: { n: 5 } }];
  const step = (more: JsonObject): JsonObject => ({ chat_id: String(OWNER), msg: nested, buttons, latches: [{ source: 'kern_test', key: 'a' }, { source: 'kern_test', key: 'b' }], ...more });
  const run = async (messages: JsonObject[], footerKey: string, more: Parameters<typeof menus>[0] = {}) => {
    await admin.many("DELETE FROM core.notification_state WHERE source = 'kern_test'");
    for (const key of ['a', 'b', 'c']) await admin.many("SELECT core.fn_should_notify('kern_test', $1, interval '30 minutes')", [key]);
    const m = menus({ ...more, host: (real) => ({ fn: <T>(name: FnName, params: JsonObject) => (name === 'core.fn_plan_rollout_claim' ? Promise.resolve({ messages } as T) : real.fn<T>(name, params)) }) });
    await rolloutNext(m.d, { chatId: String(OWNER), footerKey, skip: false });
    return { sent: m.sent, latches: await kept('kern_test') };
  };
  const lines = [{ kind: 'tpl', value: 'core.rollout.finish' }, null, [{ kind: 'date', value: '2026-12-24' }, { kind: 'key', value: 'core.rollout.watch_offer' }]];
  for (const [one, footer] of [[step({}), ''], [step({ lines }), 'core.reminders.card_footer'], [step({ buttons: buttons.slice(1, 2), latches: [], latch: { source: 'kern_test', key: 'c' } }), '']] as const) {
    const { sent, latches } = await run([one, step({ buttons: [] })], footer);
    assert.deepEqual(sent, [await shippedStep(one, footer)]);
    assert.deepEqual(latches, one.latch ? ['c'] : ['a', 'b']);
  }
  const picture = step({ picture: { domain: 'finance' } });
  const asked: JsonObject[] = [];
  for (const [answer, texts] of [[() => Promise.resolve(true), 0], [() => Promise.resolve(false), 1], [() => Promise.reject(new Error('x')), 1]] as const) {
    const { sent, latches } = await run([picture], '', { handoffPicture: (p) => { asked.push(p); return answer(); } });
    assert.deepEqual([sent.length, latches], [texts, ['a', 'b']]);
  }
  assert.deepEqual(asked, Array(3).fill({ chatId: String(OWNER), domain: 'finance' }));
  const dead = menus({ host: failing('fn_plan_rollout_claim') });
  await rolloutNext(dead.d, { chatId: String(OWNER), footerKey: '', skip: false });
  assert.deepEqual([dead.sent, dead.rows.map((r) => r.fields)], [[], [{ where: 'rollout_claim', code: 'db_unreachable' }]]);
});
