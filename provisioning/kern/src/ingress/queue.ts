// Schlange des Eingangs: Nachrichten je Chat der Reihe nach, Tipps sofort. Was als Nächstes dran ist und was gebündelt wird, entscheidet agent.fn_claim_update.
import { setTimeout as sleep } from 'node:timers/promises';
import type { Alert } from '../error_notify.ts';
import { codeOf } from '../log.ts';
import { KernError } from '../types.ts';
import type { Db, JsonObject, Log, Queryable } from '../types.ts';
import type { Claimed, Queue, TgUpdate } from './types.ts';

const TAPS = 10;
const PAUSES_S = [1, 2, 5, 10, 30];
const ONCE_TRIES = 5;

// Kein Fehler der Anweisung: Die Verbindung fehlt oder PostgreSQL hält gerade an oder startet.
export const dbAway = (code: string): boolean => /^db_(unreachable|closed|08...|53...|57...)$/.test(code);
// Pause nach dem n-ten Fehlschlag in Folge, ab 0 gezählt.
export const retryPause = (n: number): number => PAUSES_S[Math.min(n, PAUSES_S.length - 1)]! * 1000;
export type Wait = (ms: number, signal?: AbortSignal) => Promise<unknown>;
export const waitFor: Wait = (ms, signal) => sleep(ms, undefined, { signal });

// Wiederholt ein Lesen, solange die Datenbank weg ist.
export type Read = <T>(work: () => Promise<T>) => Promise<T>;
// wait: nur Tests.
export interface QueueDeps {
  db: Db; log: Log; alert: Alert; wait?: Wait;
  // Rückgabe: Code fürs Update. freeSlot gibt den Platz frei, bevor der Tipp auf einen Lauf wartet.
  onMessage(c: Claimed): Promise<string | undefined>;
  onTap(c: Claimed, freeSlot: () => void): Promise<string | undefined>;
  onError(c: Claimed, err: unknown, read: Read): Promise<void>;
}
type Claim = { action: 'none' } | { action: 'wait'; wait_ms: number } | { action: 'process'; update_id: number; update: TgUpdate; attempts: number; result?: JsonObject | null };

export function makeQueue(d: QueueDeps): Queue {
  const host = d.db.as('host');
  const wait = d.wait ?? waitFor;
  // closing: nichts Neues mehr. ended: Frist um, auch der Abschluss wartet nicht mehr auf die Datenbank.
  const closing = new AbortController();
  const ended = new AbortController();
  const active = new Set<Promise<void>>();
  const chats = new Map<string, { again: boolean }>();
  const taps = new Set<number>();
  const waiting: (() => void)[] = [];
  let free = TAPS;

  // Wiederholt, bis es klappt; ein Alarm je Störung. Wirft nur nach dem Anhalten oder bei einem Fehler, den retry ablehnt.
  async function persist<T>(where: string, signal: AbortSignal, work: () => Promise<T>, retry: (code: string) => boolean = () => true): Promise<T> {
    for (let n = 0; ; n++) {
      try { return await work(); } catch (err) {
        d.log('ingress_error', { where, code: codeOf(err), attempts: n + 1 });
        signal.throwIfAborted();
        if (!retry(codeOf(err))) throw err;
        if (n === 0) void d.alert('kern.ingress', err);
        await wait(retryPause(n), signal);
      }
    }
  }
  // again: Vielleicht ging nur die Bestätigung verloren, dann ist die Zeile schon beansprucht. Je Chat und je Tipp fragt hier immer nur einer.
  function claim(p: { chat_id: string } | { update_id: number }): Promise<Claim> {
    let again = false;
    return persist('claim', closing.signal, () => {
      const ask = host.fn<Claim>('agent.fn_claim_update', { ...p, again });
      again = true;
      return ask;
    });
  }

  async function handle(r: Claim & { action: 'process' }, work: (c: Claimed) => Promise<string | undefined>): Promise<void> {
    const c: Claimed = { updateId: r.update_id, update: r.update, attempts: r.attempts, ...(r.result ? { result: r.result } : {}) };
    d.log('ingress_step', { update_id: c.updateId, step: 'claimed' });
    let code: string | undefined;
    try { code = await work(c); } catch (err) {
      code = codeOf(err);
      d.log('ingress_error', { update_id: c.updateId, code });
      if (code !== 'stopped') {
        try { await d.onError(c, err, (read) => persist('on_error', ended.signal, read, dbAway)); } catch (cause) {
          d.log('ingress_error', { where: 'on_error', update_id: c.updateId, code: codeOf(cause) });
          // Der Nutzer weiß noch nichts: offen lassen wie beim Abbruch.
          if (ended.signal.aborted) code = 'stopped';
        }
      }
    }
    // Vom Anhalten abgebrochen: Die Zeile bleibt offen, agent.fn_recover_updates entscheidet beim nächsten Start.
    if (code === 'stopped') return;
    await persist('finish', ended.signal, () => host.fn('agent.fn_finish_update', { update_id: c.updateId, code }));
  }

  async function drain(chatId: string, chat: { again: boolean }): Promise<void> {
    while (!closing.signal.aborted) {
      chat.again = false;
      const r = await claim({ chat_id: chatId });
      if (r.action === 'process') await handle(r, d.onMessage);
      else if (r.action === 'wait') await wait(r.wait_ms, closing.signal);
      else if (!chat.again) return;
    }
  }

  async function runTap(updateId: number): Promise<void> {
    if (free > 0) free--; else await new Promise<void>((resolve) => { waiting.push(resolve); });
    let held = true;
    const freeSlot = (): void => {
      if (!held) return;
      held = false;
      const next = waiting.shift();
      if (next) next(); else free++;
    };
    try {
      if (closing.signal.aborted) return;
      const r = await claim({ update_id: updateId });
      if (r.action === 'process') await handle(r, (c) => d.onTap(c, freeSlot));
    } finally { freeSlot(); }
  }

  function run(work: Promise<void>, done?: () => void): void {
    const p: Promise<void> = work.catch((err) => {
      if (!closing.signal.aborted) d.log('ingress_error', { where: 'queue', code: codeOf(err) });
    }).finally(() => { active.delete(p); done?.(); });
    active.add(p);
  }

  function message(chatId: string): void {
    if (closing.signal.aborted) return;
    const known = chats.get(chatId);
    if (known) { known.again = true; return; }
    const chat = { again: false };
    chats.set(chatId, chat);
    run(drain(chatId, chat), () => { chats.delete(chatId); if (chat.again) message(chatId); });
  }

  return {
    message,
    tap(updateId) {
      if (closing.signal.aborted || taps.has(updateId)) return;
      taps.add(updateId);
      run(runTap(updateId), () => { taps.delete(updateId); });
    },
    async stop(waitMs) {
      closing.abort(new KernError('run', 'stopped'));
      let timer: NodeJS.Timeout | undefined;
      await Promise.race([Promise.allSettled([...active]), new Promise((r) => { timer = setTimeout(r, waitMs); })]);
      clearTimeout(timer);
      ended.abort(new KernError('run', 'stopped'));
    },
  };
}

// Für einen Schritt, der beim zweiten Mal etwas anderes sagt: Sein Ergebnis steht in derselben Transaktion am Update, der nächste Versuch liest es.
// Gelesen wird in der Datenbank, nicht in c.result: Ging nur die Bestätigung des COMMIT verloren, ist c.result veraltet.
export async function once<T extends JsonObject>(c: Claimed, db: Db, work: (q: Queryable) => Promise<T>, wait: Wait = waitFor): Promise<T> {
  for (let n = 0; ; n++) {
    try {
      return await db.tx('host', async (q) => {
        const row = await q.one<{ result: T | null }>('SELECT result FROM agent.tg_updates WHERE update_id = $1 FOR UPDATE', [c.updateId]);
        if (row?.result) return row.result;
        const result = await work(q);
        await q.fn('agent.fn_save_update_result', { update_id: c.updateId, result });
        return result;
      });
    } catch (err) {
      if (!dbAway(codeOf(err)) || n + 1 >= ONCE_TRIES) throw err;
      await wait(retryPause(n));
    }
  }
}
