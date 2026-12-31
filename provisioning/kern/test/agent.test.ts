import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { contextFor, makeRunner, RUN_MS, withTask, type RunnerDeps, type StoppableRunner } from '../src/agent.ts';
import { makeErrorNotifier } from '../src/error_notify.ts';
import { tellPause } from '../src/ingress/pause.ts';
import { makeThinking } from '../src/ingress/thinking.ts';
import type { Turn } from '../src/ingress/turn.ts';
import { loadRegistry, specialistNames } from '../src/loader.ts';
import { makeModel } from '../src/model.ts';
import { buildSystem, REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import { stepContent } from '../src/runlog.ts';
import { makeServices } from '../src/services.ts';
import { KernError, type AgentDef, type Db, type FnName, type Json, type JsonObject, type LoadedAgent, type LoopEnd, type ModelRequest, type Queryable, type Registry, type RunFrame, type SendOptions, type Sender, type TelegramOut } from '../src/types.ts';
import { CHILD, collectLog, FIXTURE_PACKAGES, freshDb, household, mocks, OWNER, PARTNER, REPO, sleep, STRANGER, text, until, waitingAlarms, type Mocks } from './helpers.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
let m: Mocks;
let registry: Registry;
const call = (tool: string, args: JsonObject = {}) => ({ tool, args });
const SPECIALISTS = await specialistNames(join(REPO, 'packages'));
const NO_FILES: RunnerDeps['files'] = { fetch: () => Promise.reject(new Error('keine Datei erwartet')) };
const secretOf = (pkg: string) => (name: string): string => `${pkg}/${name}`;
const NOTE = { title: 'Gärtnerin', employer: 'Beispiel GmbH' };
const CONTEXT = { model: {} as never, http: {} as never, files: NO_FILES, secrets: secretOf, tg: {} as never, pictures: () => async () => null, log: () => {} };
before(async () => {
  t = await freshDb();
  await household(t.admin);
  registry = await loadRegistry({ packagesDir: FIXTURE_PACKAGES, log: () => {} });
  const scenario = (match: string, calls: JsonObject[], more: JsonObject = {}): JsonObject => ({ match: `kern: ${match}`, per_run: true, calls, final: `Antwort ${match}`, final_router: `Router ${match}`, ...more });
  m = await mocks([
    scenario('liste', [call('Call_agent_demo_agent'), call('tool_list_notes')]),
    scenario('beigabe', [call('Call_agent_demo_agent', { input: 'kern: beigabe' }), call('tool_list_notes')]),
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

interface Setup { db?: Db; agents?: Record<string, (a: LoadedAgent) => LoadedAgent>; runTool?: RunnerDeps['runTool']; parkAndSend?: RunnerDeps['parkAndSend']; tgFails?: boolean; runMs?: number; finishTurn?: RunnerDeps['finishTurn']; alert?: RunnerDeps['alert'];
  // Anfragen, auf die der Anbieter mit erreichtem Limit antwortet.
  limited?(req: ModelRequest): boolean }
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
  model.create = (req) => {
    asked.push({ ...req, messages: [...req.messages] });
    return o.limited?.(req) ? Promise.reject(new KernError('model', 'spend_limit', { resumeAt: '2027-02-01T00:00:00Z' })) : create(req);
  };
  const runner = makeRunner({
    registry: reg, db, model, http, files: NO_FILES, secrets: secretOf, services: makeServices({ registry: reg, db, log }), tg, pictures: () => async () => null, log, specialists: SPECIALISTS, ...(o.runMs ? { runMs: o.runMs } : {}), ...(o.finishTurn ? { finishTurn: o.finishTurn } : {}),
    settleLater: (id) => { later.push(id); },
    alert: o.alert ?? ((where: string, err: unknown, run?: string) => { alerts.push([where, err instanceof KernError ? err.code : 'unexpected', run]); return Promise.resolve(); }),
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

// Haiku legt dem Aufruf gern den Text der Nachricht bei; eine Absage kostet jedes Mal einen Modell-Aufruf mehr.
test('Eine Beigabe beim Aufruf eines Fach-Agenten zählt nicht: Er läuft gleich im ersten Anlauf', async () => {
  const s = setup();
  const r = await s.runner.start(request('beigabe'));
  assert.ok(r.status === 'done', JSON.stringify([r, s.rows]));
  assert.deepEqual(r.steps.map((n) => [n.tool, n.result]), [['Call_agent_demo_agent', { output: 'Antwort beigabe' }]]);
  assert.equal((await childOf(r.run_id))!.output, 'Antwort beigabe');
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
  const system = await buildSystem(agent.def, contextFor({ ...CONTEXT, registry, db: t.db }, frames[1]!, sender, new AbortController().signal));
  assert.match(system, /Regeln des Musters/);
  assert.deepEqual(s.asked.map((q) => q.system.split(REPLY_LANGUAGE_RULE).slice(1)), s.asked.map(() => ['']), 'jeder Agent, ohne Zusatz: einmal, ganz am Ende');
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

test('Vertrauliches Werkzeug: Im Schritt stehen nur ok und code, sofort und nach der Karte; das Modell bekommt das ganze Ergebnis', async () => {
  const secret = (a: LoadedAgent): LoadedAgent => ({ ...a, tools: a.tools.map((b) => ('tool' in b ? { ...b, tool: { ...b.tool, def: { ...b.tool.def, confidential: true as const } } } : b)) });
  const s = setup({ agents: { demo_agent: secret } });
  await s.runner.start(request('karte'));
  const { frames, sender } = s.parked[0]!;
  await save(frames[1]!);
  assert.equal((await s.runner.continueChain(frames, sender, 'poll', { value: { ok: true, code: 'teils', zeile: 'Kiosk Muster' } })).status, 'done');
  const steps = await t.admin.many<{ r: JsonObject }>("SELECT content->'result' AS r FROM agent.run_steps WHERE run_id = $1 AND kind = 'tool' ORDER BY seq", [frames[1]!.run_id]);
  assert.deepEqual(steps.map((x) => x.r), [{ ok: true }, { ok: true, code: 'teils' }]);
  assert.ok(JSON.stringify(s.asked.findLast((q) => q.usageName === 'agent.demo_agent')!.messages).includes('Kiosk Muster'));
  // Eine feste Kennung im Feld error bleibt lesbar, ein Satz nicht.
  assert.deepEqual([stepContent({ ok: false, error: 'paperless_auth_failed' }, true), stepContent({ ok: false, error: 'Kiosk Muster' }, true)], [{ ok: false, code: 'paperless_auth_failed' }, { ok: false }]);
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
  // Der Owner liest, was zu tun ist; allen anderen hilft nur, dass es gerade nicht geht.
  const registered = (name: string, status: string) => t.admin.many("UPDATE core.package_registry SET package = $1, status = $2 WHERE package LIKE 'demo%' AND package <> 'demo_svc'", [name, status]);
  try {
    for (const [name, status, chat, key] of [
      ['demo', 'inactive', OWNER, 'inactive'], ['demo', 'installing', OWNER, 'incomplete'], ['demo', 'installing', PARTNER, 'unavailable'], ['demo_away', 'active', OWNER, 'not_installed'],
    ] as const) {
      await registered(name, status);
      const r = await s.runner.start(request('liste', { agent: 'demo_agent', chat }));
      assert.ok(r.status === 'refused' && r.error === 'package_inactive', JSON.stringify(r));
      assert.match(r.output!, /demo|Demo/);
      assert.ok(r.output!.includes(text(`core.dispatch.${key}`).split('{docs_url}')[0]!.split('{name}')[1]!), r.output);
    }
  } finally { await registered('demo', 'active'); }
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

test('Ein Lauf darf nicht länger rechnen, als „Bot denkt nach …“ zu sehen ist', async () => {
  const minutes: unknown[] = [];
  const db = { as: () => ({ fn: async (_name: FnName, p: JsonObject) => { minutes.push(p.ttl_minutes); return { ok: false }; } }) } as unknown as Db;
  await makeThinking({ db, tg: { showThinking: async () => false }, log: () => {} }).open('900501', 'kern-frist');
  assert.deepEqual(minutes, [15]);
  assert.ok(RUN_MS <= 15 * 60_000, `${RUN_MS / 60_000} Minuten`);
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

test('Start mit eigener Kennung: ein anderer Auftrag darunter ist ein Konflikt; stop wartet auf den begonnenen Lauf', async () => {
  const s = setup();
  const task = { ...request('langsam', { agent: 'demo_agent', deliver: 'poll' }), run_id: randomUUID() };
  const going = s.runner.start(task);
  await until(async () => (await run(task.run_id))?.state === 'running', 'Lauf begonnen');
  await s.runner.stop(8000);
  assert.deepEqual([(await run(task.run_id))!.state, (await going).status], ['done', 'done']);
  assert.deepEqual(await s.runner.start({ ...task, task: 'kern: anders' }), { status: 'refused', error: 'run_id_conflict' });
  assert.deepEqual(s.alerts, []);
});

// Der Eingang wiederholt einen Start mit derselben Kennung, wenn die Bestätigung der Datenbank ausblieb.
test('Doppelter Start mit derselben Kennung, zugleich, überholend und danach: ein Lauf rechnet, jeder andere hört run_exists', async () => {
  const EXISTS = { status: 'refused', error: 'run_exists' };
  const task = () => ({ ...request('liste', { agent: 'demo_agent', deliver: 'poll' }), run_id: randomUUID() });
  // Nach dem ersten Anlegen passiert etwas, bevor der Runner die Antwort bekommt.
  const afterFirst = (what: () => Promise<void>): Db => {
    let first = true;
    return { ...t.db, as: (role) => {
      const q = t.db.as(role);
      return { ...q, fn: async <T>(name: FnName, p: JsonObject): Promise<T> => {
        const r = await q.fn<T>(name, p);
        if (name === 'agent.fn_run_start' && first) { first = false; await what(); }
        return r;
      } };
    } };
  };
  const one = setup();
  const same = task();
  const all = await Promise.all([1, 2, 3, 4].map(() => one.runner.start(same)));
  assert.deepEqual([all.filter((r) => r.status === 'done').length, all.filter((r) => r.status !== 'done')], [1, [EXISTS, EXISTS, EXISTS]]);
  assert.deepEqual([await one.runner.start(same), one.ran], [EXISTS, ['list_notes']]);

  const slow = setup({ db: afterFirst(() => sleep(600)) });
  const passed = task();
  const both = await Promise.all([slow.runner.start(passed), sleep(100).then(() => slow.runner.start(passed))]);
  assert.deepEqual([both.map((r) => r.status).sort(), slow.ran], [['done', 'refused'], ['list_notes']]);

  const lost = setup({ db: afterFirst(() => Promise.reject(new KernError('db', 'db_unreachable'))) });
  const again = task();
  assert.deepEqual(await lost.runner.start(again), { status: 'failed', run_id: '', code: 'db_unreachable' });
  assert.equal((await run(again.run_id))!.state, 'running');
  assert.equal((await lost.runner.start(again)).status, 'done');
  assert.deepEqual([await lost.runner.start(again), lost.ran], [EXISTS, ['list_notes']]);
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
  const sender: Sender = { chat_id: String(OWNER), person_id: null, role: 'owner', is_owner: true, lang: 'de' };
  const of = (agent: string) => contextFor({ ...CONTEXT, registry, db: t.db }, { run_id: 'r', agent, depth: 1, task: 'x' }, sender, new AbortController().signal), ctx = of('demo_agent');
  assert.deepEqual([ctx.package, ctx.chatId, Object.keys(ctx.db).sort()], ['demo', String(OWNER), ['as', 'freeSql']]);
  assert.throws(() => of('nein'), (e) => e instanceof KernError && e.code === 'agent_missing');
});

test('Kontext: Was ein Werkzeug an einen anderen Chat sendet, ist ungefragt, Text, Bild und Datei; im eigenen Chat ist es die Antwort', async () => {
  const [own, other, seen] = [String(PARTNER), String(OWNER), [] as unknown[][]];
  const note = (what: string) => async (chat: string, _x: unknown, o?: SendOptions) => seen.push([what, chat, o]);
  const tg = { sendText: note('Text'), sendPhoto: note('Bild'), sendDocument: note('Datei') } as unknown as TelegramOut;
  const ctx = contextFor({ ...CONTEXT, registry, db: t.db, tg, pictures: (to) => async (o) => { await to.sendPhoto(o.chatId, Buffer.from('')); return null; } },
    { run_id: 'r', agent: 'demo_agent', depth: 1, task: 'x' }, { chat_id: own, person_id: null, role: 'partner', is_owner: false, lang: 'de' }, new AbortController().signal);
  for (const chat of [own, other]) {
    await ctx.tg.sendText(chat, 'x', { once: true });
    await ctx.pictures({ chatId: chat, lang: 'de', candidates: [], buttons: [] }); await ctx.tg.sendDocument(chat, { name: 'x', mime: 'x', bytes: Buffer.from('') });
  }
  assert.deepEqual(seen, [['Text', own, { once: true }], ['Bild', own, undefined], ['Datei', own, undefined], ['Text', other, { once: true, unasked: true }], ['Bild', other, { unasked: true }], ['Datei', other, { unasked: true }]]);
});

test('Kontext: Geheimnis des eigenen Pakets, Texte, Datei-Zugang; Haushalts-Sicht nur bei einem Agenten mit enger Fassung in Frage', async () => {
  const of = (change: (a: LoadedAgent) => LoadedAgent, snapshot?: { household?: boolean }) => {
    const agents = new Map(registry.agents).set('demo_agent', change(registry.agents.get('demo_agent')!));
    const sender: Sender = { chat_id: String(CHILD), person_id: null, role: 'child', is_owner: false, lang: 'de' };
    return contextFor({ ...CONTEXT, registry: { ...registry, agents }, db: t.db },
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

// ---- Einhängestellen des Eingangs -----------------------------------------------------------------------------------
const windowOf = async (memory: string, chat: number) => JSON.stringify((await t.admin.fn<{ messages: Json }>('agent.fn_memory_window', { memory, session: String(chat), turns: 20 })).messages);

test('Nach der Schleife: genau ein weiterer Unter-Lauf und kein Modell-Aufruf mehr, auch an der Runden-Grenze und nach einem Modell-Fehler', async () => {
  for (const [kind, task, maxIterations, before, alert] of [
    ['answer', 'abgabe', 4, 0, null], ['exhausted', 'liste', 1, 1, 'max_iterations'], ['failed', '__mock_upstream_err_invalid_400__', 4, 0, 'other'],
  ] as const) {
    const ends: LoopEnd[] = [];
    const s = setup({ agents: { demo_router: def({ maxIterations, onLoopFailure: 'finish', emptyOk: true, memoryText: (end) => `Merktext ${end.text}`,
      afterLoop: (_ctx, end) => { ends.push(structuredClone(end)); return { agent: 'demo_agent', task: 'kern: liste' }; } }) } });
    const memory = await windowOf('demo_router', OWNER);
    const r = await s.runner.start(request(task));
    assert.ok(r.status === 'done', `${kind}: ${JSON.stringify([r, s.rows])}`);
    const said = kind === 'answer' ? 'HANDOVER: finance' : '';
    assert.deepEqual([ends.length, ends[0]!.kind, ends[0]!.text, ends[0]!.steps.length], [1, kind, said, before], kind);
    assert.deepEqual([r.output, r.end, r.steps.length], [said, kind === 'answer' ? undefined : kind, before + 1], kind);
    const last = r.steps.at(-1)!;
    assert.match(last.id, /^toolu_handover_[0-9a-f]{8}$/);
    assert.deepEqual([last.tool, last.result, last.ok], ['Call_agent_demo_agent', { output: 'Antwort liste' }, true], kind);
    assert.deepEqual(s.asked.slice(-2).map((q) => q.usageName), ['agent.demo_agent', 'agent.demo_agent'], kind);
    assert.equal(s.asked.filter((q) => q.usageName === 'agent.demo_router').length, 1, kind);
    assert.deepEqual(s.alerts, alert ? [['agent.demo_router', alert, r.run_id]] : [], kind);
    const after = await windowOf('demo_router', OWNER);
    if (kind === 'answer') assert.match(after, /Call_agent_demo_agent.*Merktext HANDOVER: finance/);
    else assert.equal(after, memory, `${kind}: ein Zug ohne Antwort lehrt nichts`);
  }
});

test('Verteiler ohne Antwort: Die Ausgabe bleibt leer, nachgefragt wird trotzdem; der Gedächtnis-Text darf aus dem Katalog kommen', async () => {
  const s = setup({ agents: { demo_router: def({ onLoopFailure: 'finish', memoryText: async (end, ctx) => (await ctx.texts({ chatId: ctx.chatId, keys: ['core.fmt.yes'] })).text('core.fmt.yes') + end.text }) } });
  const r = await s.runner.start({ agent: 'demo_router', task: '__mock_empty_always__ kern', chat_id: String(PARTNER), deliver: 'poll' });
  assert.deepEqual([r.status, r.status === 'done' && r.output, s.asked.length], ['done', '', 2]);
  assert.ok((await windowOf('demo_router', PARTNER)).includes(`"${text('core.fmt.yes')}"`));
  const signal = setup({ agents: { demo_router: def({ unusable: (said) => said === 'FRAME' }) } });
  const again = await signal.runner.start({ agent: 'demo_router', task: '__mock_empty_always_signal__ kern', chat_id: String(PARTNER), deliver: 'poll' });
  assert.deepEqual([again.status === 'done' && again.output, signal.asked.length], ['FRAME', 2], 'unusable zählt wie leer, danach gilt die Antwort');
});

test('Nach der Schleife: KI-Pause und Zeitgrenze beenden den Lauf wie immer', async () => {
  for (const [task, code, runMs] of [['__mock_upstream_err_credit_400__', 'credit_empty', undefined], ['langsam', 'run_timeout', 300]] as const) {
    const s = setup({ ...(runMs ? { runMs } : {}), agents: { demo_router: def({ onLoopFailure: 'finish', afterLoop: () => { throw new Error('nicht hier'); } }) } });
    const r = await s.runner.start(request(task));
    assert.ok(r.status === 'failed' && r.code === code, JSON.stringify(r));
    assert.deepEqual([s.alerts.map((a) => a[1]), s.sent.length], [[code], 1]);
  }
});

test('Weiterer Unter-Lauf wartet auf eine Karte: Danach endet der Verteiler mit seinem ersten Text, ohne Modell', async () => {
  for (const [kind, task, maxIterations, said] of [['answer', 'abgabe', 4, 'HANDOVER: finance'], ['exhausted', 'liste', 1, '']] as const) {
    const agents = { demo_router: def({ maxIterations, onLoopFailure: 'finish', emptyOk: true, afterLoop: () => ({ agent: 'demo_agent', task: 'kern: karte' }) }) };
    const s = setup({ agents });
    assert.equal((await s.runner.start(request(task))).status, 'parked', JSON.stringify(s.rows));
    const { frames, sender } = s.parked[0]!;
    assert.deepEqual([frames.map((f) => [f.agent, f.task]), frames[0]!.snapshot.final, frames[1]!.snapshot.final],
      [[['demo_router', `kern: ${task}`], ['demo_agent', 'kern: karte']], { kind, text: said }, undefined]);
    await save(frames[1]!);
    const later = setup({ agents });
    const r = await later.runner.continueChain(frames, sender, 'telegram', { value: { ok: true } });
    assert.ok(r.status === 'done', JSON.stringify([r, later.rows]));
    assert.deepEqual([r.output, r.end, r.steps.at(-1)!.result], [said, kind === 'answer' ? undefined : kind, { output: 'Antwort karte' }]);
    assert.deepEqual([...new Set(later.asked.map((q) => q.usageName))], ['agent.demo_agent'], 'ein gebauter Aufruf geht nie ans Modell');
  }
});

const TURN: Turn = { v: 1, mode: 'router', update_id: 7, message_id: 3, run_at: '2026-06-11 10:00', lang: 'de', smalltalk: null, has_file: false, next: null, previous: null };
// Was der Runner der Datenbank gibt. update_id bleibt hier: Die Zeile dazu gibt es nur, wenn der Eingang sie abgelegt hat.
function seam() {
  const starts: Json[] = [];
  const ends: [string, JsonObject][] = [];
  const db: Db = { ...t.db, as: (role) => ({ ...t.db.as(role), fn: (name, p) => {
    if (name === 'agent.fn_finish_turn' || name === 'agent.fn_delete_hitl_pending') { ends.push([name, p]); return Promise.resolve({ ok: true }) as never; }
    if (name !== 'agent.fn_run_start') return t.db.as(role).fn(name, p);
    const { update_id, ...rest } = p;
    starts.push([p.name!, update_id ?? null, p.turn ?? null, p.task!]);
    return t.db.as(role).fn(name, rest);
  } }) };
  return { db, starts, ends };
}

test('Lauf aus dem Eingang: Angaben nur an der Wurzel, auch über eine Karte; die Antwort gehört finishTurn', async () => {
  const { db, starts, ends } = seam();
  const finished: unknown[] = [];
  const seen: unknown[] = [];
  const s = setup({ db, finishTurn: (turn, o, x) => { finished.push([turn, o.kind, x.runId, x.sender.chat_id]); return Promise.resolve(); },
    agents: { demo_router: def({ childTask: (ctx, agent) => { seen.push(ctx.turn); return `${ctx.task} für ${agent}`; } }) } });
  const r = await s.runner.start({ ...request('liste'), turn: TURN, update_id: 7 });
  assert.ok(r.status === 'done', JSON.stringify([r, s.rows]));
  assert.deepEqual(starts, [['demo_router', 7, TURN, 'kern: liste'], ['demo_agent', null, null, 'kern: liste für demo_agent']]);
  assert.deepEqual([seen, finished], [[TURN], [[TURN, 'done', r.run_id, String(OWNER)]]]);

  const parked = await s.runner.start({ ...request('karte'), turn: TURN });
  assert.ok(parked.status === 'parked');
  const { frames, sender } = s.parked[0]!;
  assert.deepEqual(frames.map((f) => f.turn), [TURN, undefined]);
  await save(frames[1]!);
  assert.equal((await s.runner.continueChain(frames, sender, 'telegram', { value: { ok: true } })).status, 'done');
  assert.deepEqual(finished.slice(1), [[TURN, 'done', parked.run_id, String(OWNER)]]);
  assert.deepEqual([s.sent, ends, s.alerts], [[], [], []], 'der Runner sendet nichts und löst keine Sperre');
});

test('Lauf aus dem Eingang: Scheitert die Antwort oder ist das Konto getrennt, endet er trotzdem; ohne finishTurn beginnt er nicht', async () => {
  const { db, starts, ends } = seam();
  // Ohne Gedächtnis: In dem der Partnerin stehen Auslöser früherer Proben.
  const s = setup({ db, agents: { demo_router: def({ memory: null }), demo_agent: def({ memory: null }) }, finishTurn: () => Promise.reject(new KernError('telegram', 'tg_403')) });
  const r = await s.runner.start({ ...request('liste', { agent: 'demo_agent' }), turn: TURN });
  assert.ok(r.status === 'done');
  assert.deepEqual([s.alerts, ends], [[['agent.reply', 'tg_403', r.run_id]], [['agent.fn_finish_turn', { run_id: r.run_id, chat_id: String(OWNER) }]]]);

  assert.equal((await s.runner.start({ ...request('karte', { chat: PARTNER }), turn: TURN })).status, 'parked');
  const { frames, sender } = s.parked[0]!;
  const never = setup({ db, finishTurn: () => Promise.reject(new Error('nicht hier')) });
  try {
    await t.admin.fn('agent.fn_unlink_member_identity', { person_id: 'kern_lena' });
    const gone = await never.runner.continueChain(frames, sender, 'telegram', { value: { ok: true } });
    assert.ok(gone.status === 'failed' && gone.code === 'sender_unlinked', JSON.stringify(gone));
  } finally { await household(t.admin); }
  assert.deepEqual([ends.slice(1), never.alerts.map((a) => a[1]), never.sent], [[['agent.fn_finish_turn', { run_id: frames[0]!.run_id, chat_id: String(PARTNER) }]], ['sender_unlinked'], []]);

  const n = starts.length;
  const without = setup({ db });
  assert.deepEqual(await without.runner.start({ ...request('liste'), turn: TURN }), { status: 'failed', run_id: '', code: 'finish_turn_missing' });
  assert.deepEqual([starts.length, without.alerts.map((a) => a[1])], [n, ['finish_turn_missing']]);
});

test('Lauf aus dem Eingang: Von einer KI-Pause hört der Owner genau einmal, auch nach einer Karte; sagt finishTurn sie nicht, geht die Meldung danach hinaus', async () => {
  const { db } = seam();
  const update = { update_id: 7, message: { message_id: 3, date: 1_781_160_000, chat: { id: OWNER, type: 'private' }, from: { id: OWNER }, text: 'Hallo' } };
  const child = (req: ModelRequest) => req.usageName === 'agent.demo_agent';
  const cases: { name: string; task?: string; limited?(req: ModelRequest): boolean; finish?: 'schweigt' | 'scheitert'; handover?: true; lost?: true; want: string[] }[] = [
    { name: 'Verteiler', limited: () => true, want: ['Karte mit Nachricht'] },
    { name: 'Fach-Agent, danach der Verteiler', limited: (req) => child(req) || req.messages.length > 1, want: ['Karte mit Nachricht'] },
    { name: 'beide nach der Freigabe', task: 'karte', limited: (req) => req.messages.length > (child(req) ? 3 : 1), want: ['Karte mit Nachricht'] },
    { name: 'nur der Fach-Agent', limited: child, want: ['Antwort', 'Karte'] },
    { name: 'nur der Fach-Agent, der nächste wartet auf eine Freigabe', limited: (req) => child(req) && JSON.stringify(req.messages[0]).includes('liste'), handover: true, want: ['Karte', 'Antwort'] },
    { name: 'nur der Fach-Agent, der Verteiler bleibt offen', limited: child, lost: true, want: ['Alarm', 'Karte'] },
    { name: 'finishTurn scheitert', limited: () => true, finish: 'scheitert', want: ['Alarm', 'Karte'] },
    { name: 'finishTurn sagt nichts', limited: () => true, finish: 'schweigt', want: ['Karte'] },
    { name: 'keine Pause', task: '__mock_upstream_err_invalid_400__', want: ['Alarm', 'Absage'] },
  ];
  for (const { name, task = 'liste', limited, finish, handover, lost, want } of cases) {
    for (const table of ['agent.tg_updates', 'agent.llm_held_messages', 'core.llm_incidents', 'agent.morning_notes']) await t.admin.many(`DELETE FROM ${table}`);
    await t.admin.many(`INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, message_id, state, lead_id, attempts, payload)
      VALUES (7, 'message', 'solo', $1, $1, 3, 'working', 7, 1, $2::jsonb)`, [String(OWNER), JSON.stringify(update)]);
    const told: string[] = [];
    const tg = { sendText: async (_chat: string, body: string, opts?: { buttons?: { data?: string }[][] }) => {
      const wait = opts?.buttons?.flat().some((b) => b.data?.startsWith('llm:wait:'));
      told.push(wait ? `Karte${body.includes(text('core.llm_pause.held_line').split('{')[0]!) ? ' mit Nachricht' : ''}` : body);
      return [1];
    } } as unknown as TelegramOut;
    const { log } = collectLog();
    const run_id = randomUUID();
    const s = setup({ db: lost ? broken((what, p) => what === 'agent.fn_run_finish' && p?.run_id === run_id) : db, ...(limited ? { limited } : {}),
      agents: { demo_router: def({ memory: null, ...(handover ? { afterLoop: () => ({ agent: 'demo_agent', task: 'kern: karte' }) } : {}) }), demo_agent: def({ memory: null }) },
      alert: makeErrorNotifier({ db: t.db, tg, log, ownerChatId: String(OWNER), timeZone: 'Europe/Berlin' }),
      finishTurn: async (turn, o, { sender }) => {
        if (finish === 'scheitert') throw new KernError('telegram', 'tg_403');
        if (finish === 'schweigt') return;
        if (o.kind !== 'failed') told.push('Antwort');
        else if (!await tellPause({ ...o, chatId: sender.chat_id, updateId: turn.update_id }, { db: t.db, tg, log })) told.push('Absage');
      } });
    const r = await s.runner.start({ ...request(task), turn: TURN, run_id });
    if (r.status === 'parked') {
      const { frames, sender } = s.parked[0]!;
      await save(frames.at(-1)!);
      await s.runner.continueChain(frames, sender, 'telegram', { value: { ok: true } });
    }
    assert.deepEqual([...(await waitingAlarms(t.admin)).map(() => 'Alarm'), ...told], want, name);
  }
});
