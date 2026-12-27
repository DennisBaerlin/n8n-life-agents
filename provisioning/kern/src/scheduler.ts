// Zeitplaner. Alle 15 Sekunden: fällige Termine beanspruchen und starten, wartende Läufe nachsehen, einmal am Tag Inhalte leeren.
// Ob ein Termin noch gilt und ob ihn schon jemand hat, entscheidet core.fn_schedule_claim; hier wird nur gerechnet, wann er war.
import { nextAfter, parseCron, wallClock } from './cron_expr.ts';
import type { CronSpec } from './cron_expr.ts';
import { codeOf } from './log.ts';
import { startRun } from './runlog.ts';
import type { RunLog } from './runlog.ts';
import { KernError } from './types.ts';
import type { CronContext, Db, LoadedCron, Log, Registry } from './types.ts';

export interface SchedulerDeps {
  registry: Registry; db: Db; log: Log; enabled: '*' | readonly string[];
  context(cron: LoadedCron, runId: string, dueAt: Date, signal: AbortSignal): CronContext;
  sweep(): Promise<number>;
  alert(where: string, err: unknown, runId?: string): Promise<void>;
  timeZone: string;
}

const TICK_MS = 15_000;
// Nur die Weite des Rückblicks. Wie lange ein Termin gilt, steht in runtime.schedule_valid_s und wird in der Datenbank geprüft.
const LOOK_BACK_MS = 10 * 60_000;
const PRUNE_HOUR = 3;
const HOUR = 3_600_000;

type Claim = { claimed: true } | { claimed: false; reason: string };

export function isEnabled(enabled: '*' | readonly string[], key: string): boolean {
  return enabled === '*' || enabled.includes(key);
}

// Nach dem Abbruch geht nichts mehr hinaus: Der Lauf gilt als gescheitert, eine späte Nachricht widerspräche dem Alarm. Auch nicht an die
// Datenbank: Ein Merker, den ein Zeitplan mit SELECT setzt, gälte sonst als erledigt, ohne dass die Nachricht dazu kam.
export function untilAborted<T extends object>(target: T, signal: AbortSignal): T {
  return new Proxy(target, {
    get(obj, key) {
      const value: unknown = Reflect.get(obj, key);
      return typeof value === 'function' ? (...args: unknown[]) => (signal.aborted ? Promise.reject(signal.reason) : Reflect.apply(value, obj, args)) : value;
    },
  });
}

export function makeScheduler(deps: SchedulerDeps) {
  const { db, log, alert, timeZone } = deps;
  const crons = [...deps.registry.crons.values()].filter((c) => isEnabled(deps.enabled, c.key));
  const seen = new Map<string, number>();
  const specs = new Map<string, { expr: string; spec: CronSpec | null }>();
  const running = new Map<string, { done: Promise<void>; abort: AbortController }>();
  let timer: NodeJS.Timeout | null = null;
  let looking: Promise<Promise<void>[]> | null = null;
  let sweeping: Promise<void> | null = null;
  let stopped = false;
  let prunedOn = '';
  let lastTick: Date | null = null;

  // Jüngster Termin bis now, der noch nicht angesehen wurde. Mehrere verpasste Termine werden zu einem: nachgeholt wird nichts.
  function latestDue(cron: LoadedCron, expr: string, now: number): number | null {
    let known = specs.get(cron.key);
    if (known?.expr !== expr) {
      // Erst merken, dann prüfen: Ein falscher Ausdruck meldet sich einmal, nicht alle 15 Sekunden.
      specs.set(cron.key, { expr, spec: null });
      const spec = parseCron(expr);
      nextAfter(spec, timeZone, new Date(now));
      specs.set(cron.key, known = { expr, spec });
    }
    if (!known.spec) return null;
    let due: number | null = null;
    let from = Math.max(now - LOOK_BACK_MS, seen.get(cron.key) ?? 0);
    for (;;) {
      const next = nextAfter(known.spec, timeZone, new Date(from)).getTime();
      if (next > now) return due;
      due = from = next;
    }
  }

  async function gateOpen(cron: LoadedCron): Promise<boolean> {
    const row = await db.as('host').one<{ on: boolean | null }>(
      `SELECT core.fn_package_active($1) AND ($2::text IS NULL OR core.fn_config_get($1, 'cron_enable', $2) = 'true') AS on`, [cron.package, cron.def.enableKey]);
    return row?.on === true;
  }

  const finish = (cron: LoadedCron, due: Date, ok: boolean, code?: string) =>
    db.as('host').fn('core.fn_schedule_finish', { key: cron.key, due_at: due.toISOString(), ok, error_code: code });

  // Beansprucht einen fälligen Termin. Rückgabe: der gestartete Lauf oder null; eingepackt, denn ein nacktes Promise wartete await mit ab.
  async function look(cron: LoadedCron, now: number): Promise<{ done: Promise<void> } | null> {
    const row = await db.as('host').one<{ expr: string }>(`SELECT core.fn_config_require($1, 'schedule', $2) AS expr`, [cron.package, cron.def.scheduleKey]);
    const at = latestDue(cron, row?.expr ?? '', now);
    // Läuft der vorige noch, bleibt der Termin offen, bis er fertig ist oder der Termin zu alt wird.
    if (at === null || running.has(cron.key)) return null;
    const due = new Date(at);
    const claim = await db.as('host').fn<Claim>('core.fn_schedule_claim', { key: cron.key, due_at: due.toISOString() });
    // Geht die Uhr der Datenbank nach, ist der Termin für sie noch nicht da: beim nächsten Mal wieder fragen.
    if (claim.claimed || claim.reason !== 'future') seen.set(cron.key, at);
    if (!claim.claimed) {
      if (claim.reason !== 'already') log('schedule_skipped', { key: cron.key, due_at: due.toISOString(), reason: claim.reason });
      return null;
    }
    let open: boolean;
    try { open = await gateOpen(cron); } catch (err) {
      await finish(cron, due, false, codeOf(err)).catch(() => {});
      throw err;
    }
    if (!open) {
      log('schedule_skipped', { key: cron.key, due_at: due.toISOString(), reason: 'switched_off' });
      await finish(cron, due, true);
      return null;
    }
    if (stopped) return null;
    const abort = new AbortController();
    const done = execute(cron, due, abort).finally(() => running.delete(cron.key));
    running.set(cron.key, { done, abort });
    return { done };
  }

  // Wirft nie. Endet ein Lauf durch Stopp oder mit unklarem Schreibvorgang, bleibt er in der Datenbank 'running'; agent.fn_run_recover
  // stellt dann fest, was gespeichert ist.
  async function execute(cron: LoadedCron, due: Date, abort: AbortController): Promise<void> {
    const started = performance.now();
    let run: RunLog | null = null;
    let failure: unknown = null;
    let writing: Promise<unknown> = Promise.resolve();
    let unclear: unknown = null;
    let limit: NodeJS.Timeout | undefined;
    try {
      limit = setTimeout(() => abort.abort(new KernError('run', 'run_timeout')), cron.def.timeoutS * 1000);
      const begun = await startRun(db, { kind: 'cron', name: cron.key });
      if (!('log' in begun)) throw new KernError('run', begun.error);
      run = begun.log;
      // Stopp oder Zeitgrenze, während der Lauf angelegt wurde: Der Zeitplan beginnt gar nicht erst.
      abort.signal.throwIfAborted();
      const base = deps.context(cron, run.runId, due, abort.signal);
      const ctx: CronContext = {
        ...base, tg: untilAborted(base.tg, abort.signal), model: untilAborted(base.model, abort.signal),
        db: { as: (role) => untilAborted(base.db.as(role), abort.signal) },
        write(call, params) {
          if (abort.signal.aborted) return Promise.reject(abort.signal.reason);
          const write = base.write(call, params);
          writing = Promise.allSettled([writing, write.catch((err) => {
            if (err instanceof KernError && err.code === 'write_unknown') unclear = err;
          })]);
          return write;
        },
      };
      const stop = new Promise<never>((_, reject) => { abort.signal.addEventListener('abort', () => reject(abort.signal.reason), { once: true }); });
      const result = await Promise.race([cron.def.run(ctx), stop]);
      await writing;
      if (!unclear) await run.finish('done', { output: JSON.stringify(result) });
    } catch (err) {
      failure = err;
    } finally {
      clearTimeout(limit);
    }
    // Ein begonnener Schreibvorgang wird immer zu Ende gewartet: Ein vorher beendeter Lauf nähme ihn zurück.
    await writing;
    if (unclear) failure = unclear;
    const code = failure === null ? null : codeOf(failure);
    log(code === null ? 'schedule_run' : 'schedule_error', { key: cron.key, run_id: run?.runId, code, ms: Math.round(performance.now() - started) });
    if (code === 'stopped') return;
    try {
      if (code !== null && code !== 'write_unknown') await run?.finish('failed', { code });
      await finish(cron, due, code === null, code ?? undefined);
    } catch (err) {
      log('schedule_error', { key: cron.key, run_id: run?.runId, code: codeOf(err) });
      failure ??= err;
    }
    if (failure !== null) await alert(`cron ${cron.key}`, failure, run?.runId);
  }

  async function prune(now: number): Promise<void> {
    // Der Tag beginnt hier um 03:00, damit der erste Lauf danach zählt.
    const day = new Date(wallClock(now, timeZone) - PRUNE_HOUR * HOUR).toISOString().slice(0, 10);
    if (day === prunedOn) return;
    await db.as('host').fn('agent.fn_run_prune', {});
    await db.as('host').fn('agent.fn_prune_updates', {});
    prunedOn = day;
  }

  async function lookAtAll(now: number): Promise<Promise<void>[]> {
    lastTick = new Date();
    const started: Promise<void>[] = [];
    // Nacheinander: Es sind wenige kurze Abfragen, und ein Schwall belegte alle Verbindungen der Haupt-Rolle.
    for (const cron of crons) {
      if (stopped) return started;
      try {
        const run = await look(cron, now);
        if (run) started.push(run.done);
      } catch (err) {
        started.push(failed(`cron ${cron.key}`, err));
      }
    }
    // Ein Durchgang über die wartenden Läufe führt sie zu Ende und kann Minuten dauern.
    if (!stopped && !sweeping) {
      sweeping = deps.sweep().then(() => {}, (err) => failed('kern sweep', err)).finally(() => { sweeping = null; });
    }
    if (sweeping) started.push(sweeping);
    if (!stopped) await prune(now).catch((err) => { started.push(failed('kern prune', err)); });
    return started;
  }

  function failed(where: string, err: unknown): Promise<void> {
    log('schedule_error', { key: where, code: codeOf(err) });
    return alert(where, err);
  }

  // Nie zwei Durchgänge gleichzeitig: Ein zweiter Ruf bekommt den laufenden. Das Ergebnis wartet auch auf die gestarteten Läufe; der
  // nächste Durchgang tut das nicht, ein langer Zeitplan hält also keinen anderen auf.
  async function tick(at: Date = new Date()): Promise<void> {
    if (stopped) return;
    looking ??= lookAtAll(at.getTime()).finally(() => { looking = null; });
    await Promise.all(await looking);
  }

  return {
    start(): void {
      if (timer || stopped) return;
      timer = setInterval(() => { void tick(); }, TICK_MS);
      void tick();
    },
    tick,
    // Beginn des letzten Durchgangs nach der echten Uhr, nicht nach dem Zeitpunkt, den tick bekam.
    lastTickAt: (): Date | null => lastTick,
    // Wartet höchstens waitMs auf laufende Zeitpläne (ohne Angabe: bis sie fertig sind) und bricht sie dann ab.
    async stop(o: { waitMs?: number } = {}): Promise<void> {
      stopped = true;
      if (timer) clearInterval(timer);
      timer = null;
      await looking?.catch(() => {});
      const all = Promise.all([...running.values()].map((r) => r.done));
      if (o.waitMs !== undefined) {
        let limit: NodeJS.Timeout | undefined;
        await Promise.race([all, new Promise<void>((resolve) => { limit = setTimeout(resolve, o.waitMs); })]);
        clearTimeout(limit);
        for (const r of running.values()) r.abort.abort(new KernError('run', 'stopped'));
      }
      await all;
    },
  };
}
