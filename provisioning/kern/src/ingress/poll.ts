// Holt Updates von Telegram ab. Der nächste Abruf bestätigt die vorigen: Er kommt erst, wenn jedes davon abgelegt, verworfen oder gemeldet ist.
import type { Alert } from '../error_notify.ts';
import { codeOf } from '../log.ts';
import { storable } from '../loop.ts';
import { KernError } from '../types.ts';
import type { Db, Json, JsonObject, Log } from '../types.ts';
import { dbAway, retryPause, waitFor } from './queue.ts';
import type { Wait } from './queue.ts';
import type { PollStatus, Queue, TgUpdate, UpdateSource } from './types.ts';
import { intakeOf } from './update.ts';

const WEBHOOK_MS = 60_000;
const CONFLICTS = 3;
const CONFLICT_MS = 5_000;
const BLOCKED_MS = 30_000;
const SILENT_MS = 5 * 60_000;
const STORE_TRIES = 5;

const BAD_DATA = /^db_(22|23|p0)...$/;

// wait, now: nur Tests.
export interface PollerDeps { source: UpdateSource; db: Db; log: Log; alert: Alert; queue: Queue; ack(id: string): Promise<unknown>; wait?: Wait; now?: () => number }

export function makePoller(d: PollerDeps): { start(): Promise<void>; stop(): Promise<void>; status(): PollStatus } {
  const wait = d.wait ?? waitFor;
  const now = d.now ?? Date.now;
  const stopping = new AbortController();
  const { signal } = stopping;
  const stopped = new Promise<never>((_resolve, reject) => { signal.addEventListener('abort', () => { reject(signal.reason as Error); }); });
  stopped.catch(() => {});
  const state: PollStatus = { on: false, last_ok_at: null, failures: 0, blocked: null };
  // Gescheiterte Ablagen je Update, bis ein Abruf ganz durch ist.
  const tries = new Map<number, number>();
  let loop: Promise<void> | null = null;

  function block(kind: 'webhook_set' | 'conflict'): void {
    if (state.blocked === kind) return;
    state.blocked = kind;
    d.log('ingress_poll', { blocked: kind });
    // Eigener Ort: Der Bot ist stumm, das wartet nicht bis zum Morgen (AT_ONCE in error_notify.ts).
    void d.alert('kern.ingress.blocked', new KernError('telegram', kind));
  }

  async function store(update: TgUpdate): Promise<void> {
    const intake = intakeOf(update);
    if (intake.kind === 'drop') {
      d.log('ingress_step', { update_id: update.update_id, step: intake.answerCallbackId ? 'ack_group' : 'filtered' });
      if (intake.answerCallbackId) void d.ack(intake.answerCallbackId).catch(() => {});
      return;
    }
    const { chat_id } = await d.db.as('host').fn<{ chat_id: string }>('agent.fn_record_update', { update: update as unknown as JsonObject });
    d.log('ingress_step', { update_id: update.update_id, step: 'recorded' });
    // Auch wenn es schon da lag: Vielleicht ging beim ersten Mal nur die Bestätigung der Datenbank verloren, dann weiß die Schlange nichts davon.
    if (intake.kind === 'callback') d.queue.tap(update.update_id); else d.queue.message(chat_id);
  }

  async function storeAll(updates: TgUpdate[]): Promise<void> {
    for (const raw of updates) {
      signal.throwIfAborted();
      const id = raw.update_id;
      const failed = tries.get(id) ?? 0;
      if (failed >= STORE_TRIES) continue;
      try { await store(storable(raw as unknown as Json) as unknown as TgUpdate); } catch (err) {
        const code = codeOf(err);
        if (dbAway(code)) throw err;
        tries.set(id, BAD_DATA.test(code) ? STORE_TRIES : failed + 1);
        if (tries.get(id)! < STORE_TRIES) throw err;
        // Es gilt als behandelt: Sonst käme dieses eine immer wieder und der Bot wäre stumm.
        d.log('ingress_error', { where: 'record', update_id: id, code });
        void d.alert('kern.ingress', err);
      }
    }
    tries.clear();
  }

  async function run(): Promise<void> {
    let offset: number | undefined;
    let pause = 0;
    let unchecked = true;
    let conflicts = 0;
    let failingSince: number | null = null;
    let told = false;
    while (!signal.aborted) {
      try {
        if (pause) await wait(pause, signal);
        pause = 0;
        if (unchecked) {
          // Die Adresse löscht nur der Umschalt-Schritt, nie der Kern: Ein anderer Empfänger ist vielleicht noch der richtige.
          if (await Promise.race([d.source.webhookUrl(), stopped])) {
            block('webhook_set');
            conflicts = 0;
            failingSince = null;
            pause = WEBHOOK_MS;
            continue;
          }
          if (state.blocked === 'webhook_set') state.blocked = null;
          unchecked = false;
        }
        const updates = await d.source.next(offset, signal);
        conflicts = 0;
        state.blocked = null;
        await storeAll(updates);
        // Leer: alles ist bestätigt. Ein alter offset verwürfe nach einer Woche Ruhe die nächste Nachricht, denn dann ist ihre Kennung zufällig.
        offset = updates.length ? Math.max(...updates.map((u) => u.update_id)) + 1 : undefined;
        state.failures = 0;
        state.last_ok_at = new Date(now()).toISOString();
        failingSince = null;
        told = false;
      } catch (err) {
        if (signal.aborted) return;
        const code = codeOf(err);
        state.failures++;
        d.log('ingress_poll', { code, failures: state.failures });
        if (code === 'tg_409') {
          unchecked = true;
          failingSince = null;
          if (++conflicts >= CONFLICTS) block('conflict');
          pause = conflicts >= CONFLICTS ? BLOCKED_MS : CONFLICT_MS;
          continue;
        }
        conflicts = 0;
        const after = err instanceof KernError ? err.retryAfterS : null;
        pause = after ? after * 1000 : retryPause(state.failures - 1);
        failingSince ??= now();
        if (!told && now() - failingSince >= SILENT_MS) { told = true; void d.alert('kern.ingress', err); }
      }
    }
  }

  return {
    // Kehrt sofort zurück; abgeholt wird nebenher.
    async start() { state.on = true; loop ??= run(); },
    async stop() { state.on = false; stopping.abort(new KernError('run', 'stopped')); await loop; },
    status: () => ({ ...state }),
  };
}
