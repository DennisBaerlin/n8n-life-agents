// Täglicher Soll-Ist-Vergleich aller Berater mit ihren Plänen: Nur was neu aus dem Rahmen fällt, geht an den Owner. Höchstens ein Punkt wird
// dabei zur eigenen Frage, die übrigen stehen in einer Nachricht. Zwilling von packages/core/build/workflows/cron.advisor_drift_check.ps1.
import { defineCron, FORMAT_KEYS, type Json, type JsonObject, type UiTexts } from '../../../../provisioning/kern/src/types.ts';
import { ADVISOR_PERSONS } from '../lib/advisor_fanout.ts';
import { modelId } from '../lib/model_id.ts';
import { CHECK_IN_LEAD, rephrase } from '../lib/phrase.ts';
import { noteProactiveTurn } from '../lib/proactive_note.ts';

const KEYS = ['core.advisor.drift_title', 'core.advisor.first_run_intro', 'core.advisor.drift_cta', 'core.advisor.btn_what_now', 'core.advisor.footer_off', 'core.advisor.btn_off', ...FORMAT_KEYS];

// Bewerten, vermerken, kürzen und Texte laden in einer Anweisung: Scheitert das Laden, ist nichts als gemeldet vermerkt.
const EVALUATE = `WITH ${ADVISOR_PERSONS},
ev AS MATERIALIZED (
  SELECT domain, person_name, core.fn_advisor_review_evaluate(domain, person_id, '{}'::jsonb) AS r FROM pids
),
agg AS (
  SELECT COALESCE(jsonb_agg(al || jsonb_build_object('person_name', ev.person_name, 'domain', ev.domain)), '[]'::jsonb) AS alerts,
         COALESCE(bool_or((ev.r->>'first_run')::boolean), false) AS first_run
  FROM ev CROSS JOIN LATERAL jsonb_array_elements(ev.r->'alerts') al
),
sp AS MATERIALIZED (SELECT core.fn_advisor_alert_prompts(agg.alerts, agg.first_run) AS s, agg.first_run FROM agg),
cap AS MATERIALIZED (SELECT core.fn_advisor_alerts_cap(sp.s->'alerts', sp.first_run) AS c, sp.first_run, sp.s->'prompts' AS prompts FROM sp)
SELECT cap.c->'alerts' AS alerts, cap.first_run, cap.c->'more_line' AS more_line, cap.prompts, cap.c->'latched' AS latched,
       (SELECT a.advisor_agent FROM core.advisors a WHERE a.domain = cap.c->'alerts'->0->>'domain') AS agent,
       core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($1::text[]), 'doc', cap.c)) AS ui
FROM cap`;

interface Alert { domain: string; person_name: string | null; msg?: Json; text?: string; label?: string; metric_key: string }
interface Row {
  alerts: Alert[]; first_run: boolean; more_line: Json; latched: Json; agent: string | null; ui: UiTexts;
  prompts: { chat_id: string; prompt_id: number; note_msg: Json }[];
}

// Teile einer Nachricht fürs Gedächtnis: Ein leerer Teil, ein langer Wert oder eine Adresse ließe dort die ganze Notiz wegfallen
// (agent.fn_note_proactive_turn).
const noteParts = (msg: Json | undefined): Json[] => (Array.isArray(msg) ? msg : []).filter((part) => {
  const { kind, params } = (part ?? {}) as JsonObject;
  return kind === 'tpl' && Object.values(params ?? {}).every((v) => typeof v !== 'string' || (v.length <= 80 && !v.includes('://')));
});

export default defineCron({
  scheduleKey: 'drift_check',
  enableKey: 'drift_check',
  timeoutS: 900,
  async run(ctx) {
    const host = ctx.db.as('host');
    // Vor dem Vermerken: Was danach fehlschlägt, käme erst wieder, wenn sich die Abweichung ändert.
    const model = await modelId(host, 'core', 'advisor_review');
    const row = await host.one<Row>(EVALUATE, [KEYS]);
    if (!row) return { alerts: 0, prompts: 0 };

    let prompts = 0;
    for (const p of row.prompts) {
      const { sent, prompt_id } = await ctx.duePrompt(p.chat_id);
      // Im Chat kann eine ältere Frage vorgehen.
      if (!sent || prompt_id !== String(p.prompt_id)) continue;
      prompts++;
      const asked = await host.one<{ agent: string }>('SELECT agent FROM agent.chat_prompts WHERE id = $1', [p.prompt_id]).catch(() => null);
      if (asked) await noteProactiveTurn(ctx, { chatId: p.chat_id, agent: asked.agent, msg: noteParts(p.note_msg) });
    }
    const [first] = row.alerts;
    if (!first) return { alerts: 0, prompts };

    const titleKey = row.first_run ? 'core.advisor.first_run_intro' : 'core.advisor.drift_title';
    try {
      const r = ctx.renderer(row.ui);
      const points = row.alerts.map((a) => `• ${a.person_name ? `${a.person_name}: ` : ''}${Array.isArray(a.msg) ? r.msg(a.msg) : a.text || a.label || a.metric_key}`);
      const message = await rephrase(ctx, {
        usageName: 'agent.advisor.cron_drift_check', model, prompt: CHECK_IN_LEAD(r.languageLabel),
        fallback: [r.text(titleKey), '', ...points, '', row.more_line ? r.msg([row.more_line]) : r.text('core.advisor.drift_cta')].join('\n'),
      });
      await ctx.tg.sendText(ctx.ownerChatId, `${message}\n\n${r.text('core.advisor.footer_off')}`, { buttons: [[
        { text: r.text('core.advisor.btn_what_now'), data: `plan:drift:${first.domain}` }, { text: r.text('core.advisor.btn_off'), data: 'cron_off:drift_check' },
      ]] });
    } catch (err) {
      // Scheitert auch das, steht es im Protokoll des Datenbank-Zugangs; gemeldet wird das Senden.
      await host.many("SELECT core.fn_notify_resolve(x->>'source', x->>'key') FROM jsonb_array_elements($1::jsonb) x", [JSON.stringify(row.latched ?? [])]).catch(() => {});
      throw err;
    }
    if (row.agent) await noteProactiveTurn(ctx, { chatId: ctx.ownerChatId, agent: row.agent, msg: [{ kind: 'tpl', value: titleKey }, ...row.alerts.flatMap((a) => noteParts(a.msg))] });
    return { alerts: row.alerts.length, prompts };
  },
});
