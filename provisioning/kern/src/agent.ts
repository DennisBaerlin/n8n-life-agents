// Ein Agenten-Lauf von der Nachricht bis zur Antwort: Lauf anlegen, Tore, System-Prompt, Gedächtnis, Schleife, Antwort senden.
// Dazu das Weitermachen einer Kette nach der Karte. Vorbild der Tore: agent.sub_dispatch_agent und New-AdvisorGateChain.
import { textAccess } from './card_text.ts';
import { checkInput, toolSchema } from './check_input.ts';
import { codeOf } from './log.ts';
import { answerUses, noteOf, runLoop, RunLeftOpen, storable, toolUses, type LoopTool } from './loop.ts';
import { makeMemory } from './memory.ts';
import { buildSystem } from './prompt.ts';
import { openRun, senderLeft, startRun, type RunLog } from './runlog.ts';
import type { Services } from './services.ts';
import type { ToolRunnerDeps } from './write_tool.ts';
import { KernError, type AgentBinding, type AgentDef, type CallContext, type Db, type Deliver, type Fields, type HttpClient, type Json, type JsonObject, type LoadedAgent, type LoadedBinding, type LoadedTool, type Log, type Message, type ModelClient, type Opened, type PendingWrite, type Registry, type RunFrame, type RunOutcome, type RunRequest, type Sender, type StepNote, type TelegramFiles, type TelegramOut, type ToolOutcome, type ToolRefusal } from './types.ts';

// Ein Lauf rechnet höchstens so lange am Stück; die Wartezeit auf eine Karte zählt nicht.
const RUN_MS = 25 * 60_000;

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

export interface RunnerDeps { registry: Registry; db: Db; model: ModelClient; http: HttpClient; files: TelegramFiles; services: Services; tg: TelegramOut; log: Log;
  secrets: ToolRunnerDeps['secrets'];
  runTool(tool: LoadedTool, input: JsonObject, ctx: CallContext, toolUseId: string): Promise<ToolOutcome>;
  parkAndSend(frames: RunFrame[], sender: Sender): Promise<{ parked: true; token: string } | { parked: false; result: Json; unlinkAlerted?: true }>;
  settleLater(runId: string): void;
  alert: ToolRunnerDeps['alert'];
  specialists: readonly string[];   // Ziele einer Abgabe, siehe chatText
  runMs?: number;   // nur Tests
}

// secret gilt hier für das Paket des Agenten; beim Werkzeug setzt es der Werkzeug-Lauf auf dessen Paket um.
export function contextFor(deps: Pick<RunnerDeps, 'registry' | 'db' | 'model' | 'http' | 'files' | 'secrets' | 'tg' | 'log'>,
  frame: { run_id: string; agent: string; depth: number; task: string; snapshot?: { household?: boolean } }, sender: Sender, signal: AbortSignal): CallContext {
  const agent = deps.registry.agents.get(frame.agent);
  if (!agent) throw new KernError('definition', 'agent_missing');
  return {
    runId: frame.run_id, agent: frame.agent, package: agent.package, chatId: sender.chat_id, sender, task: frame.task, depth: frame.depth,
    household: seesHousehold(agent.def, frame.snapshot),
    db: { as: (role) => deps.db.as(role), freeSql: (role, sql, opts) => deps.db.freeSql(role, sql, opts) },
    http: deps.http, files: deps.files, model: deps.model, log: deps.log, signal, tg: deps.tg, secret: deps.secrets(agent.package), ...textAccess(deps.db.as('host')),
  };
}

// Ohne noHousehold hat das gemeinsame Tor schon geprüft. Sonst zählt nur das Ergebnis vom Start; fehlt es, gilt die enge Fassung.
const seesHousehold = (def: AgentDef, snapshot?: { household?: boolean }): boolean => !def.noHousehold || snapshot?.household === true;

const nameOf = (t: LoadedBinding | AgentBinding): string => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.as ?? `Call_agent_${t.agent}`);

// Eine Ebene der Kette. root = Lauf der Wurzel: Ihn bekommt settleLater, weil die Datenbank die ganze Kette klärt.
interface Level { agent: LoadedAgent; run: RunLog; root: string; ctx: CallContext; signal: AbortSignal }
type LevelOutcome =
  | { kind: 'done'; output: string; steps: StepNote[] }
  | { kind: 'refused'; error: string; output?: string }
  | { kind: 'park'; frames: RunFrame[] }
  // open: Die Zeilen stehen weiter auf 'running', der Runner meldet nichts mehr dazu.
  | { kind: 'failed'; code: string; open: boolean };

export function makeRunner(deps: RunnerDeps): StoppableRunner {
  const host = deps.db.as('host');
  const memory = makeMemory(deps.db);
  const stopping = new AbortController();
  const active = new Set<Promise<unknown>>();
  // Vom Aufrufer vergebene Kennungen, an denen dieser Dienst rechnet oder rechnete; wird nie geleert.
  const begun = new Set<string>();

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
    const fields = tool.def.fields as Fields;
    // Als Objekt prüft es der Lader.
    if (Object.keys(fixed).some((f) => !Object.hasOwn(fields, f))) throw new KernError('definition', 'unknown_field');
    return {
      schema: toolSchema(nameOf({ binding, tool }), tool, { ...binding, fixed }, strict),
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
  async function childResult(r: Exclude<LevelOutcome, { kind: 'park' }>, childRunId: string, lang: string): Promise<ToolResult> {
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
      async run(input) {
        const checked = checkInput({}, input, {});
        if (!checked.ok) return { kind: 'result', value: { ok: false, reason: checked.reason }, isError: true };
        // Der Auftrag ist die Nachricht des Nutzers, wörtlich: Der Verteiler wählt nur, er formuliert nicht um.
        const child = await enter(target, { task: level.ctx.task, chat_id: level.ctx.chatId, deliver: 'poll' }, level);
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
      model: deps.model, tools: loopTools(level), history: s.history, notes: s.notes, emptyOk: def.emptyOk === true,
      request: { usageName: def.usageName, model: s.snapshot.model, system: s.snapshot.system, maxTokens: def.model.maxTokens, effort: def.model.effort },
      ...(s.resumed ? { startIteration: s.snapshot.iterations } : {}), maxIterations,
      run, signal, log: deps.log, isKnownTool,
    });
    if (r.kind === 'exhausted') throw new KernError('run', 'max_iterations');
    if (r.kind === 'park') {
      const below = r.frames[0];
      const frame: RunFrame = {
        run_id: run.runId, agent: def.name, depth: ctx.depth, task: ctx.task, snapshot: { ...s.snapshot, iterations: r.iterations, maxIterations },
        history: r.history, notes: r.notes,
        pending: below ? { kind: 'agent', tool_use_id: r.toolUseId, agent: below.agent } : r.request,
      };
      return { kind: 'park', frames: [frame, ...r.frames] };
    }
    const output = r.text || (def.emptyOk ? '' : await text('core.dispatch.no_answer', ctx.sender.lang));
    // Ins Gedächtnis nur, was das Modell gesagt hat: Den Ersatztext ahmte es sonst nach.
    if (def.memory) await memory.append(def.memory.name, ctx.chatId, ctx.task, r.text || undefined, r.notes);
    await run.finish('done', { output });
    deps.log('run_finished', { run_id: run.runId, agent: def.name, steps: r.notes.length });
    return { kind: 'done', output, steps: r.notes };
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
    if (!(err instanceof KernError && (err.kind === 'http' || err.code === 'sender_unlinked'))) await deps.alert(`agent.${name}`, err, run.runId);
    return { kind: 'failed', code, open };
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
    const started = await startRun(deps.db, { kind: 'agent', name: def.name, chat_id: req.chat_id, task: req.task, deliver: req.deliver, run_id: req.run_id, ...(parent ? { parent_run_id: parent.run.runId } : {}) });
    if ('ok' in started) return { runId: '', sender: null, outcome: { kind: 'refused', error: started.error } };
    const { log: run, depth, sender } = started;
    const mine = req.run_id === undefined || claims(run.runId, started.existing, started.fresh);
    onRow?.(run.runId, mine);
    if (!mine) return { runId: '', sender, outcome: { kind: 'refused', error: 'run_exists' } };
    const root = parent?.root ?? run.runId;
    deps.log('run_start', { run_id: run.runId, agent: def.name, depth });
    const limit = limited(parent?.signal);
    try {
      if (!sender) throw new KernError('run', 'sender_missing');
      const view = def.noHousehold ? { household: await askHousehold(req.chat_id, run.runId) } : {};
      const ctx = contextFor(deps, { run_id: run.runId, agent: def.name, depth, task: req.task, snapshot: view }, sender, limit.signal);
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
      const value = storable(result.value);
      const note = noteOf(use, value, result.isError === true);
      await run.step({ kind: 'tool', name: use.name, ref: use.id, ok: note.ok, content: { input: note.input, result: note.result } });
      return await drive({ agent, run, root, ctx, signal: limit.signal }, {
        snapshot: frame.snapshot, history: [...frame.history, answerUses(uses, use.id, value, result.isError === true)], notes: [...frame.notes, note], resumed: true,
      });
    } catch (err) {
      return await fail({ name: frame.agent, run, root }, err);
    } finally { limit.clear(); }
  }

  // ---- Kette und Antwort ------------------------------------------------------------------------------------------
  // Von unten nach oben; hält an, sobald eine Ebene wieder auf eine Karte wartet.
  async function climb(frames: RunFrame[], sender: Sender, deliver: Deliver, { unlinkAlerted, ...first }: ChainResult): Promise<RunOutcome> {
    const root = frames[0];
    if (!root) throw new KernError('run', 'empty_chain');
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
      if (i === 0 || (outcome.kind === 'failed' && outcome.open)) return settle(root.run_id, sender.chat_id, sender, deliver, outcome);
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
      return settle(root.run_id, sender.chat_id, sender, deliver, await failChain(frames, err));
    }
    if (!held.parked) return climb(frames, sender, deliver, { value: held.result, ...(held.unlinkAlerted ? { unlinkAlerted: true } : {}) });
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
    const { saved } = await host.fn<{ saved: 'none' | 'all' | 'partly' }>('agent.fn_run_saved', { run_id: runId });
    return text(saved === 'all' ? 'core.run.interrupted_saved' : saved === 'partly' ? 'core.run.interrupted_partly' : 'core.dispatch.no_answer', lang);
  }

  // Ende der Wurzel: einmal senden, Karten-Sperre des Chats lösen, Ergebnis für den Aufrufer. Bei 'poll' löst die Sperre, wer sendet: Eine
  // neue Nachricht liefe sonst neben der noch nicht gesendeten Antwort.
  async function settle(runId: string, chatId: string, sender: Sender | null, deliver: Deliver, o: LevelOutcome): Promise<RunOutcome> {
    if (o.kind === 'park') throw new KernError('run', 'unexpected_park');
    // Offen gebliebene Läufe beendet fn_run_recover, erst danach erfährt es der Nutzer; jede Nachricht hier wäre eine zweite, womöglich falsche.
    if (o.kind === 'failed' && o.open) return { status: 'failed', run_id: runId, code: o.code };
    try {
      const unlinked = o.kind === 'failed' && o.code === 'sender_unlinked';
      if (deliver === 'telegram' && /^[0-9]+$/.test(chatId) && !unlinked) {
        const lang = sender?.lang ?? 'en';
        const out = o.kind === 'failed' ? await failureText(runId, lang) : o.kind === 'done' ? await replyText(o.output, lang, deps.specialists, text) : o.output;
        if (out) await deps.tg.sendText(chatId, out);
      }
    } catch (err) {
      deps.log('telegram_error', { run_id: runId, code: codeOf(err) });
      await deps.alert('agent.reply', err, runId);
    }
    if (deliver === 'telegram') await host.fn('agent.fn_delete_hitl_pending', { chat_id: chatId }).catch((err) => deps.log('db_error', { where: 'hitl_pending', run_id: runId, code: codeOf(err) }));
    if (o.kind === 'failed') return { status: 'failed', run_id: runId, code: o.code };
    if (o.kind === 'refused') return { status: 'refused', error: o.error, ...(o.output === undefined ? {} : { output: o.output }) };
    return { status: 'done', run_id: runId, output: o.output, steps: o.steps };
  }

  async function begin(req: RunRequest, onRow?: (runId: string, mine: boolean) => void): Promise<RunOutcome> {
    const agent = deps.registry.agents.get(req.agent);
    if (!agent) return { status: 'refused', error: 'unknown_agent' };
    let entered: Awaited<ReturnType<typeof enter>>;
    try {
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
    return settle(runId, req.chat_id, sender, req.deliver, outcome);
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

// Zeilen, die das Modell für den Verteiler schreibt (Knöpfe, nächster Schritt, bewusst nichts, Abgabe). Muster wörtlich aus
// scripts/lib/next_step_marker.ps1 und choices_marker.ps1. Hier fallen sie nur weg, wie in New-TelegramRelayChain; wer mit 'poll' fragt,
// bekommt sie in output unverändert und macht Knöpfe daraus.
export const MARKER_LINES = [
  /^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$/,
  /^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$/,
  /^\s*NO_REPLY\s*$/,
];
// Als letzte Zeile in jeder Schreibweise eine Abgabe, mitten im Text nur HANDOVER in Großbuchstaben mit einem Fach-Agenten als Ziel
// (HandoverInlinePattern): „HANDOVER: Checkliste“ kann dort eine Überschrift sein.
export const HANDOVER_LINE = /^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$/;
const HANDOVER_LAST = new RegExp(HANDOVER_LINE.source, 'i');
// Muster wörtlich aus MoreThanOneSentencePattern.
export const MORE_THAN_ONE_SENTENCE = /[.!?][\x22\u201C\u201D\u00BB)]*\s+[^a-zäöüß\s]/;

// text = Antwort ohne Marken-Zeilen. Nach dem direkten Senden übernimmt niemand eine Abgabe: Bei einer echten (HANDOVER groß oder bekanntes
// Ziel) nennt notice den festen Text, der das sagt, wie New-TelegramRelayChain mit -OpenTJs. Ein einzelner Satz fällt dann weg, denn er
// behauptete die Übergabe; rest = alles, was mehr als ein Satz oder eine Frage ist und eine Teilantwort sein kann.
export function chatText(output: string, specialists: readonly string[]): { text: string; notice: 'core.orch.handover_open' | 'core.orch.handover_part' | null; rest: string } {
  const inline = new RegExp(`^\\s*[*_\\x60]*HANDOVER[\\s:][*_\\x60\\s:]*(?i:(?:agent\\.)?(?:${specialists.join('|') || '(?!)'}))[*_\\x60.!:]*\\s*$`);
  const lines = output.split('\n').filter((l) => !MARKER_LINES.some((re) => re.test(l)));
  const last = lines.findLastIndex((l) => l.trim() !== '');
  const kept = lines.filter((l, i) => !(inline.test(l) || (i === last && HANDOVER_LAST.test(l))));
  const text = kept.join('\n').trim();
  const end = lines[last] ?? '';
  const real = lines.some((l) => inline.test(l)) || (HANDOVER_LAST.test(end) && (end.includes('HANDOVER') || new RegExp(inline.source, 'i').test(end)));
  // Eine zweifelhafte Abgabe ohne jeden Text: besser der feste Text als Schweigen.
  if (!real) return { text, notice: kept.length < lines.length && !text ? 'core.orch.handover_open' : null, rest: '' };
  const clean = kept.filter((l) => !HANDOVER_LINE.test(l)).join('\n').trim();
  const rest = clean.includes('\n') || /[?？]\s*$/.test(clean) || MORE_THAN_ONE_SENTENCE.test(clean) ? clean : '';
  return { text, notice: rest ? 'core.orch.handover_part' : 'core.orch.handover_open', rest };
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
