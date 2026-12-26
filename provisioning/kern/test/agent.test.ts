import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { chatText, contextFor, HANDOVER_LINE, makeRunner, MARKER_LINES, MORE_THAN_ONE_SENTENCE, withTask, type RunnerDeps, type StoppableRunner } from '../src/agent.ts';
import { loadRegistry, specialistNames } from '../src/loader.ts';
import { makeModel } from '../src/model.ts';
import { buildSystem } from '../src/prompt.ts';
import { makeServices } from '../src/services.ts';
import { KernError, type AgentDef, type Db, type FnName, type Json, type JsonObject, type LoadedAgent, type ModelRequest, type Queryable, type Registry, type RunFrame, type Sender, type TelegramOut } from '../src/types.ts';
import { CHILD, collectLog, FIXTURE_PACKAGES, freshDb, household, mocks, OWNER, PARTNER, REPO, STRANGER, text, type Mocks } from './helpers.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
let m: Mocks;
let registry: Registry;
const call = (tool: string, args: JsonObject = {}) => ({ tool, args });
const SPECIALISTS = await specialistNames(join(REPO, 'packages'));
const NO_FILES: RunnerDeps['files'] = { fetch: () => Promise.reject(new Error('keine Datei erwartet')) };
const secretOf = (pkg: string) => (name: string): string => `${pkg}/${name}`;
const NOTE = { title: 'Gärtnerin', employer: 'Beispiel GmbH' };
before(async () => {
  t = await freshDb();
  await household(t.admin);
  registry = await loadRegistry({ packagesDir: FIXTURE_PACKAGES, log: () => {} });
  const scenario = (match: string, calls: JsonObject[], more: JsonObject = {}): JsonObject => ({ match: `kern: ${match}`, per_run: true, calls, final: `Antwort ${match}`, final_router: `Router ${match}`, ...more });
  m = await mocks([
    scenario('liste', [call('Call_agent_demo_agent'), call('tool_list_notes')]),
    scenario('karte', [call('Call_agent_demo_agent'), call('tool_list_notes'), call('tool_note_info', NOTE)], { thinking_binding: true }),
    scenario('doppelt', [call('Call_agent_demo_agent'), call('tool_note_info', NOTE), call('tool_note_self', NOTE)]),
    scenario('dienst', [call('tool_lookup', { query: 'x' })]),
    scenario('endlos', Array.from({ length: 9 }, () => call('tool_list_notes'))),
    scenario('langsam', [], { delay_ms: 1500 }),
    scenario('marken', [], { final: 'Erster Satz.\nHandover: morgen früh\nNoch einer.\nCHOICES Ja | Nein\nnext_step' }),
    scenario('stumm', [], { final: 'NO_REPLY' }),
    scenario('abgabe', [], { final: 'HANDOVER: finance' }),
    scenario('weitergabe', [], { final: 'Ich gebe das an die Finanzen weiter.\nHANDOVER: finance' }),
    scenario('teilabgabe', [], { final: 'Die Notiz steht. Die Buchung gebe ich weiter.\nHANDOVER: finance' }),
    scenario('zeichen', [], { final: 'a\u0000b \ud83d' }),
  ]);
});
after(async () => { await m.stop(); await t.drop(); });

interface Setup { db?: Db; agents?: Record<string, (a: LoadedAgent) => LoadedAgent>; runTool?: RunnerDeps['runTool']; parkAndSend?: RunnerDeps['parkAndSend']; tgFails?: boolean; runMs?: number }
let open: { runner: StoppableRunner; close(): Promise<void> }[] = [];
afterEach(async () => { for (const o of open) await o.close(); open = []; });

const def = (change: Partial<AgentDef>) => (a: LoadedAgent): LoadedAgent => ({ ...a, def: { ...a.def, ...change } });
function setup(o: Setup = {}) {
  const db = o.db ?? t.db;
  const { log, rows } = collectLog();
  const sent: [string, string][] = [];
  const alerts: [string, string, string | undefined][] = [];
  const later: string[] = [];
  const parked: { frames: RunFrame[]; sender: Sender }[] = [];
  const ran: string[] = [];
  const asked: ModelRequest[] = [];
  const agents = new Map(registry.agents);
  for (const [name, change] of Object.entries(o.agents ?? {})) agents.set(name, change(agents.get(name)!));
  const reg: Registry = { ...registry, agents };
  const tg = { sendText: (chat: string, s: string) => { if (o.tgFails) return Promise.reject(new KernError('telegram', 'tg_403')); sent.push([chat, s]); return Promise.resolve([1]); } } as unknown as TelegramOut;
  const model = makeModel({ baseUrl: m.modelUrl, apiKey: 'test-fake-key', keepAliveHours: 0 }, { db: t.db, log });
  const http = {} as RunnerDeps['http'];
  const { create } = model;
  model.create = (req) => { asked.push({ ...req, messages: [...req.messages] }); return create(req); };
  const runner = makeRunner({
    registry: reg, db, model, http, files: NO_FILES, secrets: secretOf, services: makeServices({ registry: reg, db, log }), tg, log, specialists: SPECIALISTS, ...(o.runMs ? { runMs: o.runMs } : {}),
    settleLater: (id) => { later.push(id); },
    alert: (where: string, err: unknown, run?: string) => { alerts.push([where, err instanceof KernError ? err.code : 'unexpected', run]); return Promise.resolve(); },
    runTool: o.runTool ?? (async (tool, input, ctx, id) => {
      ran.push(tool.name);
      if (tool.def.kind === 'read') return { kind: 'result', value: await tool.def.run(input as never, ctx) as Json };
      const { seq } = await db.as('host').fn<{ seq: number }>('agent.fn_run_step', { run_id: ctx.runId, kind: 'card', ref: id, name: tool.name });
      return { kind: 'park', frames: [], request: { kind: 'write', tool: tool.key, tool_use_id: id, input, params: input, tier: tool.tier!, stage: 'owner', gate_id: `kern-${ctx.runId}-${seq}`, summary: {} as never } };
    }),
    parkAndSend: o.parkAndSend ?? (async (frames, sender) => {
      // Durch jsonb wie beim echten Parken.
      const row = await t.admin.one<{ f: RunFrame[] }>('SELECT $1::jsonb AS f', [JSON.stringify(frames)]);
      parked.push({ frames: row!.f, sender });
      return { parked: true, token: 'tok' };
    }),
  });
  open.push({ runner, close: async () => { await runner.stop(0); await model.close(); } });
  return { runner, sent, alerts, later, parked, ran, rows, asked, registry: reg };
}
// Speichert wie write_tool.write: beide Schritte, der zweite mit dem Ergebnis.
async function save(frame: RunFrame): Promise<void> {
  const step = { run_id: frame.run_id, ref: frame.pending.tool_use_id };
  await t.admin.fn('agent.fn_run_step', { ...step, kind: 'write_started', name: 'demo:note' });
  await t.admin.fn('core.fn_run_write_finished', { ...step, ok: true, content: { ok: true } });
}
// Zugang, bei dem einzelne Aufrufe scheitern; match prüft Name der fn bzw. SQL-Text.
function broken(match: (what: string, p?: JsonObject) => boolean): Db {
  return { ...t.db, as: (role) => {
    const q = t.db.as(role);
    const no = () => Promise.reject(new KernError('db', 'db_unreachable'));
    return { many: (s, p) => (match(s) ? no() : q.many(s, p)), one: (s, p) => (match(s) ? no() : q.one(s, p)), fn: (n: FnName, p: JsonObject) => (match(n, p) ? no() : q.fn(n, p)) } as Queryable;
  } };
}
const run = (id: string) => t.admin.one<JsonObject>('SELECT state, error_code, output, deliver FROM agent.runs WHERE run_id = $1', [id]);
const childOf = (id: string) => t.admin.one<{ run_id: string; state: string; error_code: string | null; output: string }>('SELECT run_id, state, error_code, output FROM agent.runs WHERE parent_run_id = $1', [id]);
const lastRun = () => t.admin.one<{ run_id: string; state: string; error_code: string | null }>('SELECT run_id, state, error_code FROM agent.runs ORDER BY started_at DESC, depth DESC LIMIT 1');
const calls = (match: string) => m.modelCalls().filter((c) => String(c.task).includes(match)).length;
const request = (task: string, more: { agent?: string; chat?: number | string; deliver?: 'telegram' | 'poll' } = {}) =>
  ({ agent: more.agent ?? 'demo_router', task: `kern: ${task}`, chat_id: String(more.chat ?? OWNER), deliver: more.deliver ?? 'telegram' as const });

test('Verteiler, Fach-Agent, Lese-Werkzeug: eine Antwort, beide Läufe beendet, beide Gedächtnisse', async () => {
  const s = setup();
  const r = await s.runner.start(request('liste'));
  assert.ok(r.status === 'done', JSON.stringify([r, s.rows]));
  assert.equal(r.output, 'Router liste');
  assert.deepEqual(s.sent, [[String(OWNER), 'Router liste']]);
  assert.deepEqual(await run(r.run_id), { state: 'done', error_code: null, output: 'Router liste', deliver: 'telegram' });
  assert.equal((await childOf(r.run_id))!.output, 'Antwort liste');
  assert.deepEqual(r.steps.map((n) => [n.tool, n.input, n.result]), [['Call_agent_demo_agent', {}, { output: 'Antwort liste' }]]);
  assert.deepEqual(s.ran, ['list_notes']);
  assert.deepEqual(s.alerts, []);
  for (const name of ['demo_router', 'demo_agent']) {
    const memory = await t.admin.fn<{ messages: { role: string }[] }>('agent.fn_memory_window', { memory: name, session: String(OWNER), turns: 6 });
    assert.deepEqual(memory.messages.map((x) => x.role), ['user', 'assistant', 'user', 'assistant'], name);
  }
});

test('Aufgabe des Fach-Agenten ist die Nachricht des Nutzers, Beschreibung aus dem Manifest', async () => {
  const seen: JsonObject[] = [];
  const s = setup({ runTool: (_t, _i, ctx) => { seen.push({ task: ctx.task, depth: ctx.depth, agent: ctx.agent, chat: ctx.chatId, role: ctx.sender.role }); return Promise.resolve({ kind: 'result', value: [] }); } });
  await s.runner.start(request('liste', { deliver: 'poll' }));
  assert.deepEqual(seen, [{ task: 'kern: liste', depth: 1, agent: 'demo_agent', chat: String(OWNER), role: 'owner' }]);
  assert.deepEqual(s.sent, [], 'poll sendet nicht');
});

test('Karte über zwei Ebenen: Rahmen von oben nach unten, danach eine Antwort und alle Notizen im Gedächtnis', async () => {
  const s = setup();
  const r = await s.runner.start(request('karte', { chat: PARTNER }));
  assert.ok(r.status === 'parked', JSON.stringify([r, s.rows]));
  assert.deepEqual(s.sent, []);
  const { frames, sender } = s.parked[0]!;
  assert.deepEqual(frames.map((f) => [f.agent, f.depth, f.task, f.pending.kind, f.snapshot.iterations, f.snapshot.maxIterations]),
    [['demo_router', 0, 'kern: karte', 'agent', 1, 4], ['demo_agent', 1, 'kern: karte', 'write', 2, 8]]);
  assert.equal(frames[0]!.run_id, r.run_id);
  await save(frames[1]!);
  const n = calls('kern: karte');
  const done = await s.runner.continueChain(frames, sender, 'telegram', { value: { ok: true, id: 7 } });
  assert.ok(done.status === 'done', JSON.stringify([done, s.rows]));
  assert.equal(calls('kern: karte') - n, 2, 'Denkblöcke passen noch, kein Neuversuch');
  assert.deepEqual(s.sent, [[String(PARTNER), 'Router karte']]);
  const child = await childOf(r.run_id);
  assert.equal(child!.state, 'done');
  const memory = await t.admin.fn<{ messages: Json }>('agent.fn_memory_window', { memory: 'demo_agent', session: String(PARTNER), turns: 6 });
  assert.match(JSON.stringify(memory.messages), /tool_list_notes.*tool_note_info/);
  const steps = await t.admin.many<{ kind: string }>('SELECT kind FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [child!.run_id]);
  assert.deepEqual(steps.map((x) => x.kind), ['model', 'tool', 'model', 'card', 'write_started', 'write_finished', 'tool', 'model']);
});

test('Anfrage ans Modell: Prompt, Grenzen und Modell des Agenten, Fenster des Gedächtnisses', async () => {
  await t.admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content) VALUES ('kern_demo_rules', 't', 'demo_agent', 'static', 'Regeln des Musters')`);
  for (let i = 1; i <= 8; i++) await t.admin.fn('agent.fn_memory_append', { memory: 'demo_agent', session: 'test_fenster', user: `Frage ${i}`, assistant: `Antwort ${i}` });
  const s = setup();
  // Ein Test-Chat sieht den Haushalt nicht; das Fenster gehört zum Agenten, nicht zum Tor.
  const open = setup({ agents: { demo_agent: (a) => ({ ...a, audience: 'all' }) } });
  assert.equal((await open.runner.start({ agent: 'demo_agent', task: 'kern: liste', chat_id: 'test_fenster', deliver: 'poll' })).status, 'done');
  const window = open.asked[0]!.messages;
  assert.deepEqual([window.length, JSON.stringify(window[0]).includes('Frage 3'), window.at(-1)!.content], [13, true, 'kern: liste'], '6 Austausche und der Auftrag');

  const r = await s.runner.start(request('karte'));
  assert.equal(r.status, 'parked');
  const agent = s.registry.agents.get('demo_agent')!;
  const { frames, sender } = s.parked[0]!;
  const system = await buildSystem(agent.def, contextFor({ registry, db: t.db, model: {} as never, http: {} as never, files: NO_FILES, secrets: secretOf, tg: {} as never, log: () => {} }, frames[1]!, sender, new AbortController().signal));
  assert.match(system, /Regeln des Musters/);
  const id = (await t.admin.one<{ id: string }>("SELECT m.n8n_model_id AS id FROM core.config c JOIN agent.ai_models m ON m.model_key = c.value WHERE c.category = 'model' AND c.key = 'demo_agent'"))!.id;
  const first = s.asked.find((q) => q.usageName === 'agent.demo_agent')!;
  assert.deepEqual([first.system, first.model, first.maxTokens, first.effort], [system, id, 1024, 'low']);
  assert.deepEqual([s.asked[0]!.usageName, s.asked[0]!.maxTokens], ['agent.demo_router', 512]);

  // Nach der Karte gelten Anfang und Modell von vorher: Die Signatur eines Denkblocks passt nur dazu.
  await t.admin.many("UPDATE agent.core_contexts SET content = 'Neue Regeln' WHERE name = 'kern_demo_rules'");
  const before = await t.admin.many<{ key: string; value: string }>("SELECT key, value FROM core.config WHERE category = 'model' AND key LIKE 'demo\\_%'");
  await t.admin.many("UPDATE core.config SET value = (SELECT model_key FROM agent.ai_models WHERE model_key <> value AND n8n_model_id IS NOT NULL ORDER BY 1 LIMIT 1) WHERE category = 'model' AND key LIKE 'demo\\_%'");
  try {
    assert.notEqual((await t.admin.one<{ id: string }>("SELECT m.n8n_model_id AS id FROM core.config c JOIN agent.ai_models m ON m.model_key = c.value WHERE c.category = 'model' AND c.key = 'demo_agent'"))!.id, id);
    const later = setup();
    await save(frames[1]!);
    assert.equal((await later.runner.continueChain(frames, sender, 'poll', { value: { ok: true } })).status, 'done');
    assert.deepEqual(later.asked.map((q) => [q.usageName, q.system, q.model]), [['agent.demo_agent', system, id], ['agent.demo_router', frames[0]!.snapshot.system, frames[0]!.snapshot.model]]);
  } finally {
    for (const c of before) await t.admin.many("UPDATE core.config SET value = $2 WHERE category = 'model' AND key = $1", [c.key, c.value]);
    await t.admin.many("DELETE FROM agent.core_contexts WHERE name = 'kern_demo_rules'");
  }
});

test('Ergebnis des Schreibvorgangs mit Zeichen, die PostgreSQL nicht speichert: der Lauf geht weiter', async () => {
  const s = setup();
  await s.runner.start(request('karte'));
  const { frames, sender } = s.parked[0]!;
  await save(frames[1]!);
  const done = await s.runner.continueChain(frames, sender, 'telegram', { value: { ok: true, titel: 'x\u0000y \ud83d' } });
  assert.equal(done.status, 'done', JSON.stringify([done, s.rows]));
  const step = await t.admin.one<{ r: JsonObject }>("SELECT content->'result' AS r FROM agent.run_steps WHERE run_id = $1 AND kind = 'tool' ORDER BY seq DESC LIMIT 1", [frames[1]!.run_id]);
  assert.deepEqual(step!.r, { ok: true, titel: 'xy \ufffd' });
});

test('Bestätigung des Beendens geht verloren: die Antwort kommt trotzdem, auch die eines Tores', async () => {
  const lossy: Db = { ...t.db, as: (role) => ({ ...t.db.as(role), fn: async (name, p) => {
    const r = await t.db.as(role).fn(name, p);
    if (name === 'agent.fn_run_finish') throw new KernError('db', 'db_unreachable');
    return r as never;
  } }) };
  const s = setup({ db: lossy });
  const r = await s.runner.start(request('liste'));
  assert.equal(r.status, 'done', JSON.stringify([r, s.rows]));
  const refused = await s.runner.start(request('liste', { agent: 'demo_agent', chat: CHILD }));
  assert.equal(refused.status, 'refused');
  assert.deepEqual([s.sent, s.alerts, s.later], [[[String(OWNER), 'Router liste'], [String(CHILD), text('core.dispatch.household_only')]], [], []]);
  const failing = setup({ db: lossy, agents: { demo_agent: def({ maxIterations: 2 }) } });
  assert.equal((await failing.runner.start(request('endlos', { agent: 'demo_agent' }))).status, 'failed');
  assert.deepEqual([failing.sent, failing.later], [[[String(OWNER), text('core.dispatch.no_answer')]], []], 'auch ein gescheiterter Lauf meldet sich');
});

test('Antwort des Modells mit Zeichen, die PostgreSQL nicht speichert: sie kommt gesäubert an', async () => {
  const s = setup();
  const r = await s.runner.start(request('zeichen', { agent: 'demo_agent' }));
  assert.equal(r.status, 'done', JSON.stringify([r, s.rows]));
  assert.deepEqual(s.sent, [[String(OWNER), 'ab \ufffd']]);
});

test('zweite Karte beim Weitermachen parkt wieder die ganze Kette', async () => {
  const s = setup();
  await s.runner.start(request('doppelt'));
  await save(s.parked[0]!.frames[1]!);
  const again = await s.runner.continueChain(s.parked[0]!.frames, s.parked[0]!.sender, 'telegram', { value: { ok: true } });
  assert.equal(again.status, 'parked');
  const { frames, sender } = s.parked[1]!;
  assert.deepEqual(frames.map((f) => f.agent), ['demo_router', 'demo_agent']);
  assert.equal(frames[1]!.pending.kind === 'write' && frames[1]!.pending.tool, 'demo:note_self');
  assert.equal(frames[1]!.notes.length, 1);
  assert.equal((await s.runner.continueChain(frames, sender, 'poll', { value: { ok: false, cancelled: true } })).status, 'done');
});

test('Karte ließ sich nicht öffnen: der Lauf geht mit dem Ergebnis weiter', async () => {
  const s = setup({ parkAndSend: () => Promise.resolve({ parked: false, result: { ok: false, card_failed: true } }) });
  const r = await s.runner.start(request('karte'));
  assert.equal(r.status, 'done');
  assert.equal(s.sent.length, 1);
});

test('Parken wirft: beide Ebenen beendet, Kind zuerst, ein Alarm, eine Meldung', async () => {
  const s = setup({ parkAndSend: () => Promise.reject(new KernError('db', 'db_40001')) });
  const r = await s.runner.start(request('karte'));
  assert.ok(r.status === 'failed');
  assert.equal(r.code, 'db_40001');
  assert.deepEqual([(await run(r.run_id))!.state, (await childOf(r.run_id))!.state], ['failed', 'failed']);
  assert.deepEqual(s.alerts.map((a) => a[0]), ['agent.demo_agent']);
  assert.deepEqual(s.sent, [[String(OWNER), text('core.dispatch.no_answer')]]);
});

test('Kinder-Sicht: direkt und über den Verteiler abgelehnt, ohne Modell-Aufruf des Fach-Agenten', async () => {
  const s = setup();
  const before = m.modelCalls().length;
  const direct = await s.runner.start(request('liste', { agent: 'demo_agent', chat: CHILD }));
  assert.deepEqual(direct, { status: 'refused', error: 'household_only', output: text('core.dispatch.household_only') });
  assert.equal(m.modelCalls().length, before);
  assert.deepEqual(s.sent, [[String(CHILD), text('core.dispatch.household_only')]]);
  const direct_run = (await lastRun())!;
  assert.equal(direct_run.state, 'done');
  assert.deepEqual(await t.admin.many('SELECT kind, name, code, ref FROM agent.run_steps WHERE run_id = $1', [direct_run.run_id]), [{ kind: 'error', name: 'refused', code: 'household_only', ref: null }], 'der Aufrufer liest den Code aus dem Protokoll');
  const via = await s.runner.start(request('liste', { chat: CHILD }));
  assert.ok(via.status === 'done');
  assert.deepEqual((via.steps[0]!.result as JsonObject).error, 'household_only');
  assert.equal(m.modelCalls().length, before + 2, 'nur der Verteiler');
  assert.deepEqual(s.ran, []);
  assert.equal((await s.runner.start(request('liste', { agent: 'demo_agent', chat: STRANGER }))).status, 'refused');
});

test('Tore: Lesefehler bei der Kinder-Sicht sperrt, bei Paket und Onboarding nicht', async () => {
  const closed = setup({ db: broken((w) => w.includes('fn_sender_sees_household')) });
  assert.equal((await closed.runner.start(request('liste', { agent: 'demo_agent' }))).status, 'refused');
  const openGate = setup({ db: broken((w) => w.includes('fn_package_status') || w.includes('fn_onboarding_status')) });
  assert.equal((await openGate.runner.start(request('liste', { agent: 'demo_agent' }))).status, 'done');
});

test('Tore: Paket aus, Haushalts-Onboarding offen, eigenes Tor', async () => {
  const s = setup();
  await t.admin.many("UPDATE core.package_registry SET status = 'inactive' WHERE package = 'demo'");
  try {
    const r = await s.runner.start(request('liste', { agent: 'demo_agent' }));
    assert.ok(r.status === 'refused' && r.error === 'package_inactive', JSON.stringify(r));
    assert.match(r.output!, /demo|Demo/);
  } finally { await t.admin.many("UPDATE core.package_registry SET status = 'active' WHERE package = 'demo'"); }
  const saved = await t.admin.many<{ s: JsonObject }>('SELECT to_jsonb(g) AS s FROM agent.guide_onboarding_state g');
  await t.admin.many("UPDATE agent.guide_onboarding_state SET status = 'unknown'");
  try {
    const r = await s.runner.start(request('liste', { agent: 'demo_agent' }));
    assert.deepEqual(r, { status: 'refused', error: 'core_onboarding_required', output: text('core.gate.core_onboarding_required') }, JSON.stringify(saved.length));
  } finally { await t.admin.many("UPDATE agent.guide_onboarding_state SET status = 'completed'"); }
  const own = setup({ agents: { demo_agent: def({ refuse: (ctx) => Promise.resolve(`nicht ${ctx.sender.role}`) }) } });
  assert.deepEqual(await own.runner.start(request('liste', { agent: 'demo_agent' })), { status: 'refused', error: 'agent_refused', output: 'nicht owner' });
  const bad = setup({ agents: { demo_agent: def({ refuse: () => Promise.reject(new Error('x')) }) } });
  assert.equal((await bad.runner.start(request('liste', { agent: 'demo_agent' }))).status, 'failed');
});

test('fremder Dienst: für das Kind gesperrt, für den Owner frei; schlechte Eingabe erreicht ihn nie', async () => {
  const s = setup();
  const r = await s.runner.start(request('dienst', { chat: CHILD }));
  assert.ok(r.status === 'done');
  assert.equal((r.steps[0]!.result as JsonObject).error, 'not_permitted');
  assert.deepEqual(s.ran, []);
  await s.runner.start(request('dienst'));
  assert.deepEqual(s.ran, ['lookup']);
});

test('Fach-Agent scheitert: Verteiler antwortet, Alarm für den Unter-Lauf; der Text nennt Gespeichertes', async () => {
  const s = setup({ agents: { demo_agent: def({ maxIterations: 2 }) } });
  const r = await s.runner.start(request('karte'));
  assert.equal(r.status, 'parked');
  await save(s.parked[0]!.frames[1]!);
  const done = await s.runner.continueChain(s.parked[0]!.frames, s.parked[0]!.sender, 'poll', { value: { ok: true } });
  assert.ok(done.status === 'done', JSON.stringify(done));
  assert.deepEqual(done.steps[0]!.result, { ok: false, error: 'max_iterations', output: text('core.run.interrupted_saved') });
  const child = await childOf(r.status === 'parked' ? r.run_id : '');
  assert.deepEqual([child!.state, child!.error_code], ['failed', 'max_iterations']);
  assert.deepEqual(s.alerts, [['agent.demo_agent', 'max_iterations', child!.run_id]]);
});

test('Wurzel scheitert: Meldung ohne Fachwort, Alarm, Lauf failed', async () => {
  const s = setup({ agents: { demo_agent: def({ maxIterations: () => 2 }) } });
  const r = await s.runner.start(request('endlos', { agent: 'demo_agent' }));
  assert.ok(r.status === 'failed' && r.code === 'max_iterations');
  assert.deepEqual(s.sent, [[String(OWNER), text('core.dispatch.no_answer')]]);
  assert.deepEqual(await run(r.run_id), { state: 'failed', error_code: 'max_iterations', output: null, deliver: 'telegram' });
  const upstream = setup();
  const e = await upstream.runner.start({ ...request('x', { agent: 'demo_agent' }), task: '__mock_upstream_err_credit_400__' });
  assert.ok(e.status === 'failed' && e.code === 'credit_empty', JSON.stringify(e));
  assert.deepEqual(upstream.alerts.map((a) => a[1]), ['credit_empty'], 'Vorfall-Karte statt Roh-Alarm entscheidet error_notify');
});

test('Zeitgrenze: run_timeout, Alarm; der Nutzer bekommt eine Meldung', async () => {
  const s = setup({ runMs: 300 });
  const r = await s.runner.start(request('langsam', { agent: 'demo_agent' }));
  assert.ok(r.status === 'failed' && r.code === 'run_timeout', JSON.stringify(r));
  assert.deepEqual(s.alerts.map((a) => a[1]), ['run_timeout']);
  assert.equal(s.sent.length, 1);
});

test('Ausgang des Schreibens unklar: nichts beendet, nichts gesendet, ein Alarm, Klärung für die Wurzel', async () => {
  const s = setup({ runTool: () => Promise.reject(new KernError('run', 'write_unknown')) });
  const r = await s.runner.start(request('liste'));
  assert.ok(r.status === 'failed' && r.code === 'write_unknown');
  assert.deepEqual([(await run(r.run_id))!.state, (await childOf(r.run_id))!.state], ['running', 'running']);
  assert.deepEqual([s.sent.length, s.alerts.map((a) => a[0]), s.later], [0, ['agent.demo_agent'], [r.run_id]]);
});

test('Datenbank weg beim Beenden: settleLater statt falscher Meldung', async () => {
  const s = setup({ db: broken((w) => w === 'agent.fn_run_finish') });
  const r = await s.runner.start(request('liste', { agent: 'demo_agent' }));
  assert.ok(r.status === 'failed');
  assert.deepEqual([s.later, s.sent, s.alerts.length], [[r.run_id], [], 1]);
  assert.equal((await run(r.run_id))!.state, 'running');
});

test('Datenbank weg vor dem Lauf: failed ohne Kennung, Alarm; Test-Chat ohne Alarm', async () => {
  const s = setup({ db: broken((w) => w === 'agent.fn_run_start') });
  assert.deepEqual(await s.runner.start(request('liste')), { status: 'failed', run_id: '', code: 'db_unreachable' });
  assert.equal(s.alerts.length, 1);
  await s.runner.start(request('liste', { chat: 'test_kern' }));
  assert.equal(s.alerts.length, 1);
  assert.deepEqual(await s.runner.start(request('liste', { agent: 'gibtesnicht' })), { status: 'refused', error: 'unknown_agent' });
});

test('Karten-Sperre: Bei poll bleibt sie, bis die Antwort gesendet ist; bei telegram fällt sie nach dem Senden', async () => {
  for (const [deliver, left] of [['poll', 1], ['telegram', 0]] as const) {
    await t.admin.fn('agent.fn_create_hitl_pending', { chat_id: String(PARTNER), execution_id: 'kern-sperre', ttl_minutes: 16 });
    await t.admin.fn('agent.fn_set_hitl_pending_released', { execution_id: 'kern-sperre', grace_minutes: 2 });
    assert.equal((await setup().runner.start(request('liste', { agent: 'demo_agent', chat: PARTNER, deliver }))).status, 'done');
    assert.equal((await t.admin.many('SELECT 1 AS x FROM agent.hitl_pending WHERE chat_id = $1', [PARTNER])).length, left, deliver);
  }
});

test('open: antwortet, sobald die Zeile steht, sonst mit dem Code; stop wartet auf den Lauf dahinter', async () => {
  const s = setup();
  const task = { ...request('langsam', { agent: 'demo_agent', deliver: 'poll' }), run_id: randomUUID() };
  const opened = await s.runner.open(task);
  assert.ok(opened.ok && opened.run_id === task.run_id && opened.outcome, JSON.stringify(opened));
  assert.equal((await run(task.run_id))!.state, 'running');
  await s.runner.stop(8000);
  assert.deepEqual([(await run(task.run_id))!.state, (await opened.outcome).status], ['done', 'done']);
  assert.deepEqual(await s.runner.open({ ...task, task: 'kern: anders' }), { ok: false, error: 'run_id_conflict' });
  assert.deepEqual(await s.runner.open({ ...task, agent: 'gibtesnicht' }), { ok: false, error: 'unknown_agent' });
  assert.deepEqual(s.alerts, []);
  const down = setup({ db: broken((w) => w === 'agent.fn_run_start') });
  assert.deepEqual(await down.runner.open(request('liste')), { ok: false, error: 'db_unreachable' });
  assert.equal(down.alerts.length, 1);
});

test('Telegram lehnt die Antwort ab: Lauf bleibt done, Alarm', async () => {
  const s = setup({ tgFails: true });
  const r = await s.runner.start(request('liste', { agent: 'demo_agent' }));
  assert.ok(r.status === 'done');
  assert.equal((await run(r.run_id))!.state, 'done');
  assert.deepEqual(s.alerts, [['agent.reply', 'tg_403', r.run_id]]);
});

test('Marken-Zeilen des Modells: nie roh im Chat, der Aufrufer bekommt sie unverändert', async () => {
  const s = setup();
  const r = await s.runner.start(request('marken', { agent: 'demo_agent' }));
  assert.ok(r.status === 'done' && r.output.endsWith('CHOICES Ja | Nein\nnext_step'), JSON.stringify(r));
  assert.deepEqual(s.sent, [[String(OWNER), 'Erster Satz.\nHandover: morgen früh\nNoch einer.']]);
  await s.runner.start(request('stumm', { agent: 'demo_agent' }));
  assert.equal(s.sent.length, 1, 'NO_REPLY heißt bewusst nichts');
  await s.runner.start(request('abgabe', { agent: 'demo_agent' }));
  assert.deepEqual(s.sent.slice(1), [[String(OWNER), text('core.orch.handover_open')]]);
  await s.runner.start(request('weitergabe', { agent: 'demo_agent' }));
  await s.runner.start(request('teilabgabe', { agent: 'demo_agent' }));
  assert.deepEqual(s.sent.slice(2).map((x) => x[1]), [text('core.orch.handover_open'), `${text('core.orch.handover_part')}\nDie Notiz steht. Die Buchung gebe ich weiter.`], 'niemand übernimmt, also behauptet es auch niemand');
  assert.deepEqual(s.alerts, []);
});

test('Abgabe ohne Nachfolger: gesendet wird dasselbe wie auf den direkten Wegen in n8n', () => {
  const dir = join(REPO, 'packages', 'core', 'workflows');
  const file = readdirSync(dir).find((f) => f.endsWith('-agent.orchestrator.main_route.json'))!;
  const { nodes } = JSON.parse(readFileSync(join(dir, file), 'utf8')) as { nodes: { name: string; parameters: { jsCode?: string } }[] };
  const code = nodes.find((n) => n.name === 'Relay onboarding cb split')!.parameters.jsCode!;
  // Ohne Texte setzt der Knoten den Schlüssel ein.
  const shipped = (output: string): string => {
    const items = new Function('$', code)(() => ({ first: () => ({ json: { output, t: {} } }) })) as { json: { text?: string } }[];
    return items.map((i) => i.json.text ?? '').join('\n\n').replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&');
  };
  const sql = readFileSync(join(REPO, 'tests/db/core/test_handover_line_rule.sql'), 'utf8');
  const table = (JSON.parse(/\$c\$(\[[^]*?\])\$c\$/.exec(sql)![1]!) as { in: string }[]).map((c) => c.in);
  const more = ['Ich gebe das weiter.\nHANDOVER: finance', 'Erledigt. Den Rest gebe ich weiter.\nHANDOVER: finance', 'Zeile eins\nZeile zwei\nHANDOVER: finance', 'Welches Konto meinst du?\nHANDOVER: finance',
    'Das ist am 3. März fällig.\nHANDOVER: finance', 'Ich gebe das weiter.\nhandover: finance', 'Hier die Punkte.\nHandover: morgen', 'Weiter.\nHANDOVER: finance\nCHOICES Ja | Nein', 'HANDOVER: finance\nNoch ein Satz.', 'Handover: checklist\nWeiter.\nHANDOVER', 'Gut.'];
  let notices = 0;
  for (const c of [...table, ...more]) {
    const r = chatText(c, SPECIALISTS);
    if (r.notice) notices++;
    const got = [r.notice, r.notice ? r.rest : r.text].filter(Boolean).join('\n');
    // Einzige Abweichung: Wo n8n nach einer zweifelhaften Abgabe gar nichts sendet, kommt hier der feste Text.
    assert.equal(got, shipped(c) || (r.notice ? 'core.orch.handover_open' : ''), JSON.stringify(c));
  }
  assert.ok(notices > 10);
});

test('Marken: dieselben Muster wie in scripts/lib', () => {
  const lib = ['next_step_marker.ps1', 'choices_marker.ps1'].map((f) => readFileSync(join(REPO, 'scripts', 'lib', f), 'utf8')).join('\n');
  const pattern = (name: string): string => new RegExp(`^\\$script:${name} = '(.*)'\\r?$`, 'm').exec(lib)![1]!;
  assert.deepEqual(MARKER_LINES.map((re) => re.source), ['NextStepMarkerPattern', 'ChoicesMarkerPattern', 'NoReplyMarkerPattern'].map(pattern));
  assert.equal(HANDOVER_LINE.source, pattern('HandoverMarkerPattern'));
  assert.equal(MORE_THAN_ONE_SENTENCE.source, pattern('MoreThanOneSentencePattern'));
  assert.equal(chatText('A\nHANDOVER: finance\nB', SPECIALISTS).text, 'A\nB', 'mit Ziel auch mitten im Text');
});

test('Abgabe-Zeile: dieselben Fälle wie in n8n', () => {
  // Erzeugt aus der Fall-Tabelle in scripts/dev/next_step_marker_test.ps1. Knöpfe und nächster Schritt fallen hier zusätzlich weg.
  const sql = readFileSync(join(REPO, 'tests/db/core/test_handover_line_rule.sql'), 'utf8');
  const cases = JSON.parse(/\$c\$(\[[^]*?\])\$c\$/.exec(sql)![1]!) as { in: string; hand: boolean; out: string }[];
  assert.ok(cases.length > 30);
  for (const c of cases) {
    const out = c.out.split('\n').filter((l) => !MARKER_LINES.some((re) => re.test(l))).join('\n').trim();
    assert.equal(chatText(c.in, SPECIALISTS).text, out, JSON.stringify(c.in));
  }
  assert.equal(chatText('HANDOVER: checklist\n- keys', SPECIALISTS).text, 'HANDOVER: checklist\n- keys');
  assert.deepEqual([...SPECIALISTS].sort(), ['career_advisor', 'estate_advisor', 'finance', 'finance_advisor', 'guide', 'monitor', 'paperless_assistant']);
});

test('Test-Chat: läuft durch, sendet nie', async () => {
  const s = setup();
  const r = await s.runner.start(request('liste', { chat: 'test_kern' }));
  assert.equal(r.status, 'done', JSON.stringify([r, s.rows]));
  assert.deepEqual(s.sent, []);
});

test('Konto während der Kette getrennt: ein Alarm für beide Ebenen; keiner, wenn der Karten-Weg es schon gemeldet hat', async () => {
  const unlink = () => t.admin.fn('agent.fn_unlink_member_identity', { person_id: 'kern_lena' });
  try {
    for (const told of [false, true]) {
      const s = setup();
      const first = await s.runner.start(request('karte', { chat: PARTNER }));
      assert.equal(first.status, 'parked', JSON.stringify([first, s.rows]));
      const { frames, sender } = s.parked[0]!;
      await unlink();
      const r = await s.runner.continueChain(frames, sender, 'telegram', { value: { ok: true }, ...(told ? { unlinkAlerted: true } : {}) });
      assert.ok(r.status === 'failed' && r.code === 'sender_unlinked', JSON.stringify(r));
      assert.deepEqual([(await run(frames[0]!.run_id))!.state, (await childOf(frames[0]!.run_id))!.state, s.sent], ['failed', 'failed', []]);
      assert.deepEqual(s.alerts, told ? [] : [['agent.demo_agent', 'sender_unlinked', frames[1]!.run_id]]);
      await household(t.admin);
    }
    // Beim Öffnen der Karte schon entschieden: Die Auskunft kommt mit deren Ergebnis.
    for (const told of [false, true]) {
      const s = setup({ parkAndSend: async () => { await unlink(); return { parked: false, result: { ok: false, cancelled: true }, ...(told ? { unlinkAlerted: true } : {}) }; } });
      const r = await s.runner.start(request('karte', { chat: PARTNER }));
      assert.ok(r.status === 'failed' && r.code === 'sender_unlinked', JSON.stringify(r));
      assert.deepEqual([s.alerts.map((a) => a.slice(0, 2)), s.sent], [told ? [] : [['agent.demo_agent', 'sender_unlinked']], []]);
      await household(t.admin);
    }
  } finally { await household(t.admin); }
});

test('leere Antwort: Ersatztext, nicht im Gedächtnis; mit emptyOk bleibt sie leer und es geht nichts hinaus', async () => {
  const s = setup();
  const task = '__mock_empty_always__ kern';
  const r = await s.runner.start({ agent: 'demo_agent', task, chat_id: 'test_leer', deliver: 'poll' });
  assert.ok(r.status === 'done');
  assert.notEqual(r.output, '');
  const memory = await t.admin.fn<{ messages: { role: string }[] }>('agent.fn_memory_window', { memory: 'demo_agent', session: 'test_leer', turns: 6 });
  assert.deepEqual(memory.messages.map((x) => x.role), ['user']);
  const quiet = setup({ agents: { demo_agent: def({ emptyOk: true }) } });
  const e = await quiet.runner.start({ agent: 'demo_agent', task, chat_id: String(PARTNER), deliver: 'telegram' });
  assert.ok(e.status === 'done' && e.output === '');
  assert.deepEqual(quiet.sent, []);
});

test('Stopp wartet auf laufende Läufe; nach der Frist bleibt der Lauf running, ohne Meldung und Alarm', async () => {
  const patient = setup();
  const p = patient.runner.start(request('langsam', { agent: 'demo_agent', deliver: 'poll' }));
  await patient.runner.stop(8000);
  assert.equal((await p).status, 'done');
  const s = setup();
  const running = s.runner.start(request('langsam', { agent: 'demo_agent' }));
  await new Promise((r) => { setTimeout(r, 400); });
  await s.runner.stop(0);
  const r = await running;
  assert.ok(r.status === 'failed' && r.code === 'stopped', JSON.stringify(r));
  assert.equal((await run(r.run_id))!.state, 'running');
  assert.deepEqual([s.sent, s.alerts, s.later], [[], [], []]);
});

test('Agent nach einem Update weg: der Lauf endet geordnet', async () => {
  const s = setup();
  const first = await s.runner.start(request('karte'));
  assert.equal(first.status, 'parked', JSON.stringify([first, s.rows]));
  const { frames, sender } = s.parked[0]!;
  const gone = setup({ agents: { demo_agent: (a) => a } });
  (gone.registry.agents as Map<string, LoadedAgent>).delete('demo_agent');
  const router = gone.registry.agents.get('demo_router')!;
  (gone.registry.agents as Map<string, LoadedAgent>).set('demo_router', { ...router, tools: router.tools.filter((x) => 'tool' in x) });
  const r = await gone.runner.continueChain(frames, sender, 'telegram', { value: { ok: true } });
  assert.equal(r.status, 'done', JSON.stringify(r));
  assert.equal((await childOf(frames[0]!.run_id))!.error_code, 'agent_missing');
});

test('Kontext: Zugang ohne tx, fremder Agent wirft', () => {
  const deps = { registry, db: t.db, model: {} as never, http: {} as never, files: NO_FILES, secrets: secretOf, tg: {} as never, log: () => {} };
  const sender: Sender = { chat_id: String(OWNER), person_id: null, role: 'owner', is_owner: true, lang: 'de' };
  const ctx = contextFor(deps, { run_id: 'r', agent: 'demo_agent', depth: 1, task: 'x' }, sender, new AbortController().signal);
  assert.deepEqual([ctx.package, ctx.chatId, Object.keys(ctx.db).sort()], ['demo', String(OWNER), ['as', 'freeSql']]);
  assert.throws(() => contextFor(deps, { run_id: 'r', agent: 'nein', depth: 1, task: 'x' }, sender, new AbortController().signal), (e) => e instanceof KernError && e.code === 'agent_missing');
});

test('Kontext: Geheimnis des eigenen Pakets, Texte, Datei-Zugang; Haushalts-Sicht nur bei einem Agenten mit enger Fassung in Frage', async () => {
  const of = (change: (a: LoadedAgent) => LoadedAgent, snapshot?: { household?: boolean }) => {
    const agents = new Map(registry.agents).set('demo_agent', change(registry.agents.get('demo_agent')!));
    const sender: Sender = { chat_id: String(CHILD), person_id: null, role: 'child', is_owner: false, lang: 'de' };
    return contextFor({ registry: { ...registry, agents }, db: t.db, model: {} as never, http: {} as never, files: NO_FILES, secrets: secretOf, tg: {} as never, log: () => {} },
      { run_id: 'r', agent: 'demo_agent', depth: 0, task: 'x', ...(snapshot ? { snapshot } : {}) }, sender, new AbortController().signal);
  };
  const plain = of((a) => a);
  assert.deepEqual([plain.secret('DEMO_TOKEN'), plain.files, plain.household], ['demo/DEMO_TOKEN', NO_FILES, true]);
  const r = await plain.texts({ chatId: String(CHILD), keys: ['core.dispatch.no_answer'] });
  assert.deepEqual([r.lang, r.text('core.dispatch.no_answer'), r.val({ kind: 'bool', value: true })], ['de', text('core.dispatch.no_answer'), text('core.fmt.yes')]);
  assert.equal(plain.renderer({ lang: 'en', locale: 'en-GB', t: { k: 'x {a}' } }).fill('k', { a: 1 }), 'x 1');
  const narrow = def({ noHousehold: { tools: [], maxIterations: 1 } });
  assert.deepEqual([undefined, {}, { household: false }, { household: true }].map((s) => of(narrow, s).household), [false, false, false, true]);
});

const ALL_TOOLS = ['tool_list_notes', 'tool_note_info', 'tool_note_approval', 'tool_note_owner', 'tool_note_self'];
const offered = (s: ReturnType<typeof setup>): string[][] => s.asked.map((q) => (q.tools ?? []).map((x) => x.name));
// Fach-Agent, den auch Kinder rufen dürfen, mit enger Fassung.
const forAll = (tools: string[], more: Partial<AgentDef> = {}) => ({ demo_agent: (a: LoadedAgent): LoadedAgent => ({ ...a, audience: 'all', def: { ...a.def, noHousehold: { tools, maxIterations: 3 }, ...more } }) });
const sees = (value: unknown): Db => ({ ...t.db, as: (role) => {
  const q = t.db.as(role);
  return { ...q, one: (s, p) => (s.includes('fn_sender_sees_household') ? Promise.resolve({ sees: value } as never) : q.one(s, p)) };
} });

test('Ohne Haushalts-Sicht nur die genannten Werkzeuge und Runden: false, null, Fremdes und Lesefehler; nur ein echtes true öffnet', async () => {
  for (const [what, chat, db, open] of [
    ['Owner', OWNER, t.db, true], ['Kind', CHILD, t.db, false], ['null', OWNER, sees(null), false], ['Text', OWNER, sees('true'), false],
    ['Lesefehler', OWNER, broken((w) => w.includes('fn_sender_sees_household')), false],
  ] as const) {
    const told: boolean[] = [];
    const tell = (ctx: { household: boolean }): void => { told.push(ctx.household); };
    const s = setup({ db, agents: forAll(['tool_list_notes'], { refuse: (ctx) => { tell(ctx); return Promise.resolve(null); }, promptTail: (ctx) => { tell(ctx); return Promise.resolve(''); } }) });
    const r = await s.runner.start(request('endlos', { agent: 'demo_agent', chat, deliver: 'poll' }));
    assert.ok(r.status === 'failed' && r.code === 'max_iterations', `${what}: ${JSON.stringify(r)}`);
    assert.deepEqual([s.asked.length, offered(s)[0], told], [open ? 8 : 3, open ? ALL_TOOLS : ['tool_list_notes'], [open, open]], what);
  }
});

test('Enge Fassung nach der Karte: es gilt die Prüfung vom Start; fehlt sie im Stand, gilt die enge', async () => {
  const agents = forAll(['tool_list_notes', 'tool_note_info']);
  const parked = async (chat: number) => {
    const s = setup({ agents });
    assert.equal((await s.runner.start(request('karte', { agent: 'demo_agent', chat, deliver: 'poll' }))).status, 'parked', JSON.stringify(s.rows));
    await save(s.parked[0]!.frames[0]!);
    return s.parked[0]!;
  };
  const resume = async (frames: RunFrame[], sender: Sender, db: Db) => {
    const s = setup({ agents, db });
    assert.equal((await s.runner.continueChain(frames, sender, 'poll', { value: { ok: true } })).status, 'done', JSON.stringify(s.rows));
    return new Set(offered(s).map(String));
  };
  const [narrow, full] = [new Set(['tool_list_notes,tool_note_info']), new Set([String(ALL_TOOLS)])];
  const child = await parked(CHILD);
  assert.deepEqual([child.frames[0]!.snapshot.household, child.frames[0]!.snapshot.maxIterations], [false, 3]);
  assert.deepEqual(await resume(child.frames, child.sender, sees(true)), narrow);
  const owner = await parked(OWNER);
  assert.deepEqual([owner.frames[0]!.snapshot.household, owner.frames[0]!.snapshot.maxIterations], [true, 8]);
  assert.deepEqual(await resume(owner.frames, owner.sender, sees(false)), full);
  const old = await parked(OWNER);
  const { household: _gone, ...snapshot } = old.frames[0]!.snapshot;
  assert.deepEqual(await resume([{ ...old.frames[0]!, snapshot }], old.sender, t.db), narrow);
});

test('Agent ohne enge Fassung: kein Merkmal im Stand', async () => {
  const s = setup();
  await s.runner.start(request('karte'));
  assert.deepEqual(s.parked[0]!.frames.map((f) => 'household' in f.snapshot), [false, false]);
});

test('Feste Werte als Funktion: gelten je Lauf; ein Feld, das es nicht gibt, beendet den Lauf mit Alarm', async () => {
  const fix = (fixed: (ctx: { chatId: string }) => JsonObject) => ({ demo_agent: (a: LoadedAgent): LoadedAgent => ({ ...a, tools: a.tools.map((x) => ('tool' in x && x.tool.name === 'note_info' ? { ...x, binding: { ...x.binding, fixed: fixed as never } } : x)) }) });
  const good = setup({ agents: fix((ctx) => ({ employer: `Chat ${ctx.chatId}` })) });
  await good.runner.start(request('liste', { agent: 'demo_agent', deliver: 'poll' }));
  assert.ok(!('employer' in good.asked[0]!.tools!.find((x) => x.name === 'tool_note_info')!.input_schema.properties));
  const typo = setup({ agents: fix(() => ({ employr: 'x' })) });
  const r = await typo.runner.start(request('liste', { agent: 'demo_agent', deliver: 'poll' }));
  assert.ok(r.status === 'failed' && r.code === 'unknown_field', JSON.stringify(r));
  assert.deepEqual([typo.asked.length, typo.alerts.map((a) => a[1])], [0, ['unknown_field']]);
});

test('Auftrag nach einem Gedächtnis, das mit dem Nutzer endet, kommt in dieselbe Nachricht', () => {
  assert.deepEqual(withTask([], 'neu'), [{ role: 'user', content: 'neu' }]);
  assert.deepEqual(withTask([{ role: 'user', content: 'alt' }], 'neu'), [{ role: 'user', content: [{ type: 'text', text: 'alt' }, { type: 'text', text: 'neu' }] }]);
  assert.equal(withTask([{ role: 'user', content: 'a' }, { role: 'assistant', content: 'b' }], 'neu').length, 3);
});
