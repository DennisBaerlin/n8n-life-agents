// KI-Pause: Der Anbieter sperrt oder ist gestört. Merkt die Nachricht des Laufs zum späteren Beantworten und sendet, was
// core.fn_llm_incident_note dazu sagt (Antwort an den Schreiber, beim ersten Mal die Karte an den Owner).
import { codeOf } from '../log.ts';
import type { InlineButton, JsonObject } from '../types.ts';
import type { IngressDeps } from './types.ts';

interface Incident { suppress_alert?: boolean; messages?: { chat_id: string; text: string; buttons?: InlineButton[][] }[] }

// code = Fehlercode des Laufs. true: Damit ist alles gesagt; false: keine Pause, der Aufrufer antwortet selbst.
// Nach einer Karte ist die Nachricht schon abgeschlossen und ihr Inhalt weg; dann fehlt nur der Satz, dass sie gemerkt ist.
export async function tellPause(p: { code: string; resumeAt?: string | null; chatId: string; updateId: number }, d: Pick<IngressDeps, 'db' | 'tg' | 'log'>): Promise<boolean> {
  const host = d.db.as('host');
  const row = await host.one<{ update: JsonObject | null }>(`SELECT agent.fn_merge_ingress_updates(jsonb_agg(payload ORDER BY message_id, update_id)) AS update
    FROM agent.tg_updates WHERE lead_id = $1 AND kind = 'message' AND state = 'working'`, [p.updateId]);
  const r = await host.fn<Incident>('core.fn_llm_incident_note', { code: p.code, source: 'orchestrator', chat_id: p.chatId, ...(p.resumeAt ? { resume_at: p.resumeAt } : {}), ...(row?.update ? { update: row.update } : {}) });
  for (const m of r.messages ?? []) {
    // Die Karte an den Owner gibt es je Vorfall nur einmal: Sie geht auch hinaus, wenn die Antwort davor nicht ankam.
    try { await d.tg.sendText(m.chat_id, m.text, { ...(m.buttons?.length ? { buttons: m.buttons } : {}), ...(m.chat_id === p.chatId ? {} : { unasked: true }) }); } catch (err) { d.log('ingress_error', { where: 'llm_pause', update_id: p.updateId, code: codeOf(err) }); }
  }
  return r.suppress_alert === true;
}
