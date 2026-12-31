// Sendet Antworten, die niemand abholt (Aufrufer von /runs mit deliver poll weg). Welche das sind, entscheidet agent.fn_run_take_uncollected; sie
// vermerkt jede vor dem Senden, darum geht keine zweimal hinaus.
import { replyText } from './agent.ts';
import { codeOf } from './log.ts';
import type { ToolRunnerDeps } from './write_tool.ts';
import type { Db, Log, TelegramOut } from './types.ts';

export interface UncollectedDeps { db: Db; tg: TelegramOut; log: Log; alert: ToolRunnerDeps['alert']; specialists: readonly string[];
  text(key: string, lang: string): Promise<string>;
  // Zeitpunkt in ms. Nach einem Neustart fragt der Aufrufer noch nach Antworten, die inzwischen alt aussehen: So lange bleibt der Kern still.
  notBefore: number }

export function makeUncollected(deps: UncollectedDeps): { send(): Promise<number> } {
  const host = deps.db.as('host');
  const report = async (err: unknown, runId?: string): Promise<void> => {
    deps.log('run_failed', { where: 'uncollected', run_id: runId, code: codeOf(err) });
    await deps.alert('kern.uncollected', err, runId).catch(() => {});
  };
  return {
    // Wirft nie. Rückgabe: Zahl der gesendeten Antworten.
    async send() {
      if (Date.now() < deps.notBefore) return 0;
      let sent = 0;
      try {
        const { runs } = await host.fn<{ runs: { run_id: string; chat_id: string; lang: string; output: string; failed: boolean }[] }>('agent.fn_run_take_uncollected', {});
        for (const r of runs) {
          try {
            const out = r.failed ? r.output : await replyText(r.output, r.lang, deps.specialists, deps.text);
            if (out) { await deps.tg.sendText(r.chat_id, out); sent++; }
          } catch (err) { await report(err, r.run_id); }
          // Sonst löst sie der Aufrufer nach dem Senden; hier kommt es nicht mehr dazu.
          await host.fn('agent.fn_delete_hitl_pending', { chat_id: r.chat_id }).catch((err) => { deps.log('db_error', { where: 'hitl_pending', run_id: r.run_id, code: codeOf(err) }); });
        }
      } catch (err) { await report(err); }
      return sent;
    },
  };
}
