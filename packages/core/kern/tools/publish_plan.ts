// Entwurf eines Plans veröffentlichen, mit Karte. Zwilling von agent.tool_publish_plan. Alle Felder außer domain sind Kann-Felder: Ein
// Berater ohne Schlussprüfung und Erinnerungen blendet sie mit leeren festen Werten aus, die Pflicht der übrigen prüft die fn.
import { defineWriteTool, instead, withCard } from '../../../../provisioning/kern/src/types.ts';
import { ALSO_ASKED, replyFor } from '../lib/final_reply.ts';
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';

// Ohne die Zahl der Abschnitte: Einen alten Entwurf füllt erst der Probelauf aus dem gültigen Plan auf, davor zählte sie zu wenig.
const STATE_SQL = `WITH r AS (SELECT COALESCE((SELECT a.plan_context FROM core.advisors a WHERE a.domain = $1), $1 || '_planning') AS ctx),
     s AS (SELECT COALESCE((SELECT cs.scope FROM core.context_scopes cs JOIN r ON cs.context_name = r.ctx), 'household') AS scope),
     p AS (SELECT s.scope, CASE WHEN s.scope = 'per_user' AND $2 ~ '^[0-9]+$'
                                THEN agent.fn_resolve_sender($2::bigint)->>'person_id' END AS pid FROM s)
SELECT p.scope, d.version AS draft_version, a.version AS active_version, md5(d.interview_state::text) AS draft_key
  FROM p
  LEFT JOIN agent.advisor_plans d ON d.domain = $1 AND d.person_id IS NOT DISTINCT FROM p.pid AND d.status = 'draft'
  LEFT JOIN agent.advisor_plans a ON a.domain = $1 AND a.person_id IS NOT DISTINCT FROM p.pid AND a.status = 'active'`;

export default defineWriteTool({
  action: 'the publish_plan action',
  description: 'Publish the draft plan: the previous active version is superseded, the draft becomes active, and the context document of this plan is updated for all agents - one atomic transaction behind a button confirmation. The database composes the plan document from the saved sections (never send a plan text). Call it exactly ONCE per publish, only when the final check has nothing open. The card lists the changed topics itself. Requires an existing draft - sections are saved when the user taps their cards.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    check_findings: { type: 'string', description: 'JSON array string of all final-check findings, each {"text":"one plain sentence, max 300 characters","outcome":"resolved|deferred|accepted"}; [] when there were none or the check ran with check cards' },
    check_passes: { type: 'number', description: 'Number of final-check passes over the draft, at least 1' },
    reminders: { type: 'string', description: 'JSON array string of dated reminders from the plan topics, each {"label":"short name up to 80 chars","remind_on":"YYYY-MM-DD","action_note":"what to do, may be left out","deadline":true when something must be DONE by that day, omit otherwise,"force":true only if the user explicitly asks again for a declined one}; [] when there are none. Dates only as ISO, computed with core.fn_period_reminder_date for vague time phrases' },
    declined: { type: 'string', description: 'Optional JSON array string of reminders the user turned down, each {"label":"...","remind_on":"YYYY-MM-DD"}; [] or omitted when none' },
    retire: { type: 'string', description: 'Optional JSON array string of existing reminders this plan version drops, each {"label":"..."}' },
    watch_candidates: { type: 'string', description: 'Optional JSON array string of up to 10 short texts (max 120 chars): outside values or news this plan depends on and worth watching later; never create such a watcher in this step' },
    accepted: { type: 'string', description: 'Optional JSON array string of daily_check points kept on purpose: [{"metric_key":"[key] marked can stay deliberately","note":"reason in the user words"}]' },
    unaccept: { type: 'string', description: 'Optional JSON array string of deliberately_accepted keys to report again: [{"metric_key":"..."}]' },
    plan_name: { type: 'string', description: 'Optional new plan display name' },
    context_description: { type: 'string', description: 'Optional description for the published context document; omit for the default' },
    user_also_asked: { ...ALSO_ASKED.user_also_asked, required: true },
  },
  write: { fn: 'agent.fn_advisor_publish_plan', role: 'host' },
  // Eine zweite Karte im selben Lauf hält die Sperre je domain auf, darum nach „Anpassen“ erst fragen.
  cancel: { adjustAsks: true },
  async params({ user_also_asked, ...input }, ctx) {
    const state = await ctx.db.as('host').one<{ scope: string; draft_version: number | null; active_version: number | null; draft_key: string }>(STATE_SQL, [input.domain, ctx.chatId]);
    if (!state || state.draft_version === null) {
      return { ok: false as const, error: `No draft plan exists for domain '${input.domain}'. Propose the topics of at least one part with tool_propose_plan_topics; the user saves them by tapping the topic card. Publish only after that.` };
    }
    const params = { ...input, chat_id: ctx.chatId };
    // Eine kleine Änderung am gültigen Plan fragt die Themen-Karte ab: Hier entsteht dann keine Bestätigung.
    const change = await ctx.db.as('host').fn('agent.fn_advisor_propose_change', params);
    if (change.handled === true) return instead(async () => ({ ok: true, published: false, note: 'Not published yet: a card now asks the user whether the change applies. Answer only what else the user asked, otherwise your reply is empty.',
      final_reply: replyFor({ user_also_asked }) }));
    if (change.ok !== true) return { ok: false as const, error: `Not shown (${change.code || 'error'}): ${change.reason || ''}` };
    return withCard(params, { scope: state.scope, activeVersion: state.active_version, draftKey: state.draft_key });
  },
  card(params, preview, extra) {
    // Die Testdomäne __e2e_<domain>__ hat keine eigenen Katalog-Texte.
    const domain = params.domain.replace(/^__e2e_(.+)__$/, '$1');
    return {
      title: 'core.hitl.publish_plan', card_kind: 'change', approve_key: 'core.hitl.btn_publish', repeat_key: params.domain, content_key: extra.draftKey,
      lines: [
        { label: 'core.label.version', kind: 'tpl', value: extra.activeVersion === null ? 'core.tpl.plan_version_first' : 'core.tpl.plan_version_replaces', params: { draft: preview.version, active: extra.activeVersion } },
        { label: 'core.label.sections', kind: 'text', value: preview.section_count },
        { label: 'core.label.context_doc', kind: 'tpl', value: extra.scope === 'per_user' ? 'core.tpl.plan_doc_personal' : 'core.tpl.plan_doc_shared',
          params: { name: { kind: 'key', value: `${domain}.plan.name`, fallback: domain.replace(/_/g, ' ') } } },
        ...((preview.card_lines ?? []) as unknown as CardLine[]),
      ],
    };
  },
  result: (r) => ({
    plan_id: r.plan_id, version: r.version, superseded_plan_id: r.superseded_plan_id || 0, context_name: r.context_name,
    section_count: r.section_count, sync: r.sync || null,
  }),
  // Der Code gehört dazu: replaced_entry_done kann noch entstehen, während die Karte offen ist, und die Anweisungen des Beraters nennen ihn.
  rejected: (r) => ({ ok: false, reason: r.reason, code: r.code }),
});
