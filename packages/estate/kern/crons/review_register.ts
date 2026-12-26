// Monatlicher Blick auf das Notfall-Register: meldet nur neue Lücken, von Claude behutsam formuliert.
// Zwilling von packages/estate/build/workflows/cron.review_register.ps1.
import { defineCron, FORMAT_KEYS, KernError, type Json, type UiTexts } from '../../../../provisioning/kern/src/types.ts';
import { modelId } from '../../../core/kern/lib/model_id.ts';
import { rephrase } from '../../../core/kern/lib/phrase.ts';

const KEYS = ['estate.advisor.review_intro', 'core.reminders.btn_off', ...FORMAT_KEYS];
const LEAD = (language: string): string => `Rewrite the following yearly estate-preparedness reminder as a short, warm, reassuring Telegram message, written in the language ${language}. Keep German legal terms (e.g. Vorsorgevollmacht, Patientenverfuegung) in German. PLAIN TEXT only (no markdown, no asterisks). Keep EVERY number and every concrete item EXACTLY as given. Maximum 16 lines. Text:\n\n`;

// Bewerten, vermerken, kürzen und Texte laden in einer Anweisung: Scheitert das Laden, ist nichts als gemeldet vermerkt.
const EVALUATE = `WITH ev AS MATERIALIZED (SELECT core.fn_advisor_review_evaluate('estate', NULL, '{}'::jsonb) AS r),
cap AS MATERIALIZED (SELECT core.fn_advisor_alerts_cap(ev.r->'alerts', COALESCE((ev.r->>'first_run')::boolean, false)) AS c FROM ev)
SELECT ev.r, cap.c AS cap, core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($1::text[]), 'doc', cap.c)) AS ui FROM ev, cap`;

interface Row { r: { send?: boolean }; cap: { alerts?: { msg?: Json; text?: string }[]; more_line?: Json; latched?: Json }; ui: UiTexts }

export default defineCron({
  scheduleKey: 'review_register',
  enableKey: 'review_register',
  timeoutS: 600,
  async run(ctx) {
    // Vor dem Vermerken: Was danach fehlschlägt, käme erst wieder, wenn sich die Lücke ändert.
    const model = await modelId(ctx.db.as('host'), 'core', 'advisor_review');
    const row = await ctx.db.as('host').one<Row>(EVALUATE, [KEYS]);
    if (!row || row.r.send !== true) return { alerts: 0, sent: false };

    const r = ctx.renderer(row.ui);
    const points = (row.cap.alerts ?? []).map((a) => (Array.isArray(a.msg) ? r.msg(a.msg) : a.text ?? '').trim()).filter(Boolean);
    if (!points.length) return { alerts: 0, sent: false };
    const more = row.cap.more_line ? `\n\n${r.msg([row.cap.more_line])}` : '';
    const message = await rephrase(ctx, {
      usageName: 'agent.estate.cron_review_register', model, prompt: LEAD(row.ui.language_label || 'en'),
      fallback: `${r.text('estate.advisor.review_intro')}\n\n${points.join('\n\n')}${more}`,
    });
    try {
      await ctx.tg.sendText(ctx.ownerChatId, message, { buttons: [[{ text: r.text('core.reminders.btn_off'), data: 'cron_off:review_register' }]] });
    } catch (cause) {
      // Scheitert auch das, steht es im Protokoll des Datenbank-Zugangs; gemeldet wird das Senden.
      await ctx.db.as('host').many("SELECT core.fn_notify_resolve(x->>'source', x->>'key') FROM jsonb_array_elements($1::jsonb) x", [JSON.stringify(row.cap.latched ?? [])]).catch(() => {});
      throw new KernError('telegram', 'advisor_message_unsent', { cause, message: 'The advisor message could not be sent. Its hints are released and come again on the next run.' });
    }
    return { alerts: points.length, sent: true };
  },
});
