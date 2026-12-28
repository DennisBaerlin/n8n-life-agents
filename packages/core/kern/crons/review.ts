// Vierteljährlicher Rückblick aller Berater in einer stillen Nachricht an den Owner. Liest nur: Setzte er Merker, nennte die Morgen-Nachricht
// eine Abweichung nie mehr. Zwilling von packages/core/build/workflows/cron.advisor_review.ps1.
import { defineCron, FORMAT_KEYS, type Json, type UiTexts } from '../../../../provisioning/kern/src/types.ts';
import { modelId } from '../lib/model_id.ts';
import { CHECK_IN_LEAD, rephrase } from '../lib/phrase.ts';

const KEYS = ['core.advisor.footer_off_report', 'core.advisor.btn_off_report', ...FORMAT_KEYS];

const READ = `WITH ev AS MATERIALIZED (
  SELECT a.domain, s.person_id, s.person_name, core.fn_advisor_review_read(a.domain, s.person_id, '{}'::jsonb) AS r
  FROM core.advisors a CROSS JOIN LATERAL core.fn_advisor_scopes(a.domain) s WHERE NOT a.own_review_cron
),
agg AS (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('lines', r->'digest'->'lines', 'text', r->'digest'->>'text', 'person_name', person_name)
                            ORDER BY domain, person_id NULLS FIRST), '[]'::jsonb) AS digests
  FROM ev
)
SELECT agg.digests, core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($1::text[]), 'doc', agg.digests)) AS ui FROM agg`;

interface Digest { lines: Json; text: string | null; person_name: string | null }

export default defineCron({
  scheduleKey: 'plan_review',
  enableKey: 'plan_review',
  timeoutS: 900,
  async run(ctx) {
    const host = ctx.db.as('host');
    const model = await modelId(host, 'core', 'advisor_review');
    const row = await host.one<{ digests: Digest[]; ui: UiTexts }>(READ, [KEYS]);
    if (!row) return { digests: 0, sent: false };

    const r = ctx.renderer(row.ui);
    const parts = row.digests.flatMap((d) => {
      const body = (Array.isArray(d.lines) ? r.lines(d.lines) : d.text ?? '').trim();
      return body ? [d.person_name ? `${d.person_name}:\n${body}` : body] : [];
    });
    if (!parts.length) return { digests: 0, sent: false };
    const message = await rephrase(ctx, { usageName: 'agent.advisor.cron_review', model, prompt: CHECK_IN_LEAD(r.languageLabel), fallback: parts.join('\n\n----------\n\n') });
    await ctx.tg.sendText(ctx.ownerChatId, `${message}\n\n${r.text('core.advisor.footer_off_report')}`,
      { silent: true, buttons: [[{ text: r.text('core.advisor.btn_off_report'), data: 'cron_off:plan_review' }]] });
    return { digests: parts.length, sent: true };
  },
});
