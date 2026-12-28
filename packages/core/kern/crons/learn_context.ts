// Sucht in den letzten Gesprächen des Owners, was sich zu merken lohnt. Gespeichert werden nur Vorschläge, nie agent.core_contexts: Das macht erst
// sein Tipp in der Morgen-Nachricht, die sie zeigt. Zwilling von packages/core/build/workflows/cron.guide_learn_context.ps1.
import { defineCron, type CronContext, type Json } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';
import { answerText, stripFences } from '../lib/model_answer.ts';
import { modelId } from '../lib/model_id.ts';

const USAGE = 'agent.guide.cron_learn_context';
// Unter timeoutS: Hinge das Modell bis zu dessen Abbruch, bliebe die Marke stehen, und morgen hinge derselbe Auftrag wieder.
const TIMEOUT_MS = 600_000;

// Die Nachrichten bleiben Text aus der Datenbank: Sie gehen unverändert in den Auftrag. Die erlaubten Ziele kommen aus denselben Prüfungen wie
// beim Speichern, so schlägt das Modell nichts für ein Paket vor, das nicht aktiv ist.
const COLLECT = `WITH c AS MATERIALIZED (SELECT * FROM core.fn_collect_chat_since())
SELECT
  COALESCE(jsonb_agg(jsonb_build_object('agent_name', c.agent_name, 'source_id', c.source_id, 'content', c.content)
                     ORDER BY c.agent_name, c.source_id), '[]'::jsonb)::text AS rows,
  COALESCE((SELECT jsonb_agg(jsonb_build_object('agent_name', s.a, 'last_seen_id', s.m))
            FROM (SELECT c2.agent_name AS a, max(c2.source_id) AS m FROM c c2 GROUP BY c2.agent_name) s), '[]'::jsonb) AS watermarks,
  count(*)::int AS n,
  (SELECT string_agg(x.n, ', ' ORDER BY x.n) FROM (SELECT 'family' AS n UNION SELECT v.context_name FROM core.context_validators v WHERE core.fn_facts_context_allowed(v.context_name)) x) AS fact_contexts,
  (SELECT string_agg(cc.name, ', ' ORDER BY cc.name) FROM agent.core_contexts cc WHERE core.fn_note_context_allowed(cc.name)) AS note_contexts,
  core.fn_ui_texts_for(jsonb_build_object('keys', '[]'::jsonb))->>'language_label' AS language_label
FROM c`;
interface Collected { rows: string; watermarks: Json; n: number; fact_contexts: string | null; note_contexts: string | null; language_label: string | null }

const prompt = (c: Collected): string => [
  'You extract DURABLE, long-term-relevant facts and insights from a household\'s recent chat with their personal assistants (finances, career, estate planning and more), to build a private long-term memory.',
  'Input: a JSON array of recent USER messages, each { agent_name, source_id, content }.',
  'Emit ONE candidate per genuinely durable item worth remembering long-term. Two kinds:',
  `- target_kind "fact": a structured household fact for a known slot. context_name MUST be one of: ${c.fact_contexts || 'family'} ("family" = person identity / household; any other = the per-person facts profile of an installed package). Provide person_slug (the lowercase person id), field (e.g. birth_date, last_name, citizenship, language) and value = the RAW value the user stated, verbatim in the language the user used (never translated). Exception: field language = the code (${packageKnowledge().languages.join('|')}). NEVER a computed/derived value (no ages, calendar years, projections, nominal amounts) - only the raw fact.`,
  `- target_kind "note": a richer insight that fits no fixed slot (plans, preferences, life events, intentions). context_name MUST be one of: ${c.note_contexts || 'family'}. value = a short note (one sentence) in the language of the source message. For notes NEVER include computed or derived numbers.`,
  'For EACH candidate copy agent_name and source_id VERBATIM from the source message it came from (so the same item is never relearned).',
  'Only emit clearly durable items - skip small talk, questions, transient details, and anything already obvious. If nothing is worth remembering, return [].',
  'Return ONLY a JSON array, no prose and no markdown code fences:',
  '[{ "target_kind": "fact|note", "context_name": "...", "person_slug": "...", "field": "...", "value": "...", "agent_name": "...", "source_id": 123, "rationale": "..." }]',
  `rationale = a short phrase in the language ${c.language_label || 'en'}: what you learned and from which message.`,
].join('\n') + `\n\nRecent user messages (JSON):\n${c.rows}`;

// Ohne brauchbare Antwort eine leere Liste. Nach einem Abbruch des Laufs lehnt ctx.write das Speichern ab.
async function extract(ctx: CronContext, model: string, content: string): Promise<Json[]> {
  const slow = AbortSignal.timeout(TIMEOUT_MS);
  try {
    const answer = answerText(await ctx.model.create({
      usageName: USAGE, model, system: '', messages: [{ role: 'user', content }], maxTokens: 16_000, effort: 'medium', signal: AbortSignal.any([ctx.signal, slow]),
    }));
    const found = JSON.parse(stripFences(answer.text)) as Json;
    // Eine unlesbare Nummer oder eine fehlende Art bräche das Speichern ab: Auch die brauchbaren Funde gingen verloren, und die Marke bliebe stehen.
    return Array.isArray(found) ? (found as ({ source_id?: Json; target_kind?: Json } | null)[]).filter((c) =>
      (c?.target_kind === 'fact' || c?.target_kind === 'note') && /^"?\d{1,18}"?$/.test(JSON.stringify(c.source_id))) as Json[] : [];
  } catch {
    // Der Modell-Zugang hält jeden Abbruch für gewollt und vermerkt keinen Fehler.
    if (slow.aborted) ctx.log('model_error', { run_id: ctx.runId, wf: USAGE, model, code: 'timeout' });
    return [];
  }
}

export default defineCron({
  scheduleKey: 'learn_scan',
  enableKey: 'learn_context',
  timeoutS: 900,
  async run(ctx) {
    const host = ctx.db.as('host');
    const chat = await host.one<Collected>(COLLECT);
    if (!chat || chat.n === 0) return { messages: 0, proposals: 0 };
    const candidates = await extract(ctx, await modelId(host, 'core', 'learn_context'), prompt(chat));
    // Auch ohne Fund: Dieser Ruf rückt die Marke der gelesenen Nachrichten vor.
    const saved = await ctx.write({ fn: 'agent.fn_record_learn_candidates', role: 'host' }, { candidates, watermarks: chat.watermarks });
    return { messages: chat.n, proposals: Number(saved.new_pending) };
  },
});
