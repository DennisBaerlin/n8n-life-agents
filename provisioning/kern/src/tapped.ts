// Ein Knopf startet einen Dienst: prüfen, laufen lassen, Ergebnis in den Chat. Nimmt n8n den Tipp an, holt core.sub_run_tapped nur das
// Ergebnis (POST /services) und sendet selbst.
import { sendDuePrompt } from './ingress/due_prompt.ts';
import type { PromptDeps } from './ingress/due_prompt.ts';
import { runJob } from './job.ts';
import type { JobDeps } from './job.ts';
import { sendReady } from './ready.ts';
import type { Services } from './services.ts';
import { KernError } from './types.ts';
import type { JsonObject, ReadyMessage, Registry, ToolKey } from './types.ts';

// run eines Knopf-Handlers. tap = Schlüssel des Knopfs: Bis zum Ergebnis zählt ein zweiter Tipp darauf nicht.
export type TappedRun = { service: string; args?: JsonObject; tap?: string };
export type RunTapped = (chatId: string, run: TappedRun, signal: AbortSignal) => Promise<void>;
// Je run_id rechnet der Dienst einmal; wer noch einmal fragt, bekommt dasselbe Ergebnis. Wirft nur beim Anhalten.
export type RunService = (p: { run_id: string; service: string; args: JsonObject; chat_id: string }, signal: AbortSignal) => Promise<JsonObject>;
export interface TappedDeps extends PromptDeps, JobDeps {
  db: PromptDeps['db'] & JobDeps['db']; registry: Pick<Registry, 'services'>; services: Services;
  alert(where: string, err: unknown, runId?: string): Promise<void>;
}

export function makeTapped(d: TappedDeps): { runTapped: RunTapped; runService: RunService } {
  async function resultOf(chatId: string, { service, args = {} }: TappedRun, signal: AbortSignal, runId?: string): Promise<JsonObject> {
    const found = d.registry.services.get(service as ToolKey);
    if (!found) {
      await d.alert(service, new KernError('definition', 'service_unknown'));
      return { ok: false };
    }
    const may = await d.services.allow(found.key, 'core', chatId);
    if (!may.ok) return may;
    const abort = new AbortController();
    const stop = (): void => abort.abort(signal.reason);
    signal.addEventListener('abort', stop, { once: true });
    try {
      signal.throwIfAborted();
      // agent.runs kennt Läufe ohne Gespräch nur als <Paket>.<Name>.
      const end = await runJob(d, { key: `${found.package}.${found.name}`, package: found.package, runId, timeoutS: found.def.timeoutS, run: (ctx) => found.def.run(ctx, { chatId, args }) }, new Date(), abort);
      if (end.code === null) return end.result;
      if (end.code === 'run_exists') return await savedResult(runId!);
      // Beim Anhalten fragt n8n noch einmal; ein Tipp am eigenen Eingang bleibt offen, und der nächste Start wiederholt ihn.
      if (end.code === 'stopped') throw end.failure;
      await d.alert(found.key, end.failure, end.runId);
      return { ok: false };
    } finally { signal.removeEventListener('abort', stop); }
  }

  async function savedResult(run_id: string): Promise<JsonObject> {
    const { run } = await d.db.as('host').fn<{ run: { state: string; output: string } }>('agent.fn_run_get', { run_id });
    return run.state === 'done' ? JSON.parse(run.output) as JsonObject : { ok: false };
  }

  const going = new Map<string, Promise<JsonObject>>();
  const runService: RunService = ({ run_id, service, args, chat_id }, signal) => {
    const joined = going.get(run_id);
    if (joined) return joined;
    const result = resultOf(chat_id, { service, args }, signal, run_id).finally(() => { going.delete(run_id); });
    going.set(run_id, result);
    return result;
  };

  const runTapped: RunTapped = async (chatId, run, signal) => {
    const result = await resultOf(chatId, run, signal);
    const r = await d.db.as('host').fn<{ question: boolean; messages?: ReadyMessage[] }>('core.fn_tap_result', { chat_id: chatId, tap: run.tap ?? '', result });
    if (r.question) await sendDuePrompt(chatId, { replied: false, runStartedAt: '', sendNext: 'true', agent: '' }, d);
    else for (const m of r.messages ?? []) await sendReady(chatId, m, d);
  };
  return { runTapped, runService };
}
