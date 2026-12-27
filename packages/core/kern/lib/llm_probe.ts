// Nachschau während einer Pause der KI: eine winzige eigene Anfrage, für den Zeitplan und den Knopf „Erledigt“. Ob jetzt nachgeschaut wird und
// was danach zu sagen ist, entscheidet die Datenbank. Zwilling von packages/core/build/workflows/core.sub_llm_probe.ps1.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CronContext, InlineButton } from '../../../../provisioning/kern/src/types.ts';
import { modelId } from './model_id.ts';

const TIMEOUT_MS = 30_000;

type Access = Pick<CronContext, 'db'> & { tg: Pick<CronContext['tg'], 'sendText'>; model: Pick<CronContext['model'], 'create'>; signal?: AbortSignal };

// Auch eine abgeschnittene Antwort ist eine. Ein Fehler des Anbieters gibt keinen Alarm: Er ist hier der erwartete Fall.
async function answers(d: Access): Promise<boolean> {
  const model = await modelId(d.db.as('host'), 'core', 'orchestrator');
  const slow = AbortSignal.timeout(TIMEOUT_MS);
  try {
    await d.model.create({
      usageName: 'core.sub_llm_probe', model, system: 'Reply with the single word ok.', messages: [{ role: 'user', content: 'ping' }], maxTokens: 1, effort: 'low', noThinking: true,
      signal: d.signal ? AbortSignal.any([d.signal, slow]) : slow,
    });
    return true;
  } catch (err) {
    if (!d.signal?.aborted && (slow.aborted || (err instanceof KernError && err.kind === 'model'))) return false;
    throw err;
  }
}

export async function probeModel(d: Access, trigger: 'cron' | 'button', asker = ''): Promise<{ due: boolean; ok: boolean; sent: number }> {
  const host = d.db.as('host');
  const { due, incident_id } = await host.fn<{ due: boolean; incident_id: number | null }>('core.fn_llm_probe_due', { trigger });
  if (!due) return { due, ok: false, sent: 0 };
  const ok = await answers(d);
  const { messages } = await host.fn<{ messages: { chat_id: string; text: string; buttons: InlineButton[][] }[] }>('core.fn_llm_probe_result', { incident_id, ok, trigger });
  let sent = 0;
  // Ein blockierter Bot bei einer Person hält die anderen nicht auf; den Fehler protokolliert der Telegram-Zugang.
  for (const m of messages) await d.tg.sendText(m.chat_id, m.text, { buttons: m.buttons, ...(m.chat_id === asker ? {} : { unasked: true }) }).then(() => { sent++; }, () => {});
  return { due, ok, sent };
}
