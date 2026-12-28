// „Bot denkt nach …“. Telegram zeigt den leeren Entwurf nur wenige Sekunden, darum wird er erneuert, solange der Schalter in agent.thinking_lease steht.
// Nur Anzeige: Kein Fehler hält die Antwort auf oder alarmiert.
import { setTimeout as sleep } from 'node:timers/promises';
import { codeOf } from '../log.ts';
import type { Db, Log, TelegramOut } from '../types.ts';
import type { Wait } from './queue.ts';
import type { Thinking } from './types.ts';

const TTL_MINUTES = 15;
const EVERY_MS = 5_000;
// Notnetz; das Ende bestimmt sonst die Datenbank.
const MAX_ROUNDS = 2_000;

// wait: nur Tests.
export function makeThinking(d: { db: Db; tg: Pick<TelegramOut, 'showThinking'>; log: Log; wait?: Wait }): Thinking {
  const host = d.db.as('host');
  const wait = d.wait ?? ((ms, signal) => sleep(ms, undefined, { signal, ref: false }));
  const open = new Map<string, AbortController>();
  const failed = (key: string) => (err: unknown): void => { d.log('ingress_error', { where: 'thinking', key, code: codeOf(err) }); };

  async function show(chatId: string, key: string, signal: AbortSignal): Promise<void> {
    for (let n = 0; n < MAX_ROUNDS && !signal.aborted; n++) {
      const { state } = await host.fn<{ state: 'show' | 'pause' | 'stop' }>('agent.fn_claim_thinking_draft', { execution_id: key });
      if (state === 'stop') return;
      // Bei 'pause' ist eine Karte offen.
      if (state === 'show') await d.tg.showThinking(chatId);
      await wait(EVERY_MS, signal);
    }
  }

  return {
    async open(chatId, key) {
      try {
        const lease = await host.fn<{ ok: boolean }>('agent.fn_create_thinking_lease', { chat_id: chatId, execution_id: key, ttl_minutes: TTL_MINUTES });
        if (!lease.ok) return;
      } catch (err) { failed(key)(err); return; }
      // Sprachnachrichten öffnen zweimal, vor der Abschrift und vor dem Lauf: Verlängert ist damit schon.
      if (open.has(key)) return;
      const mine = new AbortController();
      open.set(key, mine);
      void show(chatId, key, mine.signal).catch((err) => { if (!mine.signal.aborted) failed(key)(err); }).finally(() => { open.delete(key); });
    },
    // Wartet, bis ein eben gesendeter Entwurf da ist: Sonst stünde er unter der Antwort.
    async close(key) {
      open.get(key)?.abort();
      await host.fn('agent.fn_delete_thinking_lease', { execution_id: key, wait_for_draft: true }).catch(failed(key));
    },
  };
}
