// Fehler-Fänger: Eine Störung wartet auf die nächste Morgen-Nachricht des Owners. Sofort kommt sie nur, wenn sie sich dort nicht merken lässt oder
// ihr Ort in AT_ONCE steht. Zwilling von packages/core/build/workflows/core.sub_error_notify.ps1.
// Wirft nie und ruft sich nie selbst. In die Nachricht kommen nur Ort, fester Code und Lauf-Kennung.
import { codeOf } from './log.ts';
import { noteForOwner } from './morning_note.ts';
import { KernError } from './types.ts';
import type { Db, InlineButton, JsonObject, Log, TelegramOut } from './types.ts';

export type Alert = (where: string, err: unknown, runId?: string) => Promise<void>;
export interface ErrorNotifierDeps { db: Db; tg: TelegramOut; log: Log; ownerChatId: string; timeZone: string; now?: () => number }

const QUIET_MS = 10 * 60_000;
// Nach dem Start fehlt vielleicht gerade die Morgen-Nachricht. Bei blockiertem Eingang ist der Bot stumm. kern.ingress fehlt mit Absicht: Der Ort
// steht auch für jede einzelne gescheiterte Nachricht und jeden Aussetzer.
const AT_ONCE = new Set(['cron core.morning', 'kern start', 'kern.ingress.blocked']);
// Ersatz, wenn die Datenbank weg ist: die einzige Ausnahme von „Texte kommen aus dem Katalog“ (Vertrag R6).
const FALLBACK: Record<string, string> = {
  'core.error.title': 'A task in the background failed', 'core.error.workflow': 'Task', 'core.error.error': 'Error', 'core.error.time': 'Time',
};

export function makeErrorNotifier(deps: ErrorNotifierDeps): Alert {
  const { db, tg, log } = deps;
  const now = deps.now ?? Date.now;
  const sent = new Map<string, number>();

  async function isTestRun(runId: string | undefined): Promise<boolean> {
    if (!runId) return false;
    try {
      const row = await db.as('host').one<{ test: boolean }>(`SELECT chat_id LIKE 'test\\_%' AS test FROM agent.runs WHERE run_id = $1::uuid`, [runId]);
      return row?.test === true;
    } catch { return false; }
  }

  // Eine Pause des Anbieters (Guthaben, Limit, Ausfall) hat eine eigene Karte. true = damit ist alles gesagt.
  async function modelPause(err: KernError): Promise<boolean> {
    try {
      const r = await db.as('host').fn<{ suppress_alert?: boolean; messages?: { chat_id: string; text: string; buttons?: InlineButton[][] }[] }>(
        'core.fn_llm_incident_note', { code: err.code, ...(err.resumeAt ? { resume_at: err.resumeAt } : {}), source: 'error_notify' } as JsonObject);
      for (const m of r.messages ?? []) await tg.sendText(m.chat_id, m.text, m.buttons?.length ? { buttons: m.buttons } : {});
      return r.suppress_alert === true;
    } catch (cause) {
      log('error_notify_failed', { where: 'llm_incident_note', code: codeOf(cause) });
      return false;
    }
  }

  async function waits(where: string, err: unknown, code: string, runId: string | undefined): Promise<boolean> {
    try {
      return await noteForOwner(db, { grp: 'error', key: `error:${where}:${code}`, emoji: '🔧', quiet: true, footKey: 'core.note.error_foot',
        detail: { workflow: where, step: err instanceof KernError ? err.kind : '-', error: runId ? `${code} (${runId})` : code } });
    } catch (cause) {
      log('error_notify_failed', { where: 'morning_note', code: codeOf(cause) });
      return false;
    }
  }

  async function text(where: string, code: string, runId: string | undefined): Promise<string> {
    let t: Record<string, string> = {};
    let locale = 'en-GB';
    try {
      const ui = await db.as('host').fn<{ t?: Record<string, string>; locale?: string }>('core.fn_ui_texts_for', { keys: Object.keys(FALLBACK) });
      t = ui.t ?? {};
      locale = ui.locale ?? locale;
    } catch { /* Ersatztexte */ }
    // Fehlt ein Schlüssel im Katalog, liefert die fn den Schlüssel selbst.
    const say = (key: string): string => (t[key] && t[key] !== key ? t[key] : FALLBACK[key]!);
    const at = new Date(now()).toLocaleString(locale, { timeZone: deps.timeZone });
    return [
      `\u26A0\uFE0F ${say('core.error.title')}`, '',
      `${say('core.error.workflow')}: ${where}`,
      `${say('core.error.error')}: ${code}${runId ? ` (${runId})` : ''}`,
      `${say('core.error.time')}: ${at}`,
    ].join('\n');
  }

  return async (where, err, runId) => {
    const code = codeOf(err);
    const key = `${where}|${code}`;
    let claimed = false;
    try {
      if (await isTestRun(runId)) return;
      const last = sent.get(key);
      if (last !== undefined && now() - last < QUIET_MS) return;
      sent.set(key, now());
      claimed = true;
      if (err instanceof KernError && err.kind === 'model' && await modelPause(err)) { log('error_notified', { where, code, pause: true }); return; }
      const morning = !AT_ONCE.has(where) && await waits(where, err, code, runId);
      if (!morning) await tg.sendText(deps.ownerChatId, await text(where, code, runId));
      log('error_notified', { where, code, run_id: runId, morning });
    } catch (cause) {
      // Nicht angekommen: Der nächste gleiche Fehler darf es wieder versuchen.
      if (claimed) sent.delete(key);
      log('error_notify_failed', { where, code, cause: codeOf(cause) });
    }
  };
}
