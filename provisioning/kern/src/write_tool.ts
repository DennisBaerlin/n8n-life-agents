// Werkzeuge ausführen: lesen, schreiben ohne Karte, schreiben mit Karte bis zum Parken, und nach dem Ja der Schreibvorgang selbst.
// Vorbild: New-FnWriteGate und agent.tool_human_approval.
import { setTimeout as sleep } from 'node:timers/promises';
import { firstStep } from './gate.ts';
import { codeOf } from './log.ts';
import { cancelledResult, ownerOnlyResult, repeatBlockedResult } from './tool_messages.ts';
import { KernError } from './types.ts';
import type { ActionToolDef, AfterContext, CardLine, CardSummary, CardValue, Db, Json, JsonObject, LoadedTool, Log, PendingWrite, Registry, ToolOutcome, ToolRefusal, WriteCall, WriteToolDef } from './types.ts';

export interface ToolRunnerDeps { registry: Registry; db: Db; log: Log; alert(where: string, err: unknown, runId?: string): Promise<void>;
  // Pausen vor den Versuchen, einen unklaren Schreibvorgang zu klären; nur Tests setzen sie.
  settlePausesMs?: readonly number[] }

export interface ToolRunner {
  runTool(tool: LoadedTool, input: JsonObject, ctx: AfterContext, toolUseId: string): Promise<ToolOutcome>;
  commit(p: PendingWrite, ctx: AfterContext): Promise<Json>;
  cancelled(p: PendingWrite, outcome: string, note: string | undefined, ctx: AfterContext): Promise<JsonObject>;
  write(w: { runId: string; ref: string; name: string; call: WriteCall; params: JsonObject }): Promise<JsonObject>;
}

const SETTLE_PAUSES_MS = [1_000, 5_000, 15_000];
const SETTLE_LOCK_MS = 5_000;
const REJECTED = 'The database rejected this entry.';

type AnyWrite = WriteToolDef<any, any>;
type AnyAction = ActionToolDef<any, any>;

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

const isRefusal = (r: JsonObject | ToolRefusal): r is ToolRefusal => r?.ok === false;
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
  // scheitert danach. Hat die Datenbank selbst abgelehnt, ist sie erreichbar und die erste Pause entfällt.
  async function settle(runId: string, ref: string, cause: KernError | null): Promise<{ finished: boolean; content: JsonObject | null }> {
    const answered = cause?.kind === 'db' && /^db_(?!08|57)[0-9a-z]{5}$/.test(cause.code);
    for (const [i, pause] of pauses.entries()) {
      if (i > 0 || !answered) await sleep(pause);
      try {
        return await db.tx('host', async (q) => {
          await q.many("SELECT set_config('lock_timeout', $1, true)", [`${SETTLE_LOCK_MS}ms`]);
          return q.fn<{ finished: boolean; content: JsonObject | null }>('agent.fn_run_settle_write', { run_id: runId, ref });
        });
      } catch (err) { log('db_error', { where: 'settle_write', run_id: runId, code: codeOf(err), attempt: i + 1 }); }
    }
    throw new KernError('run', 'write_unknown');
  }

  async function write(w: { runId: string; ref: string; name: string; call: WriteCall; params: JsonObject }): Promise<JsonObject> {
    const { runId, ref, name, call } = w;
    await db.as('host').fn('agent.fn_run_step', { run_id: runId, kind: 'write_started', ref, name });
    log('write_started', { run_id: runId, tool: name });
    const started = performance.now();
    const done = (r: JsonObject): JsonObject => {
      log('write_finished', { run_id: runId, tool: name, ok: r.ok !== false, ms: Math.round(performance.now() - started) });
      return r;
    };
    try {
      return done(await db.tx(call.role, async (q) => {
        const r = await q.fn(call.fn, w.params) ?? {};
        await q.fn('core.fn_run_write_finished', { run_id: runId, ref, ok: r.ok !== false, ms: Math.round(performance.now() - started), content: r });
        return r;
      }));
    } catch (err) {
      const settled = await settle(runId, ref, err instanceof KernError ? err : null);
      if (settled.finished) return done(settled.content ?? {});
      log('write_failed', { run_id: runId, tool: name, code: codeOf(err) });
      await deps.alert(name, err, runId).catch(() => {});
      return { ok: false, error: 'write_failed' };
    }
  }

  // Ab hier ist gespeichert: Ein Fehler beim Aufbereiten oder danach darf nicht wie ein gescheiterter Eintrag aussehen.
  async function finish(def: AnyWrite | AnyAction, name: string, params: JsonObject, r: JsonObject, ctx: AfterContext): Promise<JsonObject> {
    if (r.ok === false) return r.error === 'write_failed' ? r : { ok: false, reason: textOf(r.reason, r.error) || REJECTED };
    let value: JsonObject;
    // ok wie bei Build-Return: Das Modell unterscheidet daran Gespeichertes von einer Absage.
    try { value = { ok: true, ...def.result(r) }; } catch (err) {
      await report(name, err, ctx.runId);
      value = { ok: true };
    }
    try { await def.after?.(params, r, ctx); } catch (err) { await report(name, err, ctx.runId); }
    return value;
  }

  // Aufräumen nach jeder nicht bestätigten Karte: kein Schritt im Protokoll, ein Fehler ändert das Ergebnis nicht.
  async function release(def: AnyWrite, name: string, input: JsonObject, params: JsonObject, outcome: string, ctx: AfterContext): Promise<void> {
    try {
      const r = def.cancel?.release?.({ input, params, chatId: ctx.chatId, outcome });
      if (r) await db.as(r.call.role).fn(r.call.fn, r.params);
    } catch (err) { await report(name, err, ctx.runId); }
  }

  async function prepare(tool: LoadedTool, def: AnyWrite, input: JsonObject, ctx: AfterContext, toolUseId: string): Promise<ToolOutcome> {
    if (!tool.tier) throw new KernError('definition', 'approval_tier_missing');
    const own: JsonObject | ToolRefusal = await def.params(input, ctx);
    if (isRefusal(own)) return { kind: 'result', value: { ...own } };

    // Der Probelauf rollt immer zurück. fn als Parameter: PostgreSQL löst den Namen auf, nie Text im SQL.
    const row = await db.as(def.write.role).one<{ r: JsonObject }>('SELECT core.fn_dry_run($1::regprocedure, $2::jsonb) AS r', [`${def.write.fn}(jsonb)`, JSON.stringify(own)]);
    const preview = row?.r ?? {};
    if (preview.ok !== true) {
      return { kind: 'result', value: { ok: false, card_sent: false, error: textOf(preview.reason, preview.error) || REJECTED, code: preview.code || '', candidates: preview.candidates || [] } };
    }
    // Werte, die die fn selbst gesetzt hat (Datum von heute), gehören zum Ja: Karte und Schreibvorgang lesen dieses eine Objekt.
    const params: JsonObject = { ...own, ...(preview.effective as JsonObject | null | undefined) };
    const summary = withoutEmptyLines(def.card(params, preview));

    let blocked = false;
    try { blocked = await db.as('host').fn<boolean>('agent.fn_get_hitl_repeat_blocked', { chat_id: ctx.chatId, summary: summary as unknown as JsonObject }) === true; }
    catch (err) { log('db_error', { where: 'repeat_blocked', run_id: ctx.runId, code: codeOf(err) }); }
    if (blocked) {
      await release(def, tool.key, input, params, 'repeat_blocked', ctx);
      return { kind: 'result', value: repeatBlockedResult({ action: def.action }) };
    }
    const step = firstStep(tool.tier, ctx.sender);
    if (step.do !== 'card') {
      await release(def, tool.key, input, params, 'owner_only', ctx);
      return { kind: 'result', value: ownerOnlyResult({ action: def.action }) };
    }
    const { seq } = await db.as('host').fn<{ seq: number }>('agent.fn_run_step', { run_id: ctx.runId, kind: 'card', ref: toolUseId, name: tool.key });
    return { kind: 'park', frames: [], request: { kind: 'write', tool: tool.key, tool_use_id: toolUseId, input, params, summary, tier: tool.tier, stage: step.stage, gate_id: `kern-${ctx.runId}-${seq}` } };
  }

  function definition(key: PendingWrite['tool']): AnyWrite | null {
    const def = registry.tools.get(key)?.def;
    return def?.kind === 'write' ? def : null;
  }

  return {
    write,
    async runTool(tool, input, ctx, toolUseId) {
      const { def } = tool;
      try {
        if (def.kind === 'read') return { kind: 'result', value: await def.run(input, ctx) };
        if (def.kind === 'write') return await prepare(tool, def, input, ctx, toolUseId);
        const params: JsonObject | ToolRefusal = await def.params(input, ctx);
        if (isRefusal(params)) return { kind: 'result', value: { ...params } };
        const r = await write({ runId: ctx.runId, ref: toolUseId, name: tool.key, call: def.write, params });
        return { kind: 'result', value: await finish(def, tool.key, params, r, ctx) };
      } catch (err) {
        // Eine fremde Seite, die nicht antwortet, ist kein Fall für den Owner; write_unknown meldet der Runner.
        const silent = err instanceof KernError && (err.kind === 'http' || err.kind === 'run');
        if (!silent && !ctx.signal.aborted) await deps.alert(tool.key, err, ctx.runId).catch(() => {});
        throw err;
      }
    },
    async commit(p, ctx) {
      const def = definition(p.tool);
      if (!def) throw new KernError('definition', 'tool_not_loaded');
      const r = await write({ runId: ctx.runId, ref: p.tool_use_id, name: p.tool, call: def.write, params: p.params });
      return finish(def, p.tool, p.params, r, ctx);
    },
    async cancelled(p, outcome, note, ctx) {
      const def = definition(p.tool);
      const common = { outcome, summary: p.summary, input: p.input, note };
      // Das Werkzeug ist seit der Karte weggefallen (Update): Der Ausgang stimmt trotzdem.
      if (!def) return cancelledResult({ ...common, action: 'this action' });
      await release(def, p.tool, p.input, p.params, outcome, ctx);
      let handoff = false;
      try { handoff = def.cancel?.handoff?.(p.input) === true; } catch (err) { await report(p.tool, err, ctx.runId); }
      return cancelledResult({ ...common, action: def.action, handoff, handoffMore: def.cancel?.handoffMore, adjustAsks: def.cancel?.adjustAsks });
    },
  };
}
