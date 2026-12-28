// Die eine Morgen-Nachricht je Person: alles, was heute dran ist und nicht eilt. Wer sie bekommt, Text und Knöpfe entscheidet allein
// core.fn_morning_claim; ohne eigenen Schalter, denn abgeschaltet wird je Sache. Zwilling von packages/core/build/workflows/cron.core_morning.ps1.
import { defineCron, KernError, type CronContext, type JsonObject, type ReadyMessage } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';

// Die einzige Sache kann eine offene Frage sein (prompt_id) oder der nächste Schritt zum Plan (rollout_agent = dessen Berater).
interface Item { chat_id: string; latches: JsonObject[]; message?: ReadyMessage; prompt_id?: string | number; rollout_agent?: string }

async function deliver(ctx: CronContext, { chat_id, message, prompt_id, rollout_agent }: Item): Promise<boolean> {
  if (rollout_agent) return ctx.rolloutNext(chat_id, rollout_agent);
  if (!prompt_id) return !!message && await ctx.sendReady(chat_id, message);
  // Inzwischen beantwortet: Dann geht nichts hinaus.
  const row = await ctx.db.as('host').one<{ how: string | null }>('SELECT core.fn_chat_prompt_recall_id($1::bigint) AS how', [String(prompt_id)]);
  if (row?.how !== 'due') return false;
  const shown = await ctx.duePrompt(chat_id, 'morning');
  return shown.sent && shown.prompt_id === String(prompt_id);
}

export default defineCron({
  scheduleKey: 'morning',
  enableKey: null,
  timeoutS: 300,
  async run(ctx) {
    const { stepOrder, planOrder } = packageKnowledge();
    const { items, errors } = await ctx.write({ fn: 'core.fn_morning_claim', role: 'host' }, { order: [...stepOrder], plan_order: [...planOrder] }) as unknown as { items: Item[]; errors: string[] };
    // Gleich ins Protokoll: Die Datenbank nennt jede kaputte Quelle höchstens einmal am Tag, auch wenn dieser Lauf abbricht.
    for (const e of errors) ctx.log('db_error', { where: e.split(': ')[0]!, code: 'morning_source_failed' });
    let sent = 0;
    for (const item of items) {
      // Beim Anhalten bleibt der Rest reserviert; nach der Frist kommt er mit einem späteren Lauf.
      // Wessen Nachricht gerade unterwegs war, kann sie dann doppelt bekommen.
      ctx.signal.throwIfAborted();
      const ok = await deliver(ctx, item).catch(() => false);
      if (ok) sent++;
      await ctx.write({ fn: 'core.fn_morning_done', role: 'host' }, { latches: item.latches, sent: ok });
    }
    // Erst nach dem Senden: Eine kaputte Quelle hält die übrigen Sachen nicht auf.
    if (errors.length) throw new KernError('run', 'morning_source_failed');
    return { due: items.length, sent };
  },
});
