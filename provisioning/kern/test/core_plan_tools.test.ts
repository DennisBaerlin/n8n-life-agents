// Plan-Werkzeuge, Fakten-Karte, Gesprächs-Kopf und Manifest-Wissen aus packages/core/kern: gegen die echte Datenbank und Zeichen für
// Zeichen gegen die n8n-Abläufe mit denselben Werten (fixtures/shipped/plan_core.json). Die Köpfe der Job-Suche (fester Text hier) und der
// Finanzen (fixtures/shipped/core_plan_tools.json) stammen aus den letzten n8n-Beratern, nicht aus dem Kern.
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, describe, test } from 'node:test';
import { conversationHead } from '../../../packages/core/kern/lib/conversation_head.ts';
import { factsCard } from '../../../packages/core/kern/lib/facts_card.ts';
import { packageKnowledge } from '../../../packages/core/kern/lib/manifests.ts';
import proposePlanTopics from '../../../packages/core/kern/tools/propose_plan_topics.ts';
import { composeCards } from '../src/card_text.ts';
import type { HitlTexts } from '../src/card_text.ts';
import { firstStep, nextStep } from '../src/gate.ts';
import { loadRegistry } from '../src/loader.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import { KernError } from '../src/types.ts';
import type { AfterContext, CardSummary, Db, Json, JsonObject, PendingWrite, Queryable, ReadContext, Registry, Sender } from '../src/types.ts';
import { collectLog, freshDb, household, OWNER, PARTNER, REPO, seedRegistries, STRANGER, text } from './helpers.ts';
import { coreValues, manifestOf, once, shippedValues } from './tool_bench.ts';

const LANGS = ['de', 'en', 'ko'];
const PLAN_PACKAGES = ['finance', 'career', 'estate'];

// ---- Gebaute n8n-Abläufe ------------------------------------------------------------------------------------------
interface Node { name: string; parameters: JsonObject & { query?: string; assignments?: { assignments: { name: string; value: string }[] } } }
function workflow(pkg: string, name: string): { nodes: Node[]; text: string } {
  const dir = join(REPO, 'packages', pkg, 'workflows');
  const file = readdirSync(dir).filter((f) => f.endsWith(`-${name}.json`));
  assert.equal(file.length, 1, `gebauter Ablauf ${name}`);
  const { nodes } = JSON.parse(readFileSync(join(dir, file[0]!), 'utf8')) as { nodes: Node[] };
  const strings: string[] = [];
  const walk = (v: unknown): void => { if (typeof v === 'string') strings.push(v); else if (v && typeof v === 'object') Object.values(v).forEach(walk); };
  walk(nodes.map((n) => n.parameters));
  // In $fromAI stehen die Anführungszeichen maskiert.
  return { nodes, text: strings.join('\n').replace(/\\(['"])/g, '$1') };
}
const node = (w: { nodes: Node[] }, name: string): Node => { const n = w.nodes.find((x) => x.name === name); assert.ok(n, `Knoten ${name}`); return n; };
const query = (w: { nodes: Node[] }, name: string): string => node(w, name).parameters.query!.replace(/^=/, '');
function evaluate(w: { nodes: Node[] }, name: string, field: string, items: Record<string, JsonObject>): unknown {
  const expression = node(w, name).parameters.assignments!.assignments.find((a) => a.name === field)!.value;
  const $ = (from: string) => { assert.ok(items[from], `Ausdruck liest ${from}`); return { item: { json: items[from] }, first: () => ({ json: items[from] }) }; };
  return new Function('$', `return (${expression.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '')});`)($);
}
// Feld eines Knotens, dessen Ausdruck nur die Antwort der fn davor liest.
function answerOf(w: { nodes: Node[] }, name: string, field: string, r: JsonObject): unknown {
  const value = node(w, name).parameters.assignments!.assignments.find((a) => a.name === field)!.value;
  return value.startsWith('={{') ? new Function('$json', `return (${value.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '')});`)({ r }) : value;
}
const plain = <T>(v: T): T => JSON.parse(JSON.stringify(v)) as T;

// ---- Aufbau -------------------------------------------------------------------------------------------------------
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let registry: Registry;
let core: ReturnType<typeof coreValues>;
const alerts: string[] = [];

before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  for (const pkg of PLAN_PACKAGES) await seedRegistries(admin, pkg);
  registry = await loadRegistry({ packagesDir: join(REPO, 'packages'), log: () => {} });
  core = coreValues('plan_core', (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d);
});
after(async () => { await drop?.(); core?.check(); });

const sent: string[] = [];
async function context(chat: number): Promise<AfterContext> {
  const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'career_advisor', chat_id: String(chat), task: 'x' });
  const { log } = collectLog();
  return { runId: r.run_id, agent: 'career_advisor', package: 'career', chatId: String(chat), sender: r.sender, task: 'x', depth: 0, household: true, db, log, signal: new AbortController().signal,
    tg: { sendText: async (c: string) => { sent.push(c); return [1]; } } } as unknown as AfterContext;
}
function runner() {
  return makeToolRunner({ registry, db, log: () => {}, secrets: () => () => undefined, alert: async (where, err) => { alerts.push(`${where}: ${String(err)}`); } });
}
const tool = (name: string) => { const t = registry.tools.get(`core:${name}`); assert.ok(t, `core:${name} geladen`); return t; };
async function call(name: string, input: JsonObject, chat = OWNER, ctx?: AfterContext): Promise<{ value: JsonObject } | { request: PendingWrite; ctx: AfterContext }> {
  const c = ctx ?? await context(chat);
  const asks = ['propose_plan_topics', 'record_check_findings', 'publish_plan'].includes(name) ? { user_also_asked: false, ...input } : input;
  const o = await runner().runTool(tool(name), asks, c, 'toolu_1');
  assert.deepEqual(alerts, [], 'kein Alarm');
  return o.kind === 'park' ? { request: o.request, ctx: c } : { value: o.value as JsonObject };
}
async function result(name: string, input: JsonObject, chat = OWNER): Promise<JsonObject> {
  const o = await call(name, input, chat);
  assert.ok('value' in o, 'keine Karte');
  return o.value;
}
async function card(name: string, input: JsonObject, chat = OWNER): Promise<{ request: PendingWrite; ctx: AfterContext }> {
  const o = await call(name, input, chat);
  assert.ok('request' in o, JSON.stringify(o));
  return o;
}
const commit = async (c: { request: PendingWrite; ctx: AfterContext }): Promise<JsonObject> => await runner().commit(c.request, c.ctx) as JsonObject;

const TEXTS = (lang: string): HitlTexts => {
  const t = Object.assign({}, ...['core', ...PLAN_PACKAGES].map((p) => JSON.parse(readFileSync(join(REPO, 'packages', p, 'locales', `${lang}.json`), 'utf8')) as object)) as Record<string, string>;
  return { owner: { lang, locale: { de: 'de-DE', en: 'en-GB', ko: 'ko-KR' }[lang]!, t }, member: null, languages: { de: 'Deutsch', en: 'English', ko: '한국어' }, today: '2026-12-02' };
};
const rendered = (s: CardSummary, lang: string): string => composeCards(s, TEXTS(lang), { tier: 'owner_only', maxImages: 0, emoji: [] }).owner!.parts.join('\n');
const fill = (key: string, lang: string, params: Record<string, string | number>): string => text(key, lang).replace(/\{(\w+)\}/g, (_m, k: string) => String(params[k] ?? ''));

// ---- Pläne --------------------------------------------------------------------------------------------------------
const D = 'career';
const save = async (section: string, topic: string | null, content: string, more: JsonObject = {}, chat = OWNER, domain = D): Promise<JsonObject> => {
  const r = await admin.fn('agent.fn_advisor_save_section', { domain, chat_id: String(chat), section_key: section, ...(topic ? { topic } : {}), section_content: content, ...more });
  assert.equal(r.ok, true, JSON.stringify(r));
  return r;
};
const publishNow = async (chat = OWNER, domain = D): Promise<void> => {
  const r = await admin.fn('agent.fn_advisor_publish_plan', { domain, chat_id: String(chat), check_findings: '[]', check_passes: 1, reminders: '[]' });
  assert.equal(r.ok, true, JSON.stringify(r));
};
interface Plan { status: string; version: number; person_id: string | null; interview_state: Record<string, { topics?: { topic: string; content: string }[] }> }
const plans = (domain = D) => admin.many<Plan>('SELECT status, version, person_id, interview_state FROM agent.advisor_plans WHERE domain = $1 ORDER BY version', [domain]);
const topicsOf = (p: Plan): string[] => Object.entries(p.interview_state).flatMap(([key, s]) => (s.topics ?? []).map((t) => `${key}/${t.topic}: ${t.content}`)).sort();
const prompts = () => admin.many<{ id: string; status: string; payload: JsonObject; card: { lines: JsonObject[] } }>('SELECT id, status, payload, card FROM agent.chat_prompts ORDER BY id');
async function clearPlans(): Promise<void> {
  for (const t of ['agent.chat_prompts', 'agent.handoff_tasks', 'agent.advisor_plans', 'agent.hitl_pending']) await admin.many(`DELETE FROM ${t}`);
  await admin.many("DELETE FROM agent.core_contexts WHERE name LIKE '%\\_planning%'");
}
beforeEach(async () => { sent.length = 0; alerts.length = 0; await clearPlans(); });

const propose = (section_key: string, topics: Json | string, more: JsonObject = {}, chat = OWNER) =>
  result('propose_plan_topics', { domain: D, section_key, topics: typeof topics === 'string' ? topics : JSON.stringify(topics), one_card: false, more_in_part: false, full_review: false, ...more }, chat);

describe('propose_plan_topics', () => {
  test('Themen werden Karten, gespeichert ist noch nichts; je Thema eine oder alle auf einer', async () => {
    const two = [{ topic: 'Rolle', content: 'Teamleitung im Gartenbau.' }, { topic: 'Ort', content: 'Nur in Leipzig.' }];
    const r = await propose('targets', two, { more_in_part: true });
    const rows = await prompts();
    assert.deepEqual(r, { ok: true, cards: 2, prompt_ids: rows.map((p) => Number(p.id)), deferred_entries: [], next: r.next, final_reply: '' });
    assert.equal((await propose('targets', two, { user_also_asked: true })).final_reply, null, 'der Nutzer wollte noch etwas');
    assert.deepEqual(rows.map((p) => [p.payload.more_in_part, (p.payload.topics as JsonObject[]).length]), [[true, 1], [true, 1]]);
    assert.deepEqual(await plans(), []);
    const one = await propose('targets', two, { one_card: true });
    assert.equal(one.cards, 1);
    const last = (await prompts()).at(-1)!;
    assert.deepEqual([last.payload.more_in_part, (last.payload.topics as JsonObject[]).length], [false, 2]);
  });

  test('Eine Ablehnung nennt Code und Nummer des Themas, ohne Code steht error; nichts entsteht, auch kein Entwurf', async () => {
    const good = { topic: 'Rolle', content: 'Teamleitung im Gartenbau.' };
    const mixed = [good, { topic: 'Ort', content: 'Auf dem Tages세geld.' }];
    const raw = await admin.fn('agent.fn_advisor_propose_topics', { domain: D, chat_id: String(OWNER), section_key: 'targets', topics: mixed });
    assert.deepEqual(await propose('targets', mixed), { ok: false, error: `Not proposed (mixed_script), topic 2: ${raw.reason}` });
    assert.deepEqual(await propose('targets', [{ topic: 'Rolle', content: '' }]), { ok: false, error: 'Not proposed (error), topic 1: section_content must be non-empty' });
    for (const broken of ['[{"topic":', '{"topic":"x"']) {
      assert.deepEqual(await propose('targets', broken), { ok: false, error: 'Not proposed (invalid_topics): topics must be a JSON array of topic objects' });
    }
    assert.match(String((await propose('ziele', [good])).error), /^Not proposed \(unknown_section_key\), topic 1: /);
    assert.deepEqual([await prompts(), await plans()], [[], []]);
  });

  const w = once(() => workflow('core', 'agent.tool_propose_plan_topics'));
  test('Der Satz der Ablehnung ist der des gebauten Ablaufs', async () => {
    for (const r of [{ code: 'too_long', reason: 'x' }, { reason: 'y', topic_index: 3 }, { code: 'a', topic_index: 1 }, {}] as JsonObject[]) {
      assert.equal(proposePlanTopics.rejected!(r, {} as never).error, await core.recorded(`propose_plan_topics, abgelehnt ${JSON.stringify(r)}`, () => answerOf(w(), 'Topics rejected', 'error', r)));
    }
  });

  test('Kleine Änderung am gültigen Plan: Die Karte ist gleich die eine Frage; ohne Unterschied keine. Was danach kommt, sagt next wie im gebauten Ablauf', async () => {
    for (const r of [{ cards: 1 }, { cards: 1, deferred_entries: [] }, { cards: 1, deferred_entries: [{ id: 1 }] }, { cards: 0, next: 'Say so.' }, { cards: 0 }] as JsonObject[]) {
      assert.equal((proposePlanTopics.result!(r, {} as never) as JsonObject).next, await core.recorded(`propose_plan_topics, danach ${JSON.stringify(r)}`, () => answerOf(w(), 'Return', 'next', r)), JSON.stringify(r));
    }
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    await publishNow();
    const change = (content: string, more: JsonObject = {}) => propose('targets', [{ topic: 'Rolle', content }], more);
    const same = await change('Teamleitung im Gartenbau.');
    assert.deepEqual([same.ok, same.cards, await prompts()], [true, 0, []]);
    assert.match(String(same.next), /^Nothing differs from the published plan/);
    const kinds = async () => (await admin.many<{ kind: string }>("SELECT kind FROM agent.chat_prompts WHERE status IN ('open', 'queued')")).map((p) => p.kind);
    assert.equal((await change('Teamleitung in einer Baumschule.', { check_findings: '[{"text":"Der Kurs ist offen.","outcome":"deferred"}]' })).cards, 1);
    assert.deepEqual(await kinds(), ['plan_change']);
    assert.match(JSON.stringify((await prompts()).at(-1)!.card.lines), /Der Kurs ist offen\./, 'die Angaben zur kleinen Änderung kommen an');
    await clearPlans();
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    await publishNow();
    await change('Teamleitung in einer Baumschule.', { full_review: true });
    assert.deepEqual(await kinds(), ['topic'], 'auf Wunsch der ganze Plan, Teil für Teil');
  });

  test('Streichen: eigene Kartenzeile, gespeichert bleiben nur vier Schlüssel', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', { open_points: ['Gehalt klären'] });
    await save('targets', 'Ort', 'Nur in Leipzig.');
    const r = await propose('targets', [{ topic: 'Ort', content: 'Der Ort ist egal.', remove: true, resolves: [1], why: 'x', open_points: ['y'], section_data: { target_locations: ['Leipzig'] } }]);
    assert.equal(r.ok, true, JSON.stringify(r));
    const p = (await prompts())[0]!;
    assert.deepEqual(p.card.lines.filter((l) => l.kind === 'label'), [{ kind: 'label', key: 'core.prompt.topic_remove', params: { topic: 'Ort' } }]);
    assert.deepEqual(p.payload.topics, [{ topic: 'Ort', remove: true, resolves: [1], section_content: 'Der Ort ist egal.' }]);
    assert.deepEqual(topicsOf((await plans())[0]!), ['targets/Ort: Nur in Leipzig.', 'targets/Rolle: Teamleitung im Gartenbau.'], 'gestrichen wird erst beim Tipp');
  });

  test('Streichen und Themen-Pflicht: Gründe wörtlich, neben einem gültigen Plan entsteht dabei kein Entwurf', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    await publishNow();
    const refusals: [JsonObject, string][] = [
      [{ topic: 'Rolle', content: 'weg', remove: true }, 'Not proposed (last_topic), topic 1: "Rolle" is the only topic of this section: keep it with a one-line "does not apply" as content, section_data {} (takes its figures out) and handoff_tasks []'],
      [{ topic: 'Ort', content: 'weg', remove: 'true' }, 'Not proposed (unknown_topic), topic 1: remove: "Ort" is not a topic of this section: use one of the listed labels'],
      [{ content: 'weg', remove: true }, 'Not proposed (unknown_topic), topic 1: remove needs a topic: the label of the topic to drop'],
      [{ content: 'ohne Thema' }, 'Not proposed (topic_required), topic 1: this section already has topics: save under one of their labels or a new topic label'],
    ];
    for (const [topic, error] of refusals) assert.deepEqual(await propose('targets', [topic]), { ok: false, error });
    assert.deepEqual((await plans()).map((p) => p.status), ['active']);
    assert.deepEqual(await prompts(), []);
  });
});

describe('record_check_findings', () => {
  const record = (findings: Json | string) => result('record_check_findings', { domain: D, findings: typeof findings === 'string' ? findings : JSON.stringify(findings) });

  test('Leere Liste, zweiter Durchgang als letzter, der dritte wird abgelehnt', async () => {
    // Den Grund nennt die Funktion.
    const refused = async () => { const r = await admin.fn('agent.fn_advisor_record_check_findings', { domain: D, chat_id: String(OWNER), findings: '[]' }); return [r.code, { ok: false, error: `Not recorded (${r.code}): ${r.reason}` }]; };
    assert.deepEqual(['no_draft', await record([])], await refused());
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    await publishNow();
    await save('targets', 'Rolle', 'Teamleitung in einer Baumschule.');
    assert.deepEqual(['small_change', await record([])], await refused());
    await clearPlans();
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', { open_points: ['Gehalt klären'] });
    const first = await record([]);
    assert.deepEqual(Object.keys(first).sort(), ['counts', 'final_reply', 'last_pass', 'ok', 'pass'], 'die Karten kündigt niemand an');
    assert.deepEqual([first.ok, first.pass, first.last_pass, (first.counts as JsonObject).open_point], [true, 1, false, 1]);
    const second = await record([]);
    assert.deepEqual([second.pass, second.last_pass], [2, true]);
    assert.deepEqual(await record([]), { ok: false, error: 'Not recorded (check_passes_exhausted): the final check already had 2 passes: whatever is still open stays deliberately open; propose publishing' });
  });

  test('Ein Zitat, das so nicht dasteht, nennt die Nummer des Fundes; kaputtes JSON hat keine', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    const finding = (quote_a: string) => ({ category: 'missing', ref_a: { section_key: 'targets', topic: 'Rolle' }, quote_a, question: 'Bis wann?' });
    assert.deepEqual(await record([finding('Teamleitung'), finding('teamleitung')]),
      { ok: false, error: 'Not recorded (quote_not_found), finding 2: finding #2: the quote is not word for word in the named topic; copy it exactly from the draft' });
    assert.deepEqual(await record('[{'), { ok: false, error: 'Not recorded (invalid_finding): findings must be a JSON array' });
    assert.deepEqual(await prompts(), []);
  });
});

describe('publish_plan', () => {
  const n8n = once(() => workflow('core', 'agent.tool_publish_plan'));
  // Der Nutzer wollte den ganzen Plan durchgehen: Erst dann bestätigt auch bei einem gültigen Plan die Karte.
  const wholePlan = () => admin.many("UPDATE agent.advisor_plans SET full_review = true WHERE status = 'draft'");
  // Karte des gebauten Ablaufs: seine eigene Abfrage und derselbe Probelauf, eingesetzt in seinen Ausdruck.
  const shippedSummary = async (input: JsonObject, chat: number): Promise<CardSummary> => {
    // Der Schlüssel des Entwurfs enthält die Uhrzeit des Speicherns, darum steht er nicht im Sollwert.
    const { content_key } = (await admin.one<{ content_key: string }>("SELECT md5(interview_state::text) AS content_key FROM agent.advisor_plans WHERE domain = $1 AND status = 'draft'", [String(input.domain)]))!;
    const card = await core.recorded(`publish_plan ${JSON.stringify(input)} von ${chat}`, async () => {
      const start = { ...input, chat_id: String(chat) };
      const state = await admin.one<JsonObject>(query(n8n(), 'Read plan state'), [JSON.stringify(start)]);
      const dry = await admin.one<{ r: JsonObject }>("SELECT core.fn_dry_run('agent.fn_advisor_publish_plan(jsonb)'::regprocedure, $1::jsonb) AS r", [JSON.stringify(start)]);
      const built = evaluate(n8n(), 'Build Approval Summary', 'summary', { Start: start, 'Read plan state': state!, 'Dry run': dry! }) as CardSummary;
      assert.equal(built.content_key, content_key);
      return { ...built, content_key: '' };
    });
    return { ...card, content_key };
  };

  test('Ohne Entwurf kommt keine Karte, sondern der Weg dorthin', async () => {
    const error = `No draft plan exists for domain '${D}'. Propose the topics of at least one part with tool_propose_plan_topics; the user saves them by tapping the topic card. Publish only after that.`;
    assert.deepEqual(await result('publish_plan', { domain: D }), { ok: false, error });
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', {}, PARTNER);
    assert.deepEqual(await result('publish_plan', { domain: D }), { ok: false, error }, 'der Entwurf einer anderen Person zählt nicht');
  });

  test('Erste Version, dann eine Überarbeitung mit einem Thema: Karte wie im gebauten Ablauf, die übrigen Themen bleiben', async () => {
    await save('situation', 'Heute', 'Gärtnerin in Teilzeit.');
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    const first = await card('publish_plan', { domain: D, plan_name: 'Mein Plan' });
    assert.deepEqual(plain(first.request.summary), plain(await shippedSummary({ domain: D, plan_name: 'Mein Plan' }, OWNER)));
    assert.deepEqual([first.request.tier, first.request.summary.card_kind, first.request.summary.repeat_key], ['owner_only', 'change', D]);
    assert.deepEqual(first.request.params, { domain: D, plan_name: 'Mein Plan', chat_id: String(OWNER) }, 'Werte nur für die Karte gehen nicht in die fn');
    assert.deepEqual(first.request.summary.lines.map((l) => l.label), ['core.label.version', 'core.label.sections', 'core.label.context_doc', 'core.label.changes']);
    const done = await commit(first);
    assert.deepEqual({ ...done, plan_id: 0 }, { ok: true, plan_id: 0, version: 1, superseded_plan_id: 0, context_name: 'career_planning', section_count: 2, sync: null });

    await save('targets', 'Rolle', 'Teamleitung in einer Baumschule.');
    await wholePlan();
    const second = await card('publish_plan', { domain: D });
    const summary = second.request.summary;
    assert.deepEqual(plain(summary), plain(await shippedSummary({ domain: D }, OWNER)));
    for (const lang of LANGS) {
      const name = text('career.plan.name', lang);
      const at = [
        text('core.hitl.publish_plan', lang),
        `• ${text('core.label.version', lang)}: ${fill('core.tpl.plan_version_replaces', lang, { draft: 2, active: 1 })}`,
        `• ${text('core.label.sections', lang)}: 2`,
        `• ${text('core.label.context_doc', lang)}: ${fill('core.tpl.plan_doc_personal', lang, { name })}`,
        `• ${text('core.label.changes', lang)}: `,
      ].map((part) => { const i = rendered(summary, lang).indexOf(part); assert.ok(i >= 0, `${lang}: ${part}\n${rendered(summary, lang)}`); return i; });
      assert.deepEqual(at, [...at].sort((a, b) => a - b), `${lang}: Reihenfolge`);
      assert.ok(rendered(first.request.summary, lang).includes(fill('core.tpl.plan_version_first', lang, { draft: 1 })), lang);
    }
    const revised = await commit(second);
    assert.deepEqual([revised.version, revised.superseded_plan_id, revised.section_count], [2, done.plan_id, 2]);
    const [old, now] = await plans();
    assert.deepEqual([old!.status, now!.status], ['superseded', 'active']);
    assert.deepEqual(topicsOf(now!), ['situation/Heute: Gärtnerin in Teilzeit.', 'targets/Rolle: Teamleitung in einer Baumschule.']);
    assert.deepEqual(sent, [], 'das Werkzeug schreibt niemandem');
  });

  test('Ein alter, noch nicht aufgefüllter Entwurf: Die Karte zählt die Abschnitte nach dem Probelauf', async () => {
    await save('situation', 'Heute', 'Gärtnerin in Teilzeit.');
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    await publishNow();
    await admin.many(`INSERT INTO agent.advisor_plans (domain, person_id, version, status, plan_name, interview_state)
      VALUES ($1, 'kern_erika', 2, 'draft', 'x', $2::jsonb)`, [D, JSON.stringify({ path: { topics: [{ topic: 'Kurs', content: 'Meisterkurs belegen.', data: {}, saved_at: '2026-01-02' }] } })]);
    await wholePlan();
    const { request } = await card('publish_plan', { domain: D });
    assert.equal(request.summary.lines[1]!.value, 3);
  });

  test('Geänderter Entwurf bei sonst gleicher Karte: nicht dieselbe wie vor „Anpassen“; der unveränderte schon', async () => {
    const summaries: CardSummary[] = [];
    for (const content of ['Teamleitung im Gartenbau.', null, 'Teamleitung in einer Baumschule.']) {
      if (content) await save('targets', 'Rolle', content);
      summaries.push((await card('publish_plan', { domain: D })).request.summary);
    }
    assert.deepEqual(summaries[2]!.lines, summaries[0]!.lines, 'auf der Karte steht dasselbe');
    const same = (a: CardSummary, b: CardSummary) => admin.one('SELECT agent.fn_hitl_adjust_keys($1::jsonb) && agent.fn_hitl_adjust_keys($2::jsonb) AS same', [JSON.stringify(a), JSON.stringify(b)]);
    assert.deepEqual([await same(summaries[0]!, summaries[1]!), await same(summaries[0]!, summaries[2]!)], [{ same: true }, { same: false }]);
  });

  test('Gemeinsamer Plan: Dokument für alle; die Funktion legt ihre Zeilen hinter die drei festen', async () => {
    await save('goals_triggers', 'Rente', 'Mit 65 aufhören.', {}, OWNER, 'finance');
    const input = { domain: 'finance', check_findings: '[{"text":"Das Datum ist offen.","outcome":"deferred"}]', check_passes: 1, reminders: '[]' };
    const { request } = await card('publish_plan', input);
    assert.deepEqual(plain(request.summary), plain(await shippedSummary(input, OWNER)));
    assert.equal(request.summary.lines[2]!.value, 'core.tpl.plan_doc_shared');
    assert.deepEqual(request.summary.lines.slice(3, 5).map((l) => l.label), ['core.label.changes', 'core.label.final_check']);
    const refused = await result('publish_plan', { domain: 'finance', reminders: '[]' });
    assert.deepEqual([refused.ok, refused.card_sent, refused.code], [false, false, 'final_check_missing']);
  });

  test('Test-Domäne: Der Name des Plans kommt aus der echten', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', {}, OWNER, '__e2e_career__');
    const { request } = await card('publish_plan', { domain: '__e2e_career__' });
    assert.deepEqual(plain(request.summary), plain(await shippedSummary({ domain: '__e2e_career__' }, OWNER)));
    assert.deepEqual(request.summary.lines[2]!.params, { name: { kind: 'key', value: 'career.plan.name', fallback: 'career' } });
  });

  test('Ein Mitglied bekommt die Absage der Stufe, gespeichert wird nichts', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', {}, PARTNER);
    const r = await result('publish_plan', { domain: D }, PARTNER);
    assert.equal(r.ok, false);
    assert.match(String(r.message), /^Only the household owner may do the publish_plan action; no card was sent\./);
    assert.deepEqual((await plans()).map((p) => p.status), ['draft']);
  });

  test('Eine zweite Karte im selben Vorgang ist gesperrt, auch wenn sie anders aussieht; „Anpassen“ fragt erst', async () => {
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.');
    const { request, ctx } = await card('publish_plan', { domain: D });
    const adjusted = await runner().cancelled(request, 'adjust', 'lieber mit Ort', ctx);
    assert.doesNotMatch(String(adjusted.message), /call this tool again now/);
    await admin.many(`INSERT INTO agent.hitl_pending (chat_id, execution_id, expires_at, decline_key) VALUES ($1, 'kern-test', now() + interval '1 hour', agent.fn_hitl_repeat_key($2::jsonb))`, [OWNER, JSON.stringify(request.summary)]);
    await save('path', 'Kurs', 'Meisterkurs belegen.');
    const again = await call('publish_plan', { domain: D }, OWNER, ctx);
    assert.ok('value' in again);
    assert.match(String(again.value.message), /already not confirmed in this turn, no new card was sent/);
  });

  // Ein Eintrag des gültigen Plans, den der Entwurf ablöst, wird inzwischen eingetragen.
  const task = (t: string): JsonObject => ({ handoff_tasks: [{ kind: 'other', text: t }] });
  async function replacing(): Promise<void> {
    await save('path', 'Kurs', 'Meisterkurs belegen.', task('Kursgebühr 300'));
    await publishNow();
    await save('path', 'Kurs', 'Meisterkurs im Herbst belegen.', task('Kursgebühr 400'));
    await admin.many("UPDATE agent.handoff_tasks SET created_at = now() - interval '1 hour' WHERE status = 'planned'");
  }
  const enter = () => admin.many("UPDATE agent.handoff_tasks SET status = 'done', closed_at = now(), close_reason = 'entered' WHERE text = 'Kursgebühr 300'");
  const REPLACED = /^an entry of the current plan that this draft replaces was entered in the meantime, publishing may set up a second one: .*"Kursgebühr 300".*"Kurs".*"Kursgebühr 400"/;

  test('Kleine Änderung am gültigen Plan: Statt der Karte steht die eine Frage im Chat, eine Absage kommt vorher; beides wie im gebauten Ablauf', async () => {
    await replacing();
    assert.deepEqual(await result('publish_plan', { domain: D }), { ok: true, published: false, note: await core.recorded('publish_plan, nur gefragt', () => answerOf(n8n(), 'Return asked', 'note', {})), final_reply: '' });
    const [asked] = await admin.many('SELECT kind, status FROM agent.chat_prompts');
    assert.deepEqual([asked, (await plans()).map((p) => p.status)], [{ kind: 'plan_change', status: 'queued' }, ['active', 'draft']]);
    await enter();
    const raw = await admin.fn('agent.fn_advisor_propose_change', { domain: D, chat_id: String(OWNER) });
    assert.equal(raw.code, 'replaced_entry_done');
    assert.deepEqual(await result('publish_plan', { domain: D }), { ok: false, error: await core.recorded('publish_plan, Änderung abgelehnt', () => answerOf(n8n(), 'Change rejected', 'error', raw)) });
  });

  test('replaced_entry_done vor der Karte: keine Karte, der Code kommt an', async () => {
    await replacing();
    await wholePlan();
    await enter();
    const r = await result('publish_plan', { domain: D });
    assert.deepEqual([r.ok, r.card_sent, r.code], [false, false, 'replaced_entry_done']);
    assert.match(String(r.error), REPLACED);
  });

  test('replaced_entry_done nach dem Ja: Grund und Code, veröffentlicht ist nichts', async () => {
    await replacing();
    await wholePlan();
    const open = await card('publish_plan', { domain: D });
    await enter();
    const r = await commit(open);
    assert.deepEqual(Object.keys(r).sort(), ['code', 'ok', 'reason']);
    assert.deepEqual([r.ok, r.code], [false, 'replaced_entry_done']);
    assert.match(String(r.reason), REPLACED);
    assert.deepEqual((await plans()).map((p) => p.status), ['active', 'draft']);
  });
});

describe('set_own_context_facts', () => {
  const n8n = once(() => workflow('core', 'agent.tool_set_own_context_facts'));
  const shipped = (context_name: string, facts: Json | undefined, content = ''): Promise<CardSummary> => core.recorded(`Fakten-Karte ${context_name} ${JSON.stringify(facts)} ${JSON.stringify(content)}`, () => evaluate(n8n(), 'Build Approval Summary', 'summary',
    { Start: { context_name, content }, 'Resolve dates': { facts_resolved: facts === undefined ? null : JSON.stringify(facts) } }) as CardSummary);
  const stored = async (context_name: string, person: string) => (await admin.one<{ facts: JsonObject }>("SELECT metadata->'facts' AS facts FROM agent.core_contexts WHERE name = $1", [`${context_name}__${person}`]))?.facts;

  test('Karte je Zeilenart, mit Personen und Haushalt: dieselbe wie im gebauten Ablauf', async () => {
    const every: JsonObject = {
      zusatz: 'Freier Text', persona: 'butler', language: 'en', role: 'partner', birth_date: '1985-06-21', citizenships: ['DE', null, 7], employment_status: 'part_time',
      gone: null, yes: true, no: false, number: 12.5, code: 'gross', year: '2014', empty: '', map: { a: 1 }, list: [],
      skills: [{ name: 'Baumschnitt', level: 'expert' }, { title: 'Leitung', salary_expectation_eur: 60000 }, { title: 'x', salary_expectation_eur: 0 }, { other: 1 }, ['a', 'b'], true],
      as_of: '2026-01-01', _meta: { x: 1 }, person_id: 'p', first_name: 'A', last_name: 'B',
    };
    const persons = [{ first_name: 'Lena', last_name: 'Beispiel', role: 'partner', hobby: 'Garten' }, { person_id: 'kern_kim', language: 'en' }, { hobby: null }];
    const cases: [string, Json | undefined, string][] = [
      ['career_profile', every, ''], ['career_preferences', { salary_floor: 3500, salary_floor_period: 'month' }, 'Neuer Text'], ['finance_profile', { household: { joint_finances: true, _meta: 1 } }, ''],
      ['family', { persons, household: { address: 'Musterweg 1' }, note: 'x' }, ' '], ['fremd', { a: 'b' }, ''], ['career_profile', undefined, ''], ['career_profile', undefined, 'nur Text'],
      ['career_profile', '__invalid_json__', ''], ['career_profile', [1, 2], ''], ['family', { household: {}, persons: 'kaputt' }, ''],
    ];
    for (const [contextName, facts, content] of cases) {
      assert.deepEqual(plain(factsCard({ contextName, package: packageKnowledge().contextPackage(contextName), facts, content })), plain(await shipped(contextName, facts, content)), `${contextName} ${JSON.stringify(facts)}`);
    }
    const kinds = factsCard({ contextName: 'career_profile', package: 'career', facts: every, content: 'x' }).lines.map((l) => l.kind);
    assert.deepEqual([...new Set(kinds)].sort(), ['bool', 'date', 'enum', 'key', 'language', 'note', 'removed', 'text']);
    assert.deepEqual(factsCard({ contextName: 'career_profile', package: 'career', facts: every, content: '' }).lines.slice(0, 6).map((l) => l.label_fallback),
      ['Role', 'Birth date', 'Employment status', 'Citizenships', 'Language', 'Persona'], 'feste Reihenfolge vorn');
  });

  test('Ein Mitglied bestätigt selbst: die Karte zeigt, was gespeichert wird, das aufgelöste Datum eingeschlossen; der Owner erfährt nichts', async () => {
    const facts = { current_title: 'Gärtnerin', career_start_date: '-12 years', last_job_change_date: '-10 days', skills: [{ name: 'Baumschnitt', level: 'expert' }] };
    const c = await card('set_own_context_facts', { context_name: 'career_profile', facts: JSON.stringify(facts) }, PARTNER);
    const { request } = c;
    const want = (await admin.one<{ f: JsonObject }>('SELECT core.fn_resolve_fact_dates($1::jsonb) AS f', [JSON.stringify(facts)]))!.f;
    assert.match(String(want.career_start_date), /^\d{4}$/);
    assert.match(String(want.last_job_change_date), /^\d{4}-\d{2}-\d{2}$/);
    assert.deepEqual(request.params, { context_name: 'career_profile', facts: want, content: '', chat_id: String(PARTNER) });
    // Das aufgelöste Jahr wandert mit dem Kalender, der Sollwert kennt eines.
    const in2014 = <T>(v: T): T => JSON.parse(JSON.stringify(v).replaceAll(`"${String(want.career_start_date)}"`, '"2014"')) as T;
    assert.deepEqual(in2014(plain(request.summary)), plain(await shipped('career_profile', in2014(want))));
    const line = (key: string) => request.summary.lines.find((l) => l.label === `career.facts.career_profile.${key}`)!;
    assert.deepEqual([line('career_start_date').value, line('last_job_change_date').kind, line('last_job_change_date').value], [want.career_start_date, 'date', want.last_job_change_date]);
    for (const lang of LANGS) assert.ok(rendered(request.summary, lang).includes(`• ${text('career.facts.career_profile.current_title', lang)}: Gärtnerin`), lang);

    const step = firstStep(request.tier, c.ctx.sender);
    assert.deepEqual([request.tier, request.stage, step.do === 'card' && step.to], ['self', 'self', 'sender']);
    assert.deepEqual(nextStep(request.tier, request.stage, 'approved'), { do: 'approved' }, 'keine Info-Karte, keine Zweitfreigabe');
    assert.equal(await stored('career_profile', 'kern_lena'), undefined);
    const r = await commit(c);
    assert.deepEqual([r.ok, r.context_name, r.created, typeof r.last_confirmed_at], [true, 'career_profile', true, 'string']);
    assert.deepEqual(Object.keys(r).sort(), ['context_name', 'created', 'last_confirmed_at', 'ok', 'persons_count']);
    const saved = await stored('career_profile', 'kern_lena');
    for (const [key, value] of Object.entries(want)) assert.deepEqual(saved![key], value, key);
    assert.equal(await stored('career_profile', 'kern_erika'), undefined);
    assert.deepEqual(sent, []);
  });

  test('Beschreibung nur aus Leerraum: gilt als nicht angegeben, die gespeicherte bleibt; eine echte steht auf der Karte', async () => {
    const prose = async () => (await admin.one<{ content: string }>("SELECT content FROM agent.core_contexts WHERE name = 'career_profile__kern_lena'"))!.content;
    const facts = JSON.stringify({ current_title: 'Gärtnerin' });
    const save = async (content: string) => {
      const c = await card('set_own_context_facts', { context_name: 'career_profile', facts, content }, PARTNER);
      const r = await commit(c);
      assert.equal(r.ok, true, JSON.stringify(r));
      return { sent: c.request.params.content, noted: c.request.summary.lines.some((l) => l.value === 'core.hitl.note.prose_replaced') };
    };
    assert.deepEqual(await save(' Alte Beschreibung. '), { sent: ' Alte Beschreibung. ', noted: true });
    const before = await prose();
    assert.ok(before.includes('Alte Beschreibung.'));
    for (const blank of [' ', '\n\t ']) {
      assert.deepEqual(await save(blank), { sent: '', noted: false });
      assert.equal(await prose(), before);
    }
    const r = await result('set_own_context_facts', { context_name: 'career_profile', facts: '{}', content: ' ' }, PARTNER);
    assert.equal(r.error, 'nothing to write (facts or content required)');
  });

  test('Ablehnungen ohne Karte: kaputtes JSON, leeres Objekt, Haushalts-Fakten, fremde Person, unbekannter Kontext', async () => {
    const refused = async (input: JsonObject, chat = PARTNER) => {
      const r = await result('set_own_context_facts', { context_name: 'career_profile', ...input }, chat);
      assert.deepEqual([r.ok, r.card_sent], [false, false]);
      return String(r.error);
    };
    for (const facts of ['{"a":', 'null', '"text"', '[1]']) assert.equal(await refused({ facts }), 'facts must be a JSON object of raw facts', facts);
    assert.equal(await refused({ facts: '{}' }), 'nothing to write (facts or content required)');
    assert.match(await refused({ facts: '{"persons":[{"person_id":"kern_erika"}]}' }), /^persons is a household-only shape key/);
    assert.match(await refused({ facts: '{"current_title":"x"}' }, STRANGER), /^cannot resolve person for per-user context/);
    assert.match(await refused({ context_name: 'fremd', facts: '{"a":"b"}' }), /fremd/);
    assert.match(await refused({ facts: '{"experience_years":12}' }), /experience_years is no longer stored/);
    assert.deepEqual(Object.keys(tool('set_own_context_facts').def.fields).sort(), ['content', 'context_name', 'facts'], 'nie scope, persons oder household');
  });
});

describe('conversationHead', () => {
  let values: ReturnType<typeof shippedValues>;
  before(async () => { values = shippedValues('core_plan_tools', manifestOf('finance').runtime === 'kern', (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d); });
  // Ein Sollwert, den kein Vergleich abfragt, prüft still nichts. Ein Lauf mit -Name fragt nie alle ab.
  after(() => { if (!process.execArgv.some((a) => a.startsWith('--test-name-pattern'))) assert.deepEqual(values.unasked(), []); });
  type Row = Record<string, Json>;
  // Prompt des letzten n8n-Finanz-Beraters hinter dem festen Teil, ohne Einrichtungs-Zusatz und ohne Hinweis auf Mindestdaten.
  const financeTail = (row: Row): string => String(evaluate(workflow('finance', 'agent.finance_advisor'), 'Build Agent Input', 'system_prompt',
    { 'Load Agent Context': { system_prompt: 'BASE' }, 'Advisor conversation read': row, 'Onboarding gate read': { viewer_is_member: false, plan_state: 'active', readiness: null } })).slice('BASE'.length);
  const LEAD = 'viewer: owner\nplan: active';
  const fake = (one: () => Promise<Row | null>, log: ReadContext['log'] = () => {}): ReadContext => ({ chatId: String(OWNER), runId: 'r1', log, db: { as: () => ({ one }) } }) as unknown as ReadContext;
  const career = (ctx: ReadContext) => conversationHead(ctx, { domain: D, agent: 'agent.career_advisor', reviewBlock: false, lead: '' });
  const finance = (ctx: ReadContext) => conversationHead(ctx, { domain: 'finance', agent: 'agent.finance_advisor', reviewBlock: true, lead: LEAD });
  const joined = (head: string): string => (head ? `\n\n${head}` : '');

  test('jede Zeile, fehlende Zahlen und nichts: Zeichen für Zeichen, die Finanzen wie der letzte n8n-Berater', async () => {
    const progress = { ok: true, mode: 'new', phase: 'interview', parts_total: 3, parts_done: 1, current: { n: 2, section_key: 'targets' }, rollout_next: null };
    const prompt = (agent: string) => ({ id: 12, kind: 'topic', agent, label: 'targets: "Rolle"\nund \\ mehr' });
    // Daneben der Kopf der Job-Suche. Die offene Frage eines anderen Beraters fehlt darin.
    const rows: [Row, ...string[]][] = [
      [{ progress, open_prompt: null, open_points: null, other_plans: null },
        'progress: part 2 of 3 (targets) | 1 done | mode new | phase interview'],
      [{ progress: { ...progress, current: null, parts_done: 3, rollout_next: 'handoff' }, open_prompt: null, open_points: [], other_plans: '' },
        'progress: all 3 parts present | 3 done | mode new | phase interview | next handoff'],
      [{ progress: { ok: true, mode: 'existing', phase: 'publish' }, open_prompt: null, open_points: null, other_plans: null },
        'progress: all 0 parts present | 0 done | mode existing | phase publish'],
      [{ progress: { ok: true, mode: 'new', phase: 'interview', current: { n: 1, section_key: 'path' } }, open_prompt: null, open_points: null, other_plans: null },
        'progress: part 1 of 0 (path) | 0 done | mode new | phase interview'],
      [{ progress: { ok: false, reason: 'unresolved_sender' }, open_prompt: prompt('agent.career_advisor'), open_points: [{ id: 1, text: 'Gehalt klären' }, { id: 4, text: 'Ort' }], other_plans: 'finance, finance (draft)' },
        'open_prompt: topic "targets: \\"Rolle\\"\\nund \\\\ mehr" (12)', 'open_points: [1] Gehalt klären; [4] Ort', 'other_plans: finance, finance (draft)'],
      [{ progress: null, open_prompt: prompt('agent.finance_advisor'), open_points: null, other_plans: null }],
      [{ progress: null, open_prompt: { id: 3, kind: 'choice', agent: 'agent.career_advisor', label: null }, open_points: null, other_plans: null },
        'open_prompt: choice "" (3)'],
      [{ progress, open_prompt: prompt('agent.finance_advisor'), open_points: [{ id: 2, text: 'x' }], other_plans: 'career', review_block: 'review: zwei\nZeilen' },
        'progress: part 2 of 3 (targets) | 1 done | mode new | phase interview', 'open_points: [2] x', 'other_plans: career', 'review: zwei\nZeilen'],
      [{ progress: { ...progress, phase: 'change', current: null, changes: { new: ['Kurs "A"'], changed: ['Rolle'], removed: ['Ort'] }, rollout_next: 'handoff' }, open_prompt: null, waiting_card: { id: 7, kind: 'plan_change', label: 'Rolle' }, open_points: null, other_plans: null },
        'progress: small change to the published plan ("Kurs \\"A\\"", "Rolle", "Ort") | mode new | phase change | next handoff', 'waiting_card: plan_change "Rolle" (7)'],
      [{ progress: { ok: true, mode: 'existing', phase: 'change', changes: { new: [] } }, open_prompt: prompt('agent.career_advisor'), waiting_card: { id: 8, kind: 'check', label: null }, open_points: [{ id: 2, text: 'x' }], other_plans: null },
        'progress: small change to the published plan | mode existing | phase change', 'open_prompt: topic "targets: \\"Rolle\\"\\nund \\\\ mehr" (12)', 'waiting_card: check "" (8)', 'open_points: [2] x'],
      [{ progress: null, open_prompt: null, open_points: null, other_plans: null }],
    ];
    const tails = await values.recorded('Kopf je Zeile', () => rows.map(([row]) => financeTail(row)));
    assert.equal(tails.length, rows.length);
    for (const [i, [row, ...lines]] of rows.entries()) {
      assert.equal(await career(fake(async () => row)), lines.length ? ['## Conversation context', ...lines].join('\n') : '', JSON.stringify(row));
      assert.equal(joined(await finance(fake(async () => row))), tails[i], JSON.stringify(row));
    }
    assert.equal(await finance(fake(async () => rows.at(-1)![0])), `## Conversation context\n${LEAD}`);
  });

  test('Lesefehler: Es fehlen nur die gelesenen Zeilen, im Protokoll steht der Code', async () => {
    const { log, rows } = collectLog();
    const broken = fake(async () => { throw new KernError('db', 'db_unreachable'); }, log);
    assert.equal(await career(broken), '');
    assert.equal(await finance(broken), `## Conversation context\n${LEAD}`);
    assert.deepEqual(rows.map((r) => [r.event, r.fields.code]), [['db_error', 'db_unreachable'], ['db_error', 'db_unreachable']]);
  });

  test('gegen die Datenbank: kleine Änderung am gültigen Plan; geht der Nutzer den ganzen durch, zählt ein übernommener Teil nicht als erledigt', async () => {
    const both = async (chat: number): Promise<{ career: string; finance: string }> => {
      const ctx = await context(chat);
      const out = { career: await career(ctx), finance: await finance(ctx) };
      assert.equal(joined(out.finance), await values.recorded(`Kopf aus der Datenbank für ${chat}`, async () =>
        financeTail(plain((await admin.one<Row>(query(workflow('finance', 'agent.finance_advisor'), 'Advisor conversation read'), [JSON.stringify({ chat_id: String(chat), domain: 'finance' })]))!))));
      return out;
    };
    await save('situation', 'Heute', 'Gärtnerin in Teilzeit.');
    await save('targets', 'Rolle', 'Teamleitung im Gartenbau.', { open_points: ['Gehalt klären'] });
    await publishNow();
    await save('targets', 'Rolle', 'Teamleitung in einer Baumschule.');
    await save('goals_triggers', 'Rente', 'Mit 65 aufhören.', {}, OWNER, 'finance');
    await propose('path', [{ topic: 'Kurs', content: 'Meisterkurs belegen.' }]);
    await admin.many("UPDATE agent.chat_prompts SET status = 'open' WHERE status = 'queued'");
    const [prompt] = await prompts();
    const label = 'plan_change "does the plan change apply: Neu: Kurs · Geändert: Rolle"';
    assert.equal((await both(OWNER)).career, ['## Conversation context', 'progress: small change to the published plan ("Kurs", "Rolle") | mode existing | phase change',
      `open_prompt: ${label} (${prompt!.id})`, `waiting_card: ${label} (${prompt!.id})`, 'open_points: [1] Gehalt klären', 'other_plans: finance (draft)'].join('\n'));
    await admin.many("UPDATE agent.advisor_plans SET full_review = true WHERE status = 'draft'");
    await admin.many('DELETE FROM agent.chat_prompts');
    assert.equal((await both(OWNER)).career, '## Conversation context\nprogress: part 1 of 3 (situation) | 2 done | mode existing | phase talk\nopen_points: [1] Gehalt klären\nother_plans: finance (draft)');
    assert.equal(Object.keys((await plans())[1]!.interview_state).length, 3, 'der Entwurf enthält trotzdem den ganzen Plan');
    assert.equal((await both(PARTNER)).career, '## Conversation context\nprogress: part 1 of 3 (situation) | 0 done | mode fresh | phase none\nother_plans: finance (draft)');
    assert.equal(await career(await context(STRANGER)), '');
  });
});

describe('packageKnowledge', () => {
  type Piece = (what: string, re: RegExp) => Promise<string[]>;
  const k = packageKnowledge();
  const list = (raw: string): string[] => [...raw.matchAll(/'([^']*)'/g)].map((m) => m[1]!);
  // Ein Stück aus dem Text eines Ablaufs, je nach Muster mit mehreren Teilen.
  const [guide, monitor, morning, factsTool] = ['agent.guide', 'agent.monitor', 'core.cron_morning', 'agent.tool_set_context_facts'].map((name) => {
    const w = once(() => workflow('core', name));
    return (what: string, re: RegExp): Promise<string[]> => core.recorded(`${name}: ${what}`, () => (re.exec(w().text) ?? assert.fail(`${name}: ${what}`)).slice(1));
  }) as [Piece, Piece, Piece, Piece];

  test('wird einmal je Prozess gelesen', () => { assert.equal(packageKnowledge(), k); });

  test('Reihenfolgen wie in guide und der Morgen-Nachricht', async () => {
    for (const [steps, plans] of [await guide('Reihenfolgen', /order: \[([^\]]*)\], plan_order: \[([^\]]*)\]/), await morning('Reihenfolgen', /'order', jsonb_build_array\(([^)]*)\), 'plan_order', jsonb_build_array\(([^)]*)\)/)]) {
      assert.deepEqual([k.stepOrder, k.planOrder], [list(steps!), list(plans!)]);
    }
    assert.deepEqual(k.areaOrder, [...new Set(k.stepOrder.map((step) => step.split(':')[0]))]);
    assert.ok(k.stepOrder.length > 10 && k.planOrder.length > 1 && k.areaOrder.length > 3);
  });

  test('Ziele der Übergabe wie in guide und monitor', async () => {
    for (const [name, piece] of [['guide', guide], ['monitor', monitor]] as const) {
      const [built] = await piece('Ziele der Übergabe', /(\\n\\n## Hand-over targets.*?)' \}\}/);
      assert.equal(`\n\n${k.handoverTargets(name)}`, built!.replace(/\\n/g, '\n'), name);
    }
  });

  test('Sprachen und Haushalts-Kontexte wie in guide', async () => {
    assert.deepEqual([k.languages.join('|')], await guide('Sprachen', /ONLY one of ([a-z|]+) and/));
    assert.deepEqual([k.householdContexts.join(', ')], await guide('Haushalts-Kontexte', /a package household profile \(([^)]+)\)/));
  });

  test('Berater-Domänen, Methoden und Lese-Sichten wie in monitor', async () => {
    assert.deepEqual([[...k.advisorDomains, 'general'].join(' | ')], await monitor('Domänen', /Domain bucket: ([a-z |]+) \(/));
    assert.deepEqual(k.advisorDomains.map((d) => k.advisorPackage(d)), [...k.advisorDomains]);
    assert.equal(k.advisorPackage('general'), null);
    const methods = Object.entries(k.monitorMethods);
    assert.deepEqual([[...methods.map(([m]) => m), 'sql', 'web_search', 'none'].join(' | ')], await monitor('Methoden', /'([^'\n]* \| sql \| web_search \| none)'/));
    const [available] = await monitor('Angaben der Methoden', /(available: .*)/);
    assert.ok(available!.startsWith(`available: ${methods.map(([m, x]) => `${m} (package ${x.package}) ${x.paramsDescription}`).join('; ')}`), available);
    const [views] = await monitor('Lese-Sichten', /preferred first stop, per package - finance: ([^)]*)\)/);
    assert.deepEqual(k.readSurface, views!.split(', '));
  });

  test('Kontext zu Paket wie in der Fakten-Karte; Unbekanntes gehört zum Kern', async () => {
    const map = JSON.parse((await factsTool('Kontext zu Paket', /\((\{"career_profile"[^}]*\})\[c\]/))[0]!) as Record<string, string>;
    assert.ok(Object.keys(map).length > 2);
    for (const [name, pkg] of Object.entries(map)) assert.equal(k.contextPackage(name), pkg, name);
    assert.deepEqual([k.contextPackage('family'), k.contextPackage('fremd')], ['core', 'core']);
  });
});
