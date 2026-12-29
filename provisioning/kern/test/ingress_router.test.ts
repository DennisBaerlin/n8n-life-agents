// Der Verteiler aus den Manifesten: Ansicht, Agent und Merker, jeweils gegen den gebauten Ablauf agent.orchestrator.main_route.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { runInNewContext } from 'node:vm';
import { runtimeFlags } from '../src/ingress/flags.ts';
import { manifestView } from '../src/ingress/manifest_view.ts';
import { routerAgent } from '../src/ingress/router.ts';
import type { Turn } from '../src/ingress/turn.ts';
import type { ManifestView } from '../src/ingress/types.ts';
import { loadRegistry } from '../src/loader.ts';
import { REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import { KernError } from '../src/types.ts';
import type { Db, FnName, Json, JsonObject, ReadContext, Sender } from '../src/types.ts';
import { CHILD, collectLog, freshDb, household, OWNER, PARTNER, REPO, seedRegistries } from './helpers.ts';
import { builtNodes, coreValues, evaluate, nodeOf, once } from './tool_bench.ts';
import type { Items, Node } from './tool_bench.ts';

const PACKAGES = join(REPO, 'packages');
const ALL = ['core', 'finance', 'career', 'estate', 'paperless'];
const view = (...installed: string[]): ManifestView => manifestView({ packagesDir: PACKAGES, installed: new Set(installed) });
const NODES = once(() => builtNodes('core', 'agent.orchestrator.main_route'));
const paramsOf = (name: string): Node['parameters'] => nodeOf(NODES(), name).parameters;
const values = coreValues('ingress_router');
after(() => { values.check(); });
const TURN: Turn = { v: 1, mode: 'router', update_id: 7, message_id: 3, run_at: '2026-06-11 10:00', lang: 'de', smalltalk: null, has_file: false, next: null, previous: null };

let t: Awaited<ReturnType<typeof freshDb>>;
before(async () => {
  t = await freshDb();
  await household(t.admin);
  for (const pkg of ['finance', 'career', 'estate']) await seedRegistries(t.admin, pkg);
});
after(async () => { await t?.drop(); });

test('Ansicht der Manifeste: nur installierte Pakete, in der Reihenfolge des Baus', () => {
  const m = view(...ALL);
  assert.deepEqual(m.routed.map((a) => [a.name, a.package, a.audience, a.emptyOk]), [
    ['finance', 'finance', 'adults', false], ['finance_advisor', 'finance', 'adults', true], ['monitor', 'core', 'adults', false], ['guide', 'core', 'all', false],
    ['career_advisor', 'career', 'adults', true], ['estate_advisor', 'estate', 'adults', true], ['paperless_assistant', 'paperless', 'adults', false]]);
  assert.deepEqual([m.attachmentFallback, [...m.handoffAgent]], ['finance', [['finance_advisor', 'finance']]]);
  assert.deepEqual([...m.advisors], [['career_advisor', { domain: 'career', agent: 'career_advisor', handoffAgent: null, planStep: true }], ['estate_advisor', { domain: 'estate', agent: 'estate_advisor', handoffAgent: null, planStep: false }],
    ['finance_advisor', { domain: 'finance', agent: 'finance_advisor', handoffAgent: 'finance', planStep: true }]]);
  assert.deepEqual([...m.onboardingAgent], [['career', 'career_advisor'], ['estate', 'estate_advisor'], ['finance', 'finance']]);
  assert.deepEqual([...m.commands].map(([cmd, c]) => [cmd, c.agent, c.package, c.task.length > 100]), [['/notfall', 'estate_advisor', 'estate', true]]);
  assert.deepEqual(m.languages.map((l) => l.code), ['de', 'en', 'ko']);
  assert.ok(m.languages.every((l) => l.name));

  const few = view('core', 'estate', 'gibt_es_nicht');
  assert.deepEqual([few.routed.map((a) => a.name), few.attachmentFallback, few.handoffAgent.size, [...few.advisors.keys()], [...few.onboardingAgent.keys()]], [['monitor', 'guide', 'estate_advisor'], null, 0, ['estate_advisor'], ['estate']]);
  assert.equal(view('core').commands.size, 0);
});

test('Verteiler wie der gebaute Agent: Modell, Runden, Gedächtnis, Kontext, Ziele und ihr Auftrag', async () => {
  const def = routerAgent(view(...ALL));
  assert.deepEqual({
    models: [JSON.stringify([def.model.maxTokens, def.model.effort])], configKeys: [def.model.configKey], usageName: def.usageName,
    rounds: def.maxIterations, memory: [`agent.${def.memory!.name}_chat_memory`, def.memory!.turns], context: { agent_name: def.context.agentName, include_manifest: String(def.context.manifest) },
  }, await values.recorded('Agent', () => {
    const [agent, memory] = [paramsOf('Orchestrator agent').options!, paramsOf('Postgres Chat Memory')];
    const models = NODES().filter((n) => n.type.endsWith('.lmChatAnthropic')).map((n) => JSON.stringify([n.parameters.options!.maxTokensToSample, n.parameters.options!.effort]));
    const configKeys = [...JSON.stringify(NODES().filter((n) => n.type.endsWith('.modelSelector'))).matchAll(/\.json\.model\.(\w+)/g)].map((x) => x[1]!);
    return { models: [...new Set(models)], configKeys: [...new Set(configKeys)], usageName: /^=<<la-wf:(.+?)>>\n/.exec(agent.systemMessage!)![1]!,
      rounds: agent.maxIterations as number, memory: [memory.tableName!, memory.contextWindowLength!], context: paramsOf('Load Agent Context').workflowInputs!.value as { agent_name: string; include_manifest: string } };
  }));
  assert.equal(def.emptyOk, undefined);

  const shipped = once(() => NODES().filter((n) => n.type.endsWith('.toolWorkflow') && n.name.startsWith("Call 'agent.")));
  assert.deepEqual(Object.fromEntries(def.tools.map((b) => ('agent' in b ? [b.agent, b.description] : []))), await values.recorded('Ziele', () => Object.fromEntries(shipped().map((n) => [/'agent\.(.+)'/.exec(n.name)![1]!, n.parameters.description]))));
  assert.deepEqual(def.tools.map((b) => 'agent' in b && b.agent), await values.recorded('Reihenfolge der Ziele', () => shipped().map((n) => /'agent\.(.+)'/.exec(n.name)![1]!)));
  for (const previous of [null, { agent: 'agent.finance_advisor', agents: ['callagentfinanceadvisor'], reply: 'Zwei "Wege"\nstehen offen.' }]) {
    for (const [i, { agent }] of (def.tools as { agent: string }[]).entries()) {
      const want = await values.recorded(`Auftrag an ${agent}${previous ? ' nach finance_advisor' : ''}`, () =>
        evaluate(shipped()[i]!.parameters.workflowInputs!.value!.task!, { 'Agent input': { chat_message: 'Und jetzt?' }, 'Previous specialist': { prev: previous } }));
      assert.equal(def.childTask!({ task: 'Und jetzt?', turn: { ...TURN, previous } } as unknown as ReadContext, agent), want, agent);
    }
  }

  // Ein Agent ohne Datei im Kern fällt nur aus den Werkzeugen, der Verteiler bleibt.
  const m = view('core', 'career');
  const load = (v: ManifestView, installed: string[]) => loadRegistry({ packagesDir: PACKAGES, installed: new Set(installed), log: () => {}, built: [{ package: 'core', audience: 'all', def: routerAgent(v) }] });
  const registry = await load(m, ['core', 'career']);
  const bound = (r: typeof registry) => r.agents.get('orchestrator')!.tools.map((b) => ('agent' in b ? b.agent : ''));
  assert.deepEqual([bound(registry), registry.agents.get('orchestrator')!.audience, registry.problems], [['monitor', 'guide', 'career_advisor'], 'all', []]);
  const gone = await load({ ...m, routed: [...m.routed, { ...m.routed[0]!, name: 'gibt_es_nicht' }] }, ['core', 'career']);
  assert.deepEqual([bound(gone), gone.problems.map((p) => p.problem)], [['monitor', 'guide', 'career_advisor'], ['tool_missing: gibt_es_nicht']]);
});

test('Unbrauchbare Antwort wie im Gateway, durch das der Kern nicht geht: nur die Signal-Zeile oder ein Aufruf als Text', () => {
  const src = readFileSync(join(REPO, 'provisioning/llm_gateway/server.js'), 'utf8');
  const [from, to] = [src.indexOf('const SIGNAL_ONLY'), src.indexOf('function isEmptyReply')];
  const rule = /return !text\.trim\(\) \|\| (.+);/.exec(src.slice(to))![1]!;
  const shipped = runInNewContext(`${src.slice(from, to)}(text) => ${rule}`) as (text: string) => boolean;
  const { unusable } = routerAgent(view(...ALL));
  for (const [text, want] of [
    ['FRAME', true], ['**noframe love**\nNEXT_STEP\nHANDOVER\nCHOICES a | b', true], ['Call_agent_finance_\n\nWas steht an?', true], ['Moment.\n`Call_agent_guide`', true],
    ['FRAME\nIch schaue nach.', false], ['FRAME\nHANDOVER: finance', false], ['Call_agent_finance_\nHANDOVER: finance', false], ['Ich frage Call_agent_finance_ dazu.', false], ['Hallo Erika.', false],
  ] as const) assert.deepEqual([unusable!(text), shipped(text)], [want, want], text);
});

// ---- Merker -----------------------------------------------------------------------------------------------------------
// Prompt des gebauten Agenten mit diesen Ausgaben der Knoten, ohne Grundtext und Sprachregel.
function shippedFlags(items: Items): string {
  const message = paramsOf('Orchestrator agent').options!.systemMessage!;
  const [from, to] = [message.indexOf('{{'), message.lastIndexOf('}}')];
  assert.equal(message.slice(to + 2), `\n\n${REPLY_LANGUAGE_RULE}`);
  return (evaluate(`=${message.slice(from, to + 2)}`, { 'Load Agent Context': { system_prompt: '' }, ...items }) as string).trim();
}

test('Merker zeichengleich zum gebauten Prompt; fällt eine Quelle aus, steht dort none', async () => {
  const SENDER: Sender = { chat_id: '1', person_id: 'p', role: 'owner', is_owner: true, lang: 'de' };
  interface Sources { pins?: JsonObject; who?: JsonObject; step?: JsonObject; update?: JsonObject; role?: string | null }
  const asked: Record<string, JsonObject> = {};
  const flags = async ({ pins = {}, who = { sender: {} }, step = {}, update = {}, role = 'owner' }: Sources, broken?: string) => {
    const { log, rows } = collectLog();
    const rowsOf: Record<string, JsonObject> = { 'core.fn_advisor_pins': pins, 'agent.fn_ingress_context': who, 'core.fn_get_next_step': step, update };
    const get = async (name: string): Promise<JsonObject> => { if (name === broken) throw new KernError('db', 'db_unreachable'); return rowsOf[name] ?? assert.fail(name); };
    const db = { as: (r: string) => { assert.equal(r, 'host'); return { fn: (name: FnName, p: JsonObject) => { asked[name] = p; return get(name); }, one: () => get('update') }; } } as unknown as Db;
    return { text: await runtimeFlags({ runId: 'r', chatId: '1', task: 'Hallo', sender: { ...SENDER, role }, db, log, turn: { ...TURN, smalltalk: 'greeting' } } as unknown as ReadContext, view(...ALL)), rows };
  };
  const shipped = (what: string, { pins = {}, who = { sender: {} }, step = {}, update = {}, role = 'owner' }: Sources) => values.recorded(what, () => shippedFlags({
    'Interview pin': pins, 'Followup pin': { followup_agent: update.agent ?? null }, 'Onboarding pin': { onboarding_in_progress: who.onboarding_in_progress ?? null },
    'Resolve sender': { ...who, sender: { ...(who.sender as JsonObject), role } }, 'Next step': { step } }));
  const full: Sources = {
    pins: { open_prompt_agent: 'agent.guide', interview_advisor: 'agent.career_advisor', paused_advisor: 'agent.estate_advisor' }, update: { agent: 'agent.finance' },
    who: { sender: { full_name: 'Erika Mustermann', persona: 'butler' }, user_style: 'emoji', daypart: 'evening', onboarding_in_progress: true },
    step: { kind: 'section', label: 'Konten "und"\r\nDepots', state: 'open', offer: true, example: 'Was ist\n"offen"?' },
  };
  for (const s of [{}, full, { step: { kind: 'plan', label: 'Finanzplan', state: 'draft', offer: false } }, { step: { kind: 'plan', label: 'Konten', state: 'first' } }, { step: { kind: 'section' } },
    { step: { kind: 'wait', example: '' } }, { step: { kind: 'none', example: 'Wie geht es?' } }, { role: null }] satisfies Sources[]) assert.equal((await flags(s)).text, await shipped(`Merker ${JSON.stringify(s)}`, s), JSON.stringify(s));

  const items = { 'Trigger normalize': { message: { chat: { id: 1 }, text: 'Hallo' } }, 'Resolve sender': { smalltalk: 'greeting', sender: { person_id: 'p', role: null } } };
  for (const [name, node] of [['core.fn_advisor_pins', 'Interview pin'], ['core.fn_get_next_step', 'Next step']] as const) {
    assert.deepEqual(asked[name], await values.recorded(node, () => JSON.parse(evaluate(paramsOf(node).options!.queryReplacement!, items) as string) as JsonObject), name);
  }

  for (const [source, without] of [['core.fn_advisor_pins', { ...full, pins: {} }], ['agent.fn_ingress_context', { ...full, who: { sender: {} } }], ['core.fn_get_next_step', { ...full, step: {} }], ['update', { ...full, update: {} }]] as const) {
    const { text, rows } = await flags(full, source);
    assert.equal(text, await shipped(`Merker ohne ${source}`, without), source);
    assert.deepEqual(rows.map((r) => [r.event, r.fields.code]), [['ingress_error', 'db_unreachable']], source);
  }
});

test('Merker aus der echten Datenbank: dieselben Werte wie die Abfragen des gebauten Ablaufs', async () => {
  const { log, rows } = collectLog();
  const m = view(...ALL);
  await t.admin.many("UPDATE agent.guide_onboarding_state SET status = 'unknown' WHERE section_key = (SELECT min(section_key) FROM agent.guide_onboarding_state)");
  await t.admin.many(`INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, message_id, state, lead_id, attempts, payload, result)
    VALUES (7, 'message', 'solo', $1, $1, 3, 'working', 7, 1, '{}', '{"agent":"agent.guide"}')`, [String(OWNER)]);
  const texts = new Set<string>();
  for (const [chat, update_id] of [[OWNER, 7], [PARTNER, 8], [CHILD, 8]] as const) for (const text of ['Hallo', '/start']) {
    const { sender } = await t.admin.fn<{ sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'orchestrator', chat_id: String(chat), task: text });
    const { smalltalk } = (await t.admin.one<{ smalltalk: string | null }>('SELECT core.fn_smalltalk_kind($1) AS smalltalk', [text]))!;
    const got = await runtimeFlags({ runId: 'r', chatId: String(chat), sender, task: text, db: t.db, log, turn: { ...TURN, update_id, smalltalk } } as unknown as ReadContext, m);
    // Die Tageszeit hängt an der Uhr des Laufs.
    const timeless = (flags: string): string => flags.replace(/^(daypart: )\w+$/m, '$1…');
    assert.equal(timeless(got), await values.recorded(`Datenbank ${chat} ${text}`, async () => {
      const items: Record<string, JsonObject> = { 'Trigger normalize': { message: { chat: { id: chat }, from: { id: chat }, text } }, 'Followup pin': { followup_agent: update_id === 7 ? 'agent.guide' : null } };
      for (const name of ['Resolve sender', 'Interview pin', 'Onboarding pin', 'Next step']) {
        const { query, options } = paramsOf(name);
        items[name] = (await t.admin.one<Record<string, Json>>(query!.replace(/^=/, ''), options?.queryReplacement ? [evaluate(options.queryReplacement, items)] : []))!;
      }
      return timeless(shippedFlags(items));
    }), `${chat} ${text}`);
    texts.add(got);
  }
  assert.ok(texts.size >= 4 && [...texts].some((x) => x.includes('next_step: "')), [...texts].join('\n\n'));
  assert.deepEqual(rows, []);
});
