// Werkzeuge ausführen: lesen, schreiben oder senden ohne Karte, beides mit Karte bis zum Parken, und nach dem Ja der Vorgang selbst.
// Vorbild: New-FnWriteGate und agent.tool_human_approval.
import { setTimeout as sleep } from 'node:timers/promises';
import { firstStep } from './gate.ts';
import { codeOf } from './log.ts';
import { stepContent } from './runlog.ts';
import { cancelledResult, ownerOnlyResult, repeatBlockedResult, unchangedResult } from './tool_messages.ts';
import { KernError } from './types.ts';
import type { ActionToolDef, AfterContext, ApprovalTier, CallContext, CardLine, CardSummary, CardValue, Db, FnName, Instead, Json, JsonObject, LoadedTool, Log, OwnWrite, PackageName, PendingWrite, Registry, SendToolDef, ToolKey, ToolOutcome, ToolRefusal, WithCard, WriteCall, WriteToolDef } from './types.ts';

export interface ToolRunnerDeps { registry: Registry; db: Db; log: Log; alert(where: string, err: unknown, runId?: string): Promise<void>;
  // Zugangsdaten je Paket (secretsFor in secrets.ts).
  secrets(pkg: PackageName): (name: string) => string | undefined;
  // Pausen vor den Versuchen, einen unklaren Vorgang zu klären; nur Tests setzen sie.
  settlePausesMs?: readonly number[] }

export interface ToolRunner {
  runTool(tool: LoadedTool, input: JsonObject, ctx: CallContext, toolUseId: string): Promise<ToolOutcome>;
  commit(p: PendingWrite, ctx: CallContext): Promise<Json>;
  cancelled(p: PendingWrite, outcome: string, note: string | undefined, ctx: CallContext): Promise<JsonObject>;
  // Nach commit (outcome approved) und cancelled: die zweite Karte desselben Aufrufs oder, ohne eine, result unverändert.
  follow(p: PendingWrite, outcome: string, result: Json, ctx: CallContext): Promise<ToolOutcome>;
  // quiet: Ein technischer Fehler wirft write_failed und alarmiert nicht; den einen Alarm gibt dann der Aufrufer.
  write(w: WriteOrder): Promise<JsonObject>;
}
interface WriteOrder { runId: string; ref: string; name: string; call: WriteCall; params: JsonObject; quiet?: true; confidential?: boolean }

const SETTLE_PAUSES_MS = [1_000, 5_000, 15_000];
const SETTLE_LOCK_MS = 5_000;
const REJECTED = 'The database rejected this entry.';

// finish erkennt den technischen Fehler an diesem Objekt: Auch eine fn könnte denselben Text als Absage liefern.
const WRITE_FAILED: JsonObject = Object.freeze({ ok: false, error: 'write_failed' });

type AnyWrite = WriteToolDef<any, any, any>;
type AnyAction = ActionToolDef<any, any>;
type AnySend = SendToolDef<any, any, any>;

const isEmpty = (v: CardValue): boolean => v === null || v === undefined || v === '' || (Array.isArray(v) && v.length === 0);
// Wie New-HitlLine -OmitEmpty: eine Vorlage ist leer, wenn ihr Schlüssel fehlt oder kein Platzhalter etwas trägt.
function isEmptyLine(l: CardLine): boolean {
  if (l.kind === 'removed' || l.kind === 'heading') return false;
  const params = l.kind === 'tpl' ? Object.values(l.params ?? {}) : [];
  return isEmpty(l.value) || (params.length > 0 && params.every(isEmpty));
}
function withoutEmptyLines(s: CardSummary): CardSummary {
  const lines = (s.lines ?? []).filter((l) => l && !(l.omit_empty && isEmptyLine(l))).map(({ omit_empty: _omit, ...line }) => line);
  return { ...s, lines };
}

type Prepared = JsonObject | ToolRefusal | WithCard<JsonObject, unknown>;
const isRefusal = (r: Prepared | Instead): r is ToolRefusal => (r as JsonObject)?.ok === false;
// Am run erkannt: kind darf auch ein Schreib-Wert heißen, und den liefert das Modell.
const isInstead = (r: Prepared | Instead): r is Instead => typeof (r as Partial<Instead>).run === 'function';
function splitCard(r: JsonObject | WithCard<JsonObject, unknown>): { params: JsonObject; extra: unknown; own: OwnWrite } {
  if (r.kind !== 'with_card') return { params: r as JsonObject, extra: undefined, own: {} };
  const { params, card, fn, action } = r as WithCard<JsonObject, unknown>;
  return { params, extra: card, own: { ...(fn ? { fn } : {}), ...(action ? { action } : {}) } };
}
// Die Karte nennt nur Funktionen, die der Lader kennt. Auch nach dem Ja geprüft: Seit der Karte kann ein Update gelaufen sein.
function writeOf(def: AnyWrite, { fn }: OwnWrite): WriteCall {
  if (!fn || fn === def.write.fn) return def.write;
  if (!def.alsoWrites?.includes(fn)) throw new KernError('definition', 'write_fn_not_declared');
  return { fn, role: def.write.role };
}
const secondRef = (toolUseId: string): string => `${toolUseId}:r2`;
// Die Datenbank selbst hat abgelehnt; sie ist also erreichbar.
const answered = (err: unknown): boolean => err instanceof KernError && err.kind === 'db' && /^db_(?!08|57)[0-9a-z]{5}$/.test(err.code);
const textOf = (...values: (Json | undefined)[]): string => String(values.find((v) => typeof v === 'string' && v !== '') ?? '');

export function makeToolRunner(deps: ToolRunnerDeps): ToolRunner {
  const { registry, db, log } = deps;
  const pauses = deps.settlePausesMs ?? SETTLE_PAUSES_MS;

  async function report(where: string, err: unknown, runId: string): Promise<void> {
    log('tool_error', { run_id: runId, tool: where, code: codeOf(err) });
    // Ein Alarm darf nie das Ergebnis eines Schreibvorgangs verändern.
    await deps.alert(where, err, runId).catch(() => {});
  }

  // Klärt nach einem Fehler, ob gespeichert ist. Erst fn_run_settle_write macht ein Nein endgültig: Eine liegen gebliebene Transaktion
  // scheitert danach. Hat die Datenbank selbst abgelehnt, entfällt die erste Pause.
  async function settle(runId: string, ref: string, cause: unknown): Promise<boolean> {
    for (const [i, pause] of pauses.entries()) {
      if (i > 0 || !answered(cause)) await sleep(pause);
      try {
        return await db.tx('host', async (q) => {
          await q.many("SELECT set_config('lock_timeout', $1, true)", [`${SETTLE_LOCK_MS}ms`]);
          return (await q.fn<{ finished: boolean }>('agent.fn_run_settle_write', { run_id: runId, ref })).finished;
        });
      } catch (err) { log('db_error', { where: 'settle_write', run_id: runId, code: codeOf(err), attempt: i + 1 }); }
    }
    throw new KernError('run', 'write_unknown');
  }

  // Zugleich die Sperre gegen einen zweiten Vorgang: Zum selben ref nimmt die Datenbank den Schritt nur einmal an.
  async function begin(runId: string, ref: string, name: string, content?: JsonObject): Promise<void> {
    await db.as('host').fn('agent.fn_run_step', { run_id: runId, kind: 'write_started', ref, name, ...(content ? { content } : {}) });
    log('write_started', { run_id: runId, tool: name });
  }

  async function write(w: WriteOrder): Promise<JsonObject> {
    const { runId, ref, name, call } = w;
    const quietly = (cause: unknown): KernError => new KernError('run', 'write_failed', { cause });
    try { await begin(runId, ref, name); } catch (err) { throw w.quiet ? quietly(err) : err; }
    const started = performance.now();
    const done = (r: JsonObject): JsonObject => {
      log('write_finished', { run_id: runId, tool: name, ok: r.ok !== false, ms: Math.round(performance.now() - started) });
      return r;
    };
    let r: JsonObject = {};
    try {
      await db.tx(call.role, async (q) => {
        r = await q.fn(call.fn, w.params) ?? {};
        await q.fn('core.fn_run_write_finished', { run_id: runId, ref, ok: r.ok !== false, ms: Math.round(performance.now() - started), content: stepContent(r, w.confidential) });
      });
      return done(r);
    } catch (err) {
      // Gespeichert heißt: Die Rückgabe war schon da, nur die Bestätigung ging verloren.
      if (await settle(runId, ref, err)) return done(r);
      log('write_failed', { run_id: runId, tool: name, code: codeOf(err) });
      if (w.quiet) throw quietly(err);
      await deps.alert(name, err, runId).catch(() => {});
      return WRITE_FAILED;
    }
  }

  // Zugangsdaten gehören zum Paket des Werkzeugs: Ein Agent darf Werkzeuge anderer Pakete rufen, ohne deren Schlüssel zu kennen.
  const owned = (ctx: CallContext, pkg: PackageName): CallContext => ({ ...ctx, secret: deps.secrets(pkg) });

  function writable(ctx: CallContext, tool: LoadedTool, ref: string): AfterContext {
    let writes = 0;
    return { ...owned(ctx, tool.package), async write(call, params) {
      if (call.role !== 'host' && call.role !== `${tool.package}_rw`) throw new KernError('definition', 'write_role_of_other_package');
      return write({ runId: ctx.runId, ref: `${ref}:a${++writes}`, name: tool.key, call, params, quiet: true, confidential: tool.def.confidential });
    } };
  }

  // Eigene Absage des Werkzeugs; ohne oder bei einem Fehler darin undefined.
  async function rejected(def: AnyWrite | AnyAction, name: string, r: JsonObject, params: JsonObject, runId: string): Promise<JsonObject | undefined> {
    try {
      const { ok: _ok, ...own } = def.rejected?.(r, params) ?? {};
      return def.rejected && own;
    } catch (err) {
      await report(name, err, runId);
      return undefined;
    }
  }

  // Ab hier ist gespeichert: Ein Fehler beim Aufbereiten oder danach darf nicht wie ein gescheiterter Eintrag aussehen.
  async function finish(def: AnyWrite | AnyAction, name: string, params: JsonObject, r: JsonObject, ctx: AfterContext): Promise<JsonObject> {
    if (r === WRITE_FAILED) return { ...r };
    if (r.ok === false) {
      return { ok: false, ...(await rejected(def, name, r, params, ctx.runId) ?? { reason: textOf(r.reason, r.error) || REJECTED }) };
    }
    let value: JsonObject;
    // ok wie bei Build-Return: Das Modell unterscheidet daran Gespeichertes von einer Absage.
    try { value = { ok: true, ...def.result(r, params) }; } catch (err) {
      await report(name, err, ctx.runId);
      value = { ok: true };
    }
    try {
      const more = await def.after?.(params, r, ctx);
      // Nur ergänzen: Was schon dasteht, auch ok, gewinnt.
      if (more) value = { ...value, ...more, ...value };
    } catch (err) { await report(name, err, ctx.runId); }
    return value;
  }

  // Hält den Ausgang eines Sendens fest; Rückgabe ist der Fehler, wenn das nicht ging. Wiederholen ist gefahrlos: Die Datenbank nimmt den
  // Schritt nur einmal an.
  async function record(runId: string, ref: string, ms: number, content: JsonObject): Promise<unknown> {
    let last: unknown;
    for (const pause of [0, ...pauses]) {
      if (pause) await sleep(pause);
      try {
        await db.as('host').fn('core.fn_run_write_finished', { run_id: runId, ref, ok: content.ok !== false, ms, content });
        return null;
      } catch (err) {
        // Der vorige Versuch war angekommen, nur seine Bestätigung nicht.
        if (last !== undefined && codeOf(err) === 'db_23505') return null;
        last = err;
        log('db_error', { where: 'send_finished', run_id: runId, code: codeOf(err) });
        if (answered(err)) break;
      }
    }
    return last;
  }

  // Senden nach dem Ja, höchstens einmal: Nach begin ist der ref verbraucht, auch wenn der Dienst mittendrin endet. Ins Protokoll kommt nur
  // die Quittung, nie der Inhalt.
  async function send(def: AnySend, name: ToolKey, runId: string, ref: string, params: JsonObject, ctx: AfterContext): Promise<JsonObject> {
    // send: Fehlt am Ende der Vermerk, ist vielleicht schon gesendet (agent.fn_run_saved).
    await begin(runId, ref, name, { send: true });
    const started = performance.now();
    const ms = (): number => Math.round(performance.now() - started);
    let receipt: JsonObject;
    try { receipt = { ok: true, ...(await def.send(params, ctx)) }; } catch (err) {
      const failed: JsonObject = { ok: false, error: 'send_failed' };
      log('write_failed', { run_id: runId, tool: name, code: codeOf(err) });
      await record(runId, ref, ms(), failed);
      await deps.alert(name, err, runId).catch(() => {});
      return failed;
    }
    log('write_finished', { run_id: runId, tool: name, ok: receipt.ok !== false, ms: ms() });
    // Gesendet ist gesendet: Fehlt nur der Vermerk, erfährt es der Owner, nicht das Modell.
    const lost = await record(runId, ref, ms(), receipt);
    if (lost) await report(name, lost, runId);
    return receipt;
  }

  // Aufräumen nach jeder nicht bestätigten Karte: kein Schritt im Protokoll, ein Fehler ändert das Ergebnis nicht.
  async function release(def: AnyWrite | AnySend, name: string, input: JsonObject, params: JsonObject, outcome: string, ctx: CallContext): Promise<void> {
    try {
      const r = def.cancel?.release?.({ input, params, chatId: ctx.chatId, outcome });
      if (r) await db.as(r.call.role).fn(r.call.fn, r.params);
    } catch (err) { await report(name, err, ctx.runId); }
  }

  async function isHandoff(def: AnyWrite | AnySend, name: string, input: JsonObject, runId: string): Promise<boolean> {
    try { return def.cancel?.handoff?.(input) === true; } catch (err) {
      await report(name, err, runId);
      return false;
    }
  }

  async function extraOf(def: AnyWrite | AnySend, name: string, o: { input: JsonObject; params: JsonObject; outcome: string }, runId: string): Promise<JsonObject | undefined> {
    try { return def.cancel?.extra?.(o); } catch (err) {
      await report(name, err, runId);
      return undefined;
    }
  }

  async function writeNow(tool: LoadedTool, def: AnyWrite | AnyAction, call: WriteCall, params: JsonObject, ctx: CallContext, ref: string): Promise<ToolOutcome> {
    const r = await write({ runId: ctx.runId, ref, name: tool.key, call, params, confidential: def.confidential });
    return { kind: 'result', value: await finish(def, tool.key, params, r, writable(ctx, tool, ref)) };
  }

  // again: der zweite Durchgang desselben Aufrufs, siehe follow.
  async function prepare(tool: LoadedTool, def: AnyWrite | AnySend, input: JsonObject, ctx: CallContext, toolUseId: string, again?: JsonObject): Promise<ToolOutcome> {
    const { tier } = tool;
    if (!tier) throw new KernError('definition', 'approval_tier_missing');
    const prepared: Prepared | Instead = await (def.kind === 'write' ? def.params(input, ctx, again) : def.params(input, ctx));
    if (isRefusal(prepared)) return { kind: 'result', value: { ...prepared } };
    if (isInstead(prepared)) return { kind: 'result', value: await prepared.run(ctx) };
    const { params: given, extra, own } = splitCard(prepared);
    const common = { tool, tier, input, own, ctx, toolUseId, second: !!again };
    if (def.kind === 'send') return ask({ ...common, def, params: given, card: def.card(given, extra) });

    // Der Probelauf rollt immer zurück. fn als Parameter: PostgreSQL löst den Namen auf, nie Text im SQL.
    const call = writeOf(def, own);
    const row = await db.as(call.role).one<{ r: JsonObject }>('SELECT core.fn_dry_run($1::regprocedure, $2::jsonb) AS r', [`${call.fn}(jsonb)`, JSON.stringify(given)]);
    const preview = row?.r ?? {};
    if (preview.ok !== true) {
      // Die Antwort der zweiten Runde ersetzt die der ersten: Was dort schon gespeichert ist, nennt nur die eigene Absage des Werkzeugs.
      const more = again ? await rejected(def, tool.key, preview, given, ctx.runId) : undefined;
      return { kind: 'result', value: { ok: false, card_sent: false, error: textOf(preview.reason, preview.error) || REJECTED, code: preview.code || '', candidates: preview.candidates || [], ...more } };
    }
    // Werte, die die fn selbst gesetzt hat (Datum von heute), gehören zum Ja: Karte und Schreibvorgang lesen dieses eine Objekt.
    const params: JsonObject = { ...given, ...(preview.effective as JsonObject | null | undefined) };
    const card = def.card(params, preview, extra);
    return card === null ? writeNow(tool, def, call, params, ctx, again ? secondRef(toolUseId) : toolUseId) : ask({ ...common, def, params, card });
  }

  async function ask(o: { tool: LoadedTool; tier: ApprovalTier; def: AnyWrite | AnySend; input: JsonObject; params: JsonObject; own: OwnWrite; card: CardSummary; ctx: CallContext; toolUseId: string; second: boolean }): Promise<ToolOutcome> {
    const { tool, tier, def, input, params, own, ctx, toolUseId, second } = o;
    const action = own.action ?? def.action;
    const summary = withoutEmptyLines(o.card);
    // Komfort: Scheitert eine der beiden Abfragen, kommt die Karte wie immer.
    const compare = async <T>(where: string, fn: FnName): Promise<T | null> => {
      try { return await db.as('host').fn<T>(fn, { chat_id: ctx.chatId, summary: summary as unknown as JsonObject }); } catch (err) {
        log('db_error', { where, run_id: ctx.runId, code: codeOf(err) });
        return null;
      }
    };
    const without = async (outcome: string, message: (extra?: JsonObject) => JsonObject): Promise<ToolOutcome> => {
      await release(def, tool.key, input, params, outcome, ctx);
      const value = message(await extraOf(def, tool.key, { input, params, outcome }, ctx.runId));
      return second ? { kind: 'result', value } : follow(tool, def, { input, params, outcome, result: value }, ctx, toolUseId);
    };
    if (await compare<boolean>('repeat_blocked', 'agent.fn_get_hitl_repeat_blocked') === true) {
      const handoff = await isHandoff(def, tool.key, input, ctx.runId);
      return without('repeat_blocked', (extra) => repeatBlockedResult({ action, handoff, adjustAsks: def.cancel?.adjustAsks, extra }));
    }
    const same = await compare<{ unchanged: boolean; hint: boolean }>('claim_unchanged', 'agent.fn_claim_hitl_unchanged');
    if (same?.unchanged === true) return without('unchanged', (extra) => unchangedResult({ action, input, adjustAskMore: def.cancel?.adjustAskMore, extra }));
    const step = firstStep(tier, ctx.sender);
    if (step.do !== 'card') return without('owner_only', (extra) => ownerOnlyResult({ action, extra }));
    const ref = second ? secondRef(toolUseId) : toolUseId;
    const { seq } = await db.as('host').fn<{ seq: number }>('agent.fn_run_step', { run_id: ctx.runId, kind: 'card', ref, name: tool.key });
    return { kind: 'park', frames: [], request: { kind: 'write', tool: tool.key, tool_use_id: toolUseId, ...(second ? { ref } : {}), ...own, input, params, summary, tier, stage: step.stage, gate_id: `kern-${ctx.runId}-${seq}`,
      ...(same?.hint === true ? { unchanged_hint: true as const } : {}) } };
  }

  // Der Ausgang der ersten Karte steht fest: Ein Fehler vor der zweiten ändert ihn nicht, das Modell erfährt nur, dass es nicht weiterging.
  async function follow(tool: LoadedTool, def: AnyWrite | AnySend, o: { input: JsonObject; params: JsonObject; outcome: string; result: JsonObject }, ctx: CallContext, toolUseId: string): Promise<ToolOutcome> {
    const { result } = o;
    let again: JsonObject | null | undefined;
    try { again = def.kind === 'write' ? def.next?.(o) : null; } catch (err) { await report(tool.key, err, ctx.runId); }
    if (!again) return { kind: 'result', value: result };
    try { return await prepare(tool, def, o.input, ctx, toolUseId, again); } catch (err) {
      if (ctx.signal.aborted || (err instanceof KernError && err.code === 'write_unknown')) throw err;
      await report(tool.key, err, ctx.runId);
      return { kind: 'result', value: { ...result, error: 'tool_failed' } };
    }
  }

  function pendingTool(key: ToolKey): { tool: LoadedTool; def: AnyWrite | AnySend } | null {
    const tool = registry.tools.get(key);
    return tool && (tool.def.kind === 'write' || tool.def.kind === 'send') ? { tool, def: tool.def } : null;
  }

  return {
    write,
    async runTool(tool, input, agentCtx, toolUseId) {
      const { def } = tool;
      const ctx = owned(agentCtx, tool.package);
      try {
        if (def.kind === 'read') return { kind: 'result', value: await def.run(input, ctx) };
        if (def.kind === 'write' || def.kind === 'send') return await prepare(tool, def, input, ctx, toolUseId);
        if (def.kind === 'send_now') return { kind: 'result', value: await def.run(input, writable(ctx, tool, toolUseId)) };
        const params: JsonObject | ToolRefusal = await def.params(input, ctx);
        if (isRefusal(params)) return { kind: 'result', value: { ...params } };
        return await writeNow(tool, def, def.write, params, ctx, toolUseId);
      } catch (err) {
        // Eine fremde Seite, die nicht antwortet, ist kein Fall für den Owner; write_unknown meldet der Runner. write_failed kommt hier nur
        // aus ctx.write eines send_now an, und das hat selbst nicht alarmiert.
        const silent = err instanceof KernError && (err.kind === 'http' || (err.kind === 'run' && err.code !== 'write_failed'));
        if (!silent && !ctx.signal.aborted) await deps.alert(tool.key, err, ctx.runId).catch(() => {});
        throw err;
      }
    },
    async commit(p, ctx) {
      const found = pendingTool(p.tool);
      if (!found) throw new KernError('definition', 'tool_not_loaded');
      const { tool, def } = found;
      const ref = p.ref ?? p.tool_use_id;
      const own = writable(ctx, tool, ref);
      if (def.kind === 'send') return send(def, p.tool, ctx.runId, ref, p.params, own);
      const r = await write({ runId: ctx.runId, ref, name: p.tool, call: writeOf(def, p), params: p.params, confidential: def.confidential });
      return finish(def, p.tool, p.params, r, own);
    },
    async cancelled(p, outcome, note, ctx) {
      const def = pendingTool(p.tool)?.def;
      const common = { outcome, summary: p.summary, input: p.input, note };
      // Das Werkzeug ist seit der Karte weggefallen (Update): Der Ausgang stimmt trotzdem.
      if (!def) return cancelledResult({ ...common, action: 'this action' });
      await release(def, p.tool, p.input, p.params, outcome, ctx);
      const { handoffMore, adjustAsks, adjustAskMore } = def.cancel ?? {};
      return cancelledResult({ ...common, action: p.action ?? def.action, handoff: await isHandoff(def, p.tool, p.input, ctx.runId), handoffMore, adjustAsks, adjustAskMore,
        extra: await extraOf(def, p.tool, { input: p.input, params: p.params, outcome }, ctx.runId) });
    },
    async follow(p, outcome, result, ctx) {
      const found = pendingTool(p.tool);
      const none = !found || !!p.ref || outcome === 'card_failed' || (outcome === 'approved' && (result as JsonObject).ok !== true);
      return none ? { kind: 'result', value: result }
        : follow(found.tool, found.def, { input: p.input, params: p.params, outcome, result: result as JsonObject }, owned(ctx, found.tool.package), p.tool_use_id);
    },
  };
}
