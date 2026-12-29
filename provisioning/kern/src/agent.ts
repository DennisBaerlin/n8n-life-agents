// Ein Agenten-Lauf von der Nachricht bis zur Antwort: Lauf anlegen, Tore, System-Prompt, Gedächtnis, Schleife, Antwort senden.
// Dazu das Weitermachen einer Kette nach der Karte. Vorbild der Tore: agent.sub_dispatch_agent und New-AdvisorGateChain.
import { randomBytes } from 'node:crypto';
import { textAccess } from './card_text.ts';
import { boundFields, checkInput, toolSchema } from './check_input.ts';
import { chatText } from './ingress/markers.ts';
import type { Turn } from './ingress/turn.ts';
import { codeOf } from './log.ts';
import { answerUses, ModelFailed, noteOf, runLoop, RunLeftOpen, storable, toolUses, type LoopTool } from './loop.ts';
import { finalReply } from './final_reply.ts';
import { makeMemory } from './memory.ts';
import { buildSystem } from './prompt.ts';
import { openRun, SAVED_TEXT, senderLeft, startRun, stepContent, type RunLog } from './runlog.ts';
import type { Services } from './services.ts';
import { answersOnly } from './telegram.ts';
import type { ToolRunnerDeps } from './write_tool.ts';
import { KernError, type AgentBinding, type AgentDef, type CallContext, type Db, type Deliver, type Fields, type HttpClient, type Json, type JsonObject, type LoadedAgent, type LoadedBinding, type LoadedTool, type Log, type LoopEnd, type Message, type ModelClient, type Opened, type PendingWrite, type Registry, type RunFrame, type RunOutcome, type RunRequest, type SendPictures, type Sender, type StepNote, type TelegramFiles, type TelegramOut, type ToolOutcome, type ToolRefusal, type ToolUseBlock } from './types.ts';

// Ein Lauf rechnet höchstens so lange am Stück; die Wartezeit auf eine Karte zählt nicht.
// Nicht länger als „Bot denkt nach …“ (ingress/thinking.ts): Danach sähe es aus, als käme nichts mehr.
export const RUN_MS = 15 * 60_000;

type ToolResult = { value: Json; isError?: boolean };
type ChainResult = ToolResult & { unlinkAlerted?: true };

export interface Runner {
  // Antwortet, sobald die Lauf-Zeile steht; der Lauf rechnet weiter.
  open(req: RunRequest): Promise<Opened>;
  start(req: RunRequest): Promise<RunOutcome>;
  // Kette nach der Karte zu Ende führen: Ergebnis geht an die unterste Ebene, deren Antwort als Werkzeug-Ergebnis nach oben.
  // unlinkAlerted: Der Owner weiß schon, dass ein Konto getrennt ist; sonst meldet es die Kette, sobald sie es bemerkt.
  continueChain(frames: RunFrame[], sender: Sender, deliver: Deliver, result: ChainResult): Promise<RunOutcome>;
}
// stop: höchstens waitMs auf laufende Läufe warten, dann abbrechen. Abgebrochene Läufe bleiben 'running' (Meldung beim nächsten
// Start); ein begonnener Schreibvorgang wird zu Ende gewartet. Neue Anfragen weist der Server ab, nicht der Runner.
export interface StoppableRunner extends Runner { stop(waitMs: number): Promise<void> }

export interface RunnerDeps { registry: Registry; db: Db; model: ModelClient; http: HttpClient; files: TelegramFiles; services: Services; tg: TelegramOut; pictures(tg: TelegramOut): SendPictures; log: Log;
  secrets: ToolRunnerDeps['secrets'];
  runTool(tool: LoadedTool, input: JsonObject, ctx: CallContext, toolUseId: string): Promise<ToolOutcome>;
  parkAndSend(frames: RunFrame[], sender: Sender): Promise<{ parked: true; token: string } | { parked: false; result: Json; unlinkAlerted?: true }>;
  settleLater(runId: string): void;
  alert: ToolRunnerDeps['alert'];
  specialists: readonly string[];   // Ziele einer Abgabe, siehe chatText
  // Einziger Ausgang eines Laufs mit turn: Er sendet, ruft agent.fn_finish_turn und zeigt danach, was fällig ist. Ist der Lauf gescheitert,
  // zuerst tellPause (src/ingress/pause.ts): Der Runner meldet eine KI-Pause erst danach, und dann ist sie schon gesagt.
  finishTurn?(turn: Turn, o: LevelResult, x: { runId: string; sender: Sender }): Promise<void>;
  runMs?: number;   // nur Tests
}

// secret gilt hier für das Paket des Agenten; beim Werkzeug setzt es der Werkzeug-Lauf auf dessen Paket um.
export function contextFor(deps: Pick<RunnerDeps, 'registry' | 'db' | 'model' | 'http' | 'files' | 'secrets' | 'tg' | 'pictures' | 'log'>,
  frame: { run_id: string; agent: string; depth: number; task: string; snapshot?: { household?: boolean }; turn?: Turn }, sender: Sender, signal: AbortSignal): CallContext {
  const agent = deps.registry.agents.get(frame.agent);
  if (!agent) throw new KernError('definition', 'agent_missing');
  const tg = answersOnly(deps.tg, sender.chat_id);
  return {
    runId: frame.run_id, agent: frame.agent, package: agent.package, chatId: sender.chat_id, sender, task: frame.task, depth: frame.depth, turn: frame.turn,
    household: seesHousehold(agent.def, frame.snapshot),
    db: { as: (role) => deps.db.as(role), freeSql: (role, sql, opts) => deps.db.freeSql(role, sql, opts) },
    http: deps.http, files: deps.files, model: deps.model, log: deps.log, signal, tg, pictures: deps.pictures(tg), secret: deps.secrets(agent.package), ...textAccess(deps.db.as('host')),
  };
}

// Ohne noHousehold hat das gemeinsame Tor schon geprüft. Sonst zählt nur das Ergebnis vom Start; fehlt es, gilt die enge Fassung.
const seesHousehold = (def: AgentDef, snapshot?: { household?: boolean }): boolean => !def.noHousehold || snapshot?.household === true;

const nameOf = (t: LoadedBinding | AgentBinding): string => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.as ?? `Call_agent_${t.agent}`);

// Eine Ebene der Kette. root = Lauf der Wurzel: Ihn bekommt settleLater, weil die Datenbank die ganze Kette klärt.
interface Level { agent: LoadedAgent; run: RunLog; root: string; ctx: CallContext; signal: AbortSignal }
// Ergebnis einer Ebene, die zu Ende ist. end wie in RunOutcome.
export type LevelResult =
  | { kind: 'done'; output: string; steps: StepNote[]; end?: LoopEnd['kind'] }
  | { kind: 'refused'; error: string; output?: string }
  // open: Die Zeilen stehen weiter auf 'running', der Runner meldet nichts mehr dazu.
  // resumeAt: wann es laut Anbieter weitergeht.
  | { kind: 'failed'; code: string; open: boolean; resumeAt?: string };
type LevelOutcome = LevelResult | { kind: 'park'; frames: RunFrame[] };

export function makeRunner(deps: RunnerDeps): StoppableRunner {
  const host = deps.db.as('host');
  const memory = makeMemory(deps.db);
  const stopping = new AbortController();
  const active = new Set<Promise<unknown>>();
  // Vom Aufrufer vergebene Kennungen, an denen dieser Dienst rechnet oder rechnete; wird nie geleert.
  const begun = new Set<string>();
  // Ketten mit turn, je Wurzel: die zurückgehaltene Meldung einer KI-Pause. Sofort gesendet, bekäme der Owner zwei Nachrichten, und in der ersten
  // fehlte, dass seine Nachricht gemerkt ist.
  const pauses = new Map<string, (() => Promise<void>) | null>();

  // Hält den Lauf für stop() fest, bis alles samt Senden erledigt ist.
  function track<T>(work: () => Promise<T>): Promise<T> {
    const p = work();
    active.add(p);
    const done = (): void => { active.delete(p); };
    p.then(done, done);
    return p;
  }

  function limited(parent?: AbortSignal): { signal: AbortSignal; clear(): void } {
    const limit = new AbortController();
    const timer = setTimeout(() => limit.abort(new KernError('run', 'run_timeout')), deps.runMs ?? RUN_MS);
    timer.unref();
    return { signal: AbortSignal.any([parent ?? stopping.signal, limit.signal]), clear: () => clearTimeout(timer) };
  }

  const text = async (key: string, lang: string): Promise<string> =>
    (await host.one<{ t: string }>('SELECT core.fn_ui_text($1, $2) AS t', [key, lang]))?.t ?? '';

  // ---- Tore -------------------------------------------------------------------------------------------------------
  // Ein Lesefehler ist für die gemeinsamen Tore kein Grund zu sperren; die Haushalts-Sicht sperrt bei allem außer einem echten true.
  const lenient = async <T>(read: Promise<T>, runId: string): Promise<T | null> => read.catch((err) => {
    deps.log('db_error', { where: 'gate', run_id: runId, code: codeOf(err) });
    return null;
  });
  const askHousehold = async (chatId: string, runId: string): Promise<boolean> =>
    (await lenient(host.one<{ sees: boolean }>('SELECT core.fn_sender_sees_household($1) AS sees', [chatId]), runId))?.sees === true;

  async function gate(agent: LoadedAgent, ctx: CallContext): Promise<{ error: string; output: string } | null> {
    const { chatId, sender, runId } = ctx;

    if (agent.def.gates.packageActive) {
      const s = await lenient(host.fn<{ ok: boolean; reason: string | null; is_owner: boolean }>('core.fn_package_status', { package: agent.package, chat_id: chatId }), runId);
      if (s && s.ok !== true) {
        const key = !s.is_owner ? 'core.dispatch.unavailable' : s.reason === 'inactive' ? 'core.dispatch.inactive'
          : s.reason === 'incomplete' ? 'core.dispatch.incomplete' : 'core.dispatch.not_installed';
        const row = await host.one<{ t: string }>(
          `SELECT core.fn_ui_text($1, $2, jsonb_build_object('name', COALESCE(NULLIF(core.fn_ui_text($3::text || '.package.name', $2), $3::text || '.package.name'), $3::text))) AS t`,
          [key, sender.lang, agent.package]);
        return { error: 'package_inactive', output: row?.t ?? '' };
      }
    }
    if (agent.audience !== 'all' && !(await askHousehold(chatId, runId))) {
      return { error: 'household_only', output: await text('core.dispatch.household_only', sender.lang) };
    }
    if (agent.def.gates.coreOnboarding) {
      const row = await lenient(host.one<{ r: { complete: boolean; viewer_is_member: boolean } }>("SELECT core.fn_onboarding_status('core', $1) AS r", [chatId]), runId);
      if (row?.r.complete === false) {
        const key = row.r.viewer_is_member ? 'core.gate.core_onboarding_wait_owner' : 'core.gate.core_onboarding_required';
        return { error: 'core_onboarding_required', output: await text(key, sender.lang) };
      }
    }
    const own = await agent.def.refuse?.(ctx);
    return own ? { error: 'agent_refused', output: own } : null;
  }

  // ---- Werkzeuge --------------------------------------------------------------------------------------------------
  function ownTool(level: Level, { binding, tool }: LoadedBinding, strict: boolean): LoopTool {
    const fixed = typeof binding.fixed === 'function' ? binding.fixed(level.ctx) : binding.fixed ?? {};
    const fields = boundFields(tool, binding);
    // Als Objekt prüft es der Lader.
    if (Object.keys(fixed).some((f) => !Object.hasOwn(fields, f))) throw new KernError('definition', 'unknown_field');
    return {
      schema: toolSchema(nameOf({ binding, tool }), tool, { ...binding, fixed }, strict), confidential: tool.def.confidential === true,
      async run(input, toolUseId) {
        const checked = checkInput(fields, input, fixed);
        if (!checked.ok) return { kind: 'result', value: { ok: false, reason: checked.reason }, isError: true };
        const allowed = await deps.services.allow(binding.use, level.agent.package, level.ctx.chatId);
        if (!allowed.ok) return { kind: 'result', value: allowed as ToolRefusal };
        return deps.runTool(tool, checked.input, level.ctx, toolUseId);
      },
    };
  }

  // Ergebnis eines Unter-Laufs für den Verteiler. Bei einem Fehler nennt der Text, ob vorher schon etwas gespeichert wurde: Sonst
  // sagte der Verteiler „hat nicht geklappt“ und der Nutzer trüge doppelt ein.
  async function childResult(r: LevelResult, childRunId: string, lang: string): Promise<ToolResult> {
    if (r.kind === 'done') return { value: { output: r.output } };
    if (r.kind === 'refused') return { value: { ok: false, error: r.error, output: r.output } };
    if (r.open) throw new RunLeftOpen('run', r.code);
    return { value: { ok: false, error: r.code, output: await failureText(childRunId, lang) }, isError: true };
  }

  function subAgent(level: Level, b: AgentBinding, strict: boolean): LoopTool {
    const target = deps.registry.agents.get(b.agent);
    if (!target) throw new KernError('definition', 'agent_missing');
    return {
      schema: {
        name: nameOf(b), description: b.description ?? target.routerDescription,
        input_schema: { type: 'object', properties: {}, required: [], additionalProperties: false }, ...(strict ? { strict: true } : {}),
      },
      async run() {
        // Der Auftrag ist die Nachricht des Nutzers, wörtlich: Der Verteiler wählt nur, er formuliert nicht um. Was er dem Aufruf
        // trotzdem beilegt, zählt nicht; eine Absage kostete nur einen weiteren Modell-Aufruf.
        const task = level.agent.def.childTask?.(level.ctx, b.agent) ?? level.ctx.task;
        const child = await enter(target, { task, chat_id: level.ctx.chatId, deliver: 'poll' }, level);
        if (child.outcome.kind === 'park') {
          const request = child.outcome.frames.at(-1)?.pending as PendingWrite;
          return { kind: 'park', request, frames: child.outcome.frames };
        }
        return { kind: 'result', ...(await childResult(child.outcome, child.runId, level.ctx.sender.lang)) };
      },
    };
  }

  function loopTools(level: Level): LoopTool[] {
    const { noHousehold, strictTools } = level.agent.def;
    const strict = strictTools === true;
    const allowed = noHousehold && !level.ctx.household ? level.agent.tools.filter((t) => noHousehold.tools.includes(nameOf(t))) : level.agent.tools;
    return allowed.map((t) => ('tool' in t ? ownTool(level, t, strict) : subAgent(level, t, strict)));
  }

  const isKnownTool = (name: string): boolean => {
    for (const a of deps.registry.agents.values()) {
      if (a.tools.some((t) => name === nameOf(t))) return true;
    }
    return false;
  };

  // ---- Eine Ebene -------------------------------------------------------------------------------------------------
  async function modelId(def: AgentDef, pkg: string): Promise<string> {
    const row = await host.one<{ id: string }>("SELECT m.n8n_model_id AS id FROM agent.ai_models m WHERE m.model_key = core.fn_config_require($1, 'model', $2)", [pkg, def.model.configKey]);
    if (!row?.id) throw new KernError('config', 'missing_model');
    return row.id;
  }

  // Schleife bis Antwort oder Karte; gemeinsam für Start und Weitermachen.
  async function drive(level: Level, s: { snapshot: RunFrame['snapshot']; history: Message[]; notes: StepNote[]; resumed: boolean }): Promise<LevelOutcome> {
    const { agent, run, ctx, signal } = level;
    const { def } = agent;
    const maxIterations = def.noHousehold && !ctx.household ? Math.min(s.snapshot.maxIterations, def.noHousehold.maxIterations) : s.snapshot.maxIterations;
    const r = await runLoop({
      model: deps.model, tools: loopTools(level), history: s.history, notes: s.notes, emptyOk: def.emptyOk === true, unusable: def.unusable,
      request: { usageName: def.usageName, model: s.snapshot.model, system: s.snapshot.system, maxTokens: def.model.maxTokens, effort: def.model.effort },
      ...(s.resumed ? { startIteration: s.snapshot.iterations } : {}), maxIterations,
      run, signal, log: deps.log, isKnownTool,
    }).catch(async (err: unknown) => {
      if (!(err instanceof ModelFailed) || def.onLoopFailure !== 'finish' || await isPause(err)) throw err;
      return { kind: 'failed' as const, err, notes: err.notes };
    });
    const frame = { run_id: run.runId, agent: def.name, depth: ctx.depth, task: ctx.task, turn: ctx.turn };
    if (r.kind === 'park') {
      const below = r.frames[0];
      const own: RunFrame = {
        ...frame, snapshot: { ...s.snapshot, iterations: r.iterations, maxIterations }, history: r.history, notes: r.notes,
        pending: below ? { kind: 'agent', tool_use_id: r.toolUseId, agent: below.agent } : r.request,
      };
      return { kind: 'park', frames: [own, ...r.frames] };
    }
    if (r.kind !== 'text') {
      const err = r.kind === 'failed' ? r.err : new KernError('run', 'max_iterations');
      if (def.onLoopFailure !== 'finish') throw err;
      await run.step({ kind: 'error', code: codeOf(err) });
      await deps.alert(`agent.${def.name}`, err, run.runId);
    }
    const final: Pick<LoopEnd, 'kind' | 'text'> = r.kind === 'text' ? { kind: 'answer', text: r.text } : { kind: r.kind, text: '' };
    const next = def.afterLoop?.(ctx, { ...final, steps: r.notes });
    if (!next) return conclude(level, final, r.notes);

    const target = deps.registry.agents.get(next.agent);
    if (!target) throw new KernError('definition', 'agent_missing');
    const use: ToolUseBlock = { type: 'tool_use', id: `toolu_handover_${randomBytes(4).toString('hex')}`, name: `Call_agent_${next.agent}`, input: {} };
    const child = await enter(target, { task: next.task, chat_id: ctx.chatId, deliver: 'poll' }, level);
    if (child.outcome.kind === 'park') {
      // Der gebaute Aufruf steht hinter signierten Denkblöcken und darf nie ans Modell. reenter braucht ihn nur, um das Ergebnis zuzuordnen.
      const own: RunFrame = { ...frame, snapshot: { ...s.snapshot, maxIterations, final }, history: [...s.history, { role: 'assistant', content: [use] }], notes: r.notes, pending: { kind: 'agent', tool_use_id: use.id, agent: next.agent } };
      return { kind: 'park', frames: [own, ...child.outcome.frames] };
    }
    return conclude(level, final, [...r.notes, await record(level, use, await childResult(child.outcome, child.runId, ctx.sender.lang))]);
  }

  // Der Anbieter sperrt oder ist gestört: Dafür gibt es eine eigene Meldung, und jeder weitere Aufruf scheiterte ebenso.
  async function isPause(err: KernError): Promise<boolean> {
    const row = await host.one<{ kind: string | null }>('SELECT core.fn_llm_kind($1) AS kind', [err.code]);
    return !!row?.kind && row.kind !== 'unknown';
  }

  async function record({ agent, run }: Pick<Level, 'agent' | 'run'>, use: ToolUseBlock, result: ToolResult): Promise<StepNote> {
    const note = noteOf(use, storable(result.value), result.isError === true);
    const confidential = !result.isError && agent.tools.some((t) => 'tool' in t && nameOf(t) === use.name && t.tool.def.confidential);
    await run.step({ kind: 'tool', name: use.name, ref: use.id, ok: note.ok, content: { input: note.input, result: stepContent(note.result, confidential) } });
    return note;
  }

  async function conclude({ agent: { def }, run, ctx }: Level, final: Pick<LoopEnd, 'kind' | 'text'>, steps: StepNote[]): Promise<LevelResult> {
    const ready = final.kind === 'answer' ? finalReply(final.text, ctx.task, steps, { emptyOk: def.emptyOk === true, specialists: deps.specialists }) : final.text;
    const output = ready || (def.emptyOk || def.onLoopFailure === 'finish' ? '' : await text('core.dispatch.no_answer', ctx.sender.lang));
    // Ins Gedächtnis kommt die gesendete Fassung, aber nie der Ersatztext: Den ahmte es sonst nach, und aus einem Zug ohne Antwort lernte es das Falsche.
    if (def.memory && final.kind === 'answer') {
      const said = def.memoryText ? await def.memoryText({ ...final, steps }, ctx) : ready;
      await memory.append(def.memory.name, ctx.chatId, ctx.task, said || undefined, steps);
    }
    await run.finish('done', { output });
    deps.log('run_finished', { run_id: run.runId, agent: def.name, steps: steps.length });
    return { kind: 'done', output, steps, ...(final.kind === 'answer' ? {} : { end: final.kind }) };
  }

  // Einziger Ausgang jedes gescheiterten Laufs. Pausen des Anbieters und Test-Chats erkennt der Fehler-Fänger selbst.
  async function fail({ name, run, root }: { name: string; run: RunLog; root: string }, err: unknown): Promise<LevelOutcome> {
    const code = codeOf(err);
    deps.log('run_failed', { run_id: run.runId, agent: name, code });
    // Schon weiter unten gemeldet.
    if (err instanceof RunLeftOpen) return { kind: 'failed', code, open: true };
    if (err instanceof KernError && err.kind === 'run' && err.code === 'write_unknown') {
      deps.settleLater(root);
      await deps.alert(`agent.${name}`, err, run.runId);
      return { kind: 'failed', code, open: true };
    }
    if (stopping.signal.aborted) return { kind: 'failed', code: 'stopped', open: true };
    let open = false;
    try {
      await run.step({ kind: 'error', code });
      await run.finish('failed', { code });
    } catch (dbErr) {
      deps.log('db_error', { where: 'run_finish', run_id: run.runId, code: codeOf(dbErr) });
      deps.settleLater(root);
      open = true;
    }
    // sender_unlinked trifft jede Ebene der Kette; climb meldet es einmal.
    if (!(err instanceof KernError && (err.kind === 'http' || err.code === 'sender_unlinked'))) {
      const tell = (): Promise<void> => deps.alert(`agent.${name}`, err, run.runId);
      if (pauses.has(root) && err instanceof KernError && err.kind === 'model' && await isPause(err).catch(() => false)) pauses.set(root, tell);
      else await tell();
    }
    return { kind: 'failed', code, open, ...(err instanceof KernError && err.resumeAt ? { resumeAt: err.resumeAt } : {}) };
  }

  // Am Ende der Kette oder vor einer Karte. Hat finishTurn die Pause schon gesagt, sendet core.fn_llm_incident_note kein zweites Mal.
  async function tellHeld(root: string): Promise<void> {
    const held = pauses.get(root);
    pauses.delete(root);
    await held?.();
  }

  // Ob dieser Aufruf den Lauf rechnen darf. existing und fresh zusammen heißt: Die Zeile steht, aber die Bestätigung ging verloren, und niemand
  // rechnet daran (alte Läufe hat fn_run_recover beim Start beendet). begun entscheidet auch zwischen zwei gleichzeitigen Starts, deren
  // Antworten sich überholen. Prüfen und eintragen ohne await dazwischen.
  function claims(runId: string, existing: boolean, fresh: boolean): boolean {
    if (begun.has(runId) || (existing && !fresh)) return false;
    begun.add(runId);
    return true;
  }

  // onRow: die Lauf-Zeile steht; mine = dieser Aufruf rechnet. runId leer: Es gibt nichts zu rechnen und nichts zu melden.
  async function enter(agent: LoadedAgent, req: Omit<RunRequest, 'agent'>, parent?: Level, onRow?: (runId: string, mine: boolean) => void): Promise<{ runId: string; sender: Sender | null; outcome: LevelOutcome }> {
    const { def } = agent;
    const started = await startRun(deps.db, { kind: 'agent', name: def.name, chat_id: req.chat_id, task: req.task, deliver: req.deliver, run_id: req.run_id, turn: req.turn, update_id: req.update_id, ...(parent ? { parent_run_id: parent.run.runId } : {}) });
    if ('ok' in started) return { runId: '', sender: null, outcome: { kind: 'refused', error: started.error } };
    const { log: run, depth, sender } = started;
    const mine = req.run_id === undefined || claims(run.runId, started.existing, started.fresh);
    onRow?.(run.runId, mine);
    if (!mine) return { runId: '', sender, outcome: { kind: 'refused', error: 'run_exists' } };
    const root = parent?.root ?? run.runId;
    if (req.turn) pauses.set(root, null);
    deps.log('run_start', { run_id: run.runId, agent: def.name, depth });
    const limit = limited(parent?.signal);
    try {
      if (!sender) throw new KernError('run', 'sender_missing');
      const view = def.noHousehold ? { household: await askHousehold(req.chat_id, run.runId) } : {};
      const ctx = contextFor(deps, { run_id: run.runId, agent: def.name, depth, task: req.task, snapshot: view, turn: req.turn }, sender, limit.signal);
      const refused = await gate(agent, ctx);
      if (refused) {
        // Der Lauf endet als done; nur hieraus liest agent.fn_run_collect den Code.
        await run.step({ kind: 'error', name: 'refused', code: refused.error });
        await run.finish('done', { output: refused.output });
        deps.log('run_finished', { run_id: run.runId, agent: def.name, code: refused.error });
        return { runId: run.runId, sender, outcome: { kind: 'refused', ...refused } };
      }
      const model = await modelId(def, agent.package);
      const system = await buildSystem(def, ctx);
      const past = def.memory ? await memory.window(def.memory.name, ctx.chatId, def.memory.turns) : [];
      const maxIterations = typeof def.maxIterations === 'function' ? def.maxIterations(req.task) : def.maxIterations;
      const outcome = await drive({ agent, run, root, ctx, signal: limit.signal }, { snapshot: { system, model, iterations: 0, maxIterations, ...view }, history: withTask(past, req.task), notes: [], resumed: false });
      return { runId: run.runId, sender, outcome };
    } catch (err) {
      return { runId: run.runId, sender, outcome: await fail({ name: def.name, run, root }, err) };
    } finally { limit.clear(); }
  }

  async function reenter(frame: RunFrame, root: string, sender: Sender, result: ToolResult): Promise<LevelOutcome> {
    const run = openRun(deps.db, frame.run_id);
    const agent = deps.registry.agents.get(frame.agent);
    const limit = limited();
    try {
      // Ein neuer Lauf aus diesem Chat käme nicht an den Toren vorbei, also macht auch der alte nicht weiter.
      if (await senderLeft(deps.db, frame.run_id)) throw new KernError('run', 'sender_unlinked');
      // Nach einem Update kann der Agent fehlen; der Lauf endet dann geordnet statt zu hängen.
      if (!agent) throw new KernError('definition', 'agent_missing');
      const ctx = contextFor(deps, frame, sender, limit.signal);
      const uses = toolUses(frame.history.at(-1)?.content ?? []);
      const use = uses.find((u) => u.id === frame.pending.tool_use_id);
      if (!use) throw new KernError('run', 'history_mismatch');
      const note = await record({ agent, run }, use, result);
      const level: Level = { agent, run, root, ctx, signal: limit.signal };
      const notes = [...frame.notes, note];
      if (frame.snapshot.final) return await conclude(level, frame.snapshot.final, notes);
      return await drive(level, { snapshot: frame.snapshot, history: [...frame.history, answerUses(uses, use.id, note.result, result.isError === true)], notes, resumed: true });
    } catch (err) {
      return await fail({ name: frame.agent, run, root }, err);
    } finally { limit.clear(); }
  }

  // ---- Kette und Antwort ------------------------------------------------------------------------------------------
  // Von unten nach oben; hält an, sobald eine Ebene wieder auf eine Karte wartet.
  async function climb(frames: RunFrame[], sender: Sender, deliver: Deliver, { unlinkAlerted, ...first }: ChainResult): Promise<RunOutcome> {
    const root = frames[0];
    if (!root) throw new KernError('run', 'empty_chain');
    if (root.turn && !pauses.has(root.run_id)) pauses.set(root.run_id, null);
    let result: ToolResult = first;
    let alerted = unlinkAlerted === true;
    for (let i = frames.length - 1; i >= 0; i--) {
      const frame = frames[i] as RunFrame;
      const outcome = await reenter(frame, root.run_id, sender, result);
      if (outcome.kind === 'park') return hold([...frames.slice(0, i), ...outcome.frames], sender, deliver);
      if (outcome.kind === 'failed' && outcome.code === 'sender_unlinked' && !alerted) {
        alerted = true;
        await deps.alert(`agent.${frame.agent}`, new KernError('run', 'sender_unlinked'), frame.run_id);
      }
      if (i === 0 || (outcome.kind === 'failed' && outcome.open)) return settle(root.run_id, sender.chat_id, sender, deliver, outcome, root.turn);
      try { result = await childResult(outcome, frame.run_id, sender.lang); }
      // Der Text zum Fehler war nicht lesbar: Der Verteiler bekommt nur den Code.
      catch { result = { value: { ok: false, error: 'agent_failed' }, isError: true }; }
    }
    throw new KernError('run', 'empty_chain');
  }

  async function hold(frames: RunFrame[], sender: Sender, deliver: Deliver): Promise<RunOutcome> {
    const root = frames[0] as RunFrame;
    let held: Awaited<ReturnType<RunnerDeps['parkAndSend']>>;
    try {
      held = await deps.parkAndSend(frames, sender);
    } catch (err) {
      return settle(root.run_id, sender.chat_id, sender, deliver, await failChain(frames, err), root.turn);
    }
    if (!held.parked) return climb(frames, sender, deliver, { value: held.result, ...(held.unlinkAlerted ? { unlinkAlerted: true } : {}) });
    await tellHeld(root.run_id);
    deps.log('run_parked', { run_id: root.run_id, levels: frames.length });
    return { status: 'parked', run_id: root.run_id, token: held.token };
  }

  // Unterste Ebene zuerst: Ein Lauf mit offenem Unter-Lauf lässt sich nicht beenden. Ein Fehler, ein Alarm.
  async function failChain(frames: RunFrame[], err: unknown): Promise<LevelOutcome> {
    const root = (frames[0] as RunFrame).run_id;
    let outcome: LevelOutcome = { kind: 'failed', code: codeOf(err), open: false };
    for (const f of [...frames].reverse()) {
      const leaf = f === frames.at(-1);
      const run = openRun(deps.db, f.run_id);
      if (leaf) outcome = await fail({ name: f.agent, run, root }, err);
      else if (outcome.kind === 'failed' && !outcome.open) {
        try { await run.finish('failed', { code: outcome.code }); }
        catch { deps.settleLater(root); outcome = { ...outcome, open: true }; }
      }
    }
    return outcome;
  }

  // Sagt nach einem Fehler, ob schon etwas gespeichert ist: Niemand soll eine gespeicherte Eingabe wiederholen.
  async function failureText(runId: string, lang: string): Promise<string> {
    const { saved } = await host.fn<{ saved: string }>('agent.fn_run_saved', { run_id: runId });
    return text(SAVED_TEXT[saved] ?? 'core.dispatch.no_answer', lang);
  }

  // Ende der Wurzel: einmal senden, Karten-Sperre des Chats lösen, Ergebnis für den Aufrufer. Bei 'poll' löst die Sperre, wer sendet: Eine
  // neue Nachricht liefe sonst neben der noch nicht gesendeten Antwort. Mit turn macht beides finishTurn; scheitert es, fällt hier wenigstens
  // die Sperre.
  async function settle(runId: string, chatId: string, sender: Sender | null, deliver: Deliver, o: LevelOutcome, turn?: Turn): Promise<RunOutcome> {
    if (o.kind === 'park') throw new KernError('run', 'unexpected_park');
    // Offen gebliebene Läufe beendet fn_run_recover, erst danach erfährt es der Nutzer; jede Nachricht hier wäre eine zweite, womöglich falsche.
    if (o.kind === 'failed' && o.open) {
      await tellHeld(runId);
      return { status: 'failed', run_id: runId, code: o.code };
    }
    let released = false;
    try {
      const unlinked = o.kind === 'failed' && o.code === 'sender_unlinked';
      if (turn && sender && deps.finishTurn && !unlinked) {
        await deps.finishTurn(turn, o, { runId, sender });
        released = true;
      } else if (deliver === 'telegram' && /^[0-9]+$/.test(chatId) && !unlinked) {
        const lang = sender?.lang ?? 'en';
        const out = o.kind === 'failed' ? await failureText(runId, lang) : o.kind === 'done' ? await replyText(o.output, lang, deps.specialists, text) : o.output;
        if (out) await deps.tg.sendText(chatId, out);
      }
    } catch (err) {
      deps.log('telegram_error', { run_id: runId, code: codeOf(err) });
      await deps.alert('agent.reply', err, runId);
    }
    if (deliver === 'telegram' && !released) {
      const [fn, p] = turn ? ['agent.fn_finish_turn', { run_id: runId, chat_id: chatId }] as const : ['agent.fn_delete_hitl_pending', { chat_id: chatId }] as const;
      await host.fn(fn, p).catch((err) => deps.log('db_error', { where: 'hitl_pending', run_id: runId, code: codeOf(err) }));
    }
    await tellHeld(runId);
    if (o.kind === 'failed') return { status: 'failed', run_id: runId, code: o.code };
    if (o.kind === 'refused') return { status: 'refused', error: o.error, ...(o.output === undefined ? {} : { output: o.output }) };
    return { status: 'done', run_id: runId, output: o.output, steps: o.steps, ...(o.end ? { end: o.end } : {}) };
  }

  async function begin(req: RunRequest, onRow?: (runId: string, mine: boolean) => void): Promise<RunOutcome> {
    const agent = deps.registry.agents.get(req.agent);
    if (!agent) return { status: 'refused', error: 'unknown_agent' };
    let entered: Awaited<ReturnType<typeof enter>>;
    try {
      // Vor der Lauf-Zeile: Sonst rechnete ein Lauf, dessen Antwort niemand sendet.
      if (req.turn && !deps.finishTurn) throw new KernError('definition', 'finish_turn_missing');
      entered = await enter(agent, req, undefined, onRow);
    } catch (err) {
      // Ohne Lauf-Zeile keine Sprache und kein Text: Hier hilft nur der Alarm. Der Fehler-Fänger erkennt Test-Chats an der Lauf-Zeile.
      deps.log('run_failed', { agent: req.agent, code: codeOf(err) });
      if (!req.chat_id.startsWith('test_')) await deps.alert(`agent.${req.agent}`, err);
      return { status: 'failed', run_id: '', code: codeOf(err) };
    }
    const { runId, sender, outcome } = entered;
    if (!runId && outcome.kind === 'refused') return { status: 'refused', error: outcome.error };
    if (outcome.kind === 'park' && sender) return hold(outcome.frames, sender, req.deliver);
    return settle(runId, req.chat_id, sender, req.deliver, outcome, req.turn);
  }

  return {
    open: (req) => new Promise((resolve) => {
      const outcome = track(() => begin(req, (run_id, mine) => { resolve({ ok: true, run_id, outcome: mine ? outcome : null }); }));
      // Steht die Zeile, ist die Zusage schon gegeben und dies wirkungslos. Der Aufrufer muss outcome nicht beachten.
      outcome.then((o) => { resolve({ ok: false, error: o.status === 'refused' ? o.error : o.status === 'failed' ? o.code : 'unexpected' }); }, (err) => {
        deps.log('run_failed', { agent: req.agent, code: codeOf(err) });
        resolve({ ok: false, error: codeOf(err) });
      });
    }),
    start: (req) => track(() => begin(req)),
    continueChain: (frames, sender, deliver, result) => track(() => climb(frames, sender, deliver, result)),
    async stop(waitMs) {
      const idle = async (): Promise<void> => { while (active.size) await Promise.allSettled([...active]); };
      let timer: NodeJS.Timeout | undefined;
      await Promise.race([idle(), new Promise<void>((r) => { timer = setTimeout(r, waitMs); })]);
      clearTimeout(timer);
      if (!active.size) return;
      stopping.abort(new KernError('run', 'stopped'));
      await idle();
    },
  };
}

// Was von einer Antwort in den Chat geht, wenn der Kern sie selbst sendet; leer = nichts.
export async function replyText(output: string, lang: string, specialists: readonly string[], text: (key: string, lang: string) => Promise<string>): Promise<string> {
  const reply = chatText(output, specialists);
  return reply.notice ? [await text(reply.notice, lang), reply.rest].filter(Boolean).join('\n') : reply.text;
}

// Endet das Gedächtnis mit dem Nutzer (Antwort ging verloren), kommt der Auftrag in dieselbe Nachricht: Die Rollen wechseln so ab.
export function withTask(past: Message[], task: string): Message[] {
  const last = past.at(-1);
  if (last?.role !== 'user') return [...past, { role: 'user', content: task }];
  const before = typeof last.content === 'string' ? [{ type: 'text' as const, text: last.content }] : last.content;
  return [...past.slice(0, -1), { role: 'user', content: [...before, { type: 'text', text: task }] }];
}
