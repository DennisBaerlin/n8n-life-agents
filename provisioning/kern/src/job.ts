// Ein Lauf ohne Gespräch: Zeitplan (scheduler.ts) oder Dienst hinter einem Knopf (services.ts). Zeitgrenze, Abbruch und Lauf-Protokoll.
import { codeOf } from './log.ts';
import { startRun } from './runlog.ts';
import type { RunLog } from './runlog.ts';
import { KernError } from './types.ts';
import type { CronContext, Db, Log, PackageName } from './types.ts';

export interface JobKey { key: string; package: PackageName }
export interface JobDeps { db: Db; log: Log; context(job: JobKey, runId: string, dueAt: Date, signal: AbortSignal): CronContext }
// runId: Kennung vom Aufrufer; hat schon ein Lauf unter ihr gerechnet, endet dieser mit run_exists.
export interface Job<T> extends JobKey { runId?: string; timeoutS: number; run(ctx: CronContext): Promise<T> }
export type JobEnd<T> = { runId?: string } & ({ code: null; result: T } | { code: string; failure: unknown });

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

// Wirft nie. Endet ein Lauf durch Stopp oder mit unklarem Schreibvorgang, bleibt er in der Datenbank 'running'; agent.fn_run_recover
// stellt dann fest, was gespeichert ist.
export async function runJob<T>(deps: JobDeps, job: Job<T>, dueAt: Date, abort: AbortController): Promise<JobEnd<T>> {
  let run: RunLog | null = null;
  let writing: Promise<unknown> = Promise.resolve();
  let unclear: unknown = null;
  let limit: NodeJS.Timeout | undefined;
  let end: { result: T } | { failure: unknown };
  try {
    limit = setTimeout(() => abort.abort(new KernError('run', 'run_timeout')), job.timeoutS * 1000);
    const begun = await startRun(deps.db, { kind: 'cron', name: job.key, run_id: job.runId });
    if (!('log' in begun)) throw new KernError('run', begun.error);
    if (begun.existing && !begun.fresh) throw new KernError('run', 'run_exists');
    run = begun.log;
    // Stopp oder Zeitgrenze, während der Lauf angelegt wurde: Er beginnt gar nicht erst.
    abort.signal.throwIfAborted();
    const base = deps.context(job, run.runId, dueAt, abort.signal);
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
    const result = await Promise.race([job.run(ctx), stop]);
    await writing;
    if (!unclear) await run.finish('done', { output: JSON.stringify(result) });
    end = { result };
  } catch (err) {
    end = { failure: err };
  } finally {
    clearTimeout(limit);
  }
  // Ein begonnener Schreibvorgang wird immer zu Ende gewartet: Ein vorher beendeter Lauf nähme ihn zurück.
  await writing;
  if (unclear) end = { failure: unclear };
  const runId = run?.runId;
  if ('result' in end) return { runId, code: null, result: end.result };
  const code = codeOf(end.failure);
  if (code !== 'stopped' && code !== 'write_unknown') {
    try { await run?.finish('failed', { code }); } catch (err) { deps.log('run_failed', { run_id: runId, where: job.key, code: codeOf(err) }); }
  }
  return { runId, code, failure: end.failure };
}
