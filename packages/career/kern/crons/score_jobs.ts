// Werktägliche Stellen-Suche je Person: holen, von Claude bewerten lassen, alles speichern, die besten schicken.
// Zwilling von packages/career/build/workflows/cron.score_jobs.ps1.
import { defineCron, KernError, type CronContext } from '../../../../provisioning/kern/src/types.ts';
import { answerText, stripFences } from '../../../core/kern/lib/model_answer.ts';
import { modelId } from '../../../core/kern/lib/model_id.ts';
import { JOB_CARD_KEYS, jobCard, type JobCard } from '../lib/job_card.ts';
import { fetchPostings, type Posting, type Search } from '../lib/job_sources.ts';

const PERSONS = `SELECT
  p.person_id,
  agent.fn_person_chat_id(p.person_id) AS chat_id,
  agent.fn_ui_texts_for(jsonb_build_object('chat_id', agent.fn_person_chat_id(p.person_id)))->>'language_label' AS language_label,
  (SELECT metadata->'facts' FROM agent.core_contexts WHERE name = 'career_planning__'    || p.person_id) AS planning,
  career.fn_job_search_employment((SELECT metadata->'facts' FROM agent.core_contexts WHERE name = 'career_planning__' || p.person_id)) AS employment_filter,
  career.fn_render_career_profile('career_profile__' || p.person_id) AS profile,
  (SELECT metadata->'facts'->'skills' FROM agent.core_contexts WHERE name = 'career_profile__' || p.person_id) AS profile_skills,
  career.fn_render_career_preferences('career_preferences__' || p.person_id) AS preferences,
  core.fn_config_require('career','career','job_score_threshold')::int AS threshold,
  core.fn_config_require('career','career','job_max_per_run')::int      AS max_per_run,
  jsonb_build_object(
    'bundesagentur', core.fn_config_require('career','career','job_source_bundesagentur') = 'true',
    'adzuna',        core.fn_config_require('career','career','job_source_adzuna')        = 'true',
    'jsearch',       core.fn_config_require('career','career','job_source_jsearch')       = 'true'
  ) AS sources_enabled,
  COALESCE(
    (SELECT jsonb_object_agg(source, ids)
     FROM (SELECT source, array_agg(external_id) AS ids
           FROM career.job_matches
           WHERE external_id IS NOT NULL AND person_id = p.person_id
             AND NOT (score IS NULL AND source <> 'forwarded' AND created_at > now() - interval '7 days')
           GROUP BY source) s),
    '{}'::jsonb) AS known
FROM agent.fn_context_persons('career_planning') p
WHERE agent.fn_person_chat_id(p.person_id) IS NOT NULL
  AND core.fn_reminder_allowed('score_jobs', p.person_id)`;

const SYSTEM = 'You rate how well each job posting fits a candidate, for a job-change copilot. For EACH posting output an integer score from 1 to 4 (1 = poor fit, 2 = weak, 3 = good, 4 = excellent) and ONE short reasoning sentence, written in the language named in the user message (the candidate language). Weigh: the candidate current role, skills and experience (profile); the target roles, industries and locations (planning); and the learned likes/dislikes (preferences) - a disliked aspect or industry lowers the score, a preferred aspect raises it. Return one entry per posting in scores, using the exact integer index i of each posting.';
const SCHEMA = {
  type: 'object', required: ['scores'], additionalProperties: false,
  properties: { scores: { type: 'array', items: {
    type: 'object', required: ['i', 'score', 'reasoning'], additionalProperties: false,
    properties: { i: { type: 'integer' }, score: { type: 'integer' }, reasoning: { type: 'string' } },
  } } },
};

interface Person extends Search {
  person_id: string; chat_id: string | number; language_label: string | null;
  profile: string | null; profile_skills: unknown; preferences: string | null; threshold: number; max_per_run: number;
}
type Scored = Posting & { i: number; score: number | null; reasoning: string | null };

async function rate(ctx: CronContext, model: string, p: Person, postings: Posting[]): Promise<Scored[]> {
  const listed = postings.map((x, i) => ({ i, ...x }));
  const content = `Candidate profile:\n${p.profile || 'not captured'}\nAll skills (name, level, since): ${JSON.stringify(p.profile_skills ?? [])}`
    + `\nTarget roles, industries and locations (planning): ${JSON.stringify(p.planning)}\nLearned preferences (likes/dislikes from feedback):\n${p.preferences || 'none'}`
    + `\nJob postings to score (each has an index i): ${JSON.stringify(listed)}\nCandidate language for the reasoning sentences: ${p.language_label || 'en'}\nScore each posting now.`;
  const byIndex = new Map<string, { score?: unknown; reasoning?: unknown }>();
  try {
    const answer = answerText(await ctx.model.create({
      usageName: 'agent.career.cron_score_jobs', model, system: SYSTEM, maxTokens: 16_000, effort: 'low', noThinking: true, outputSchema: SCHEMA,
      messages: [{ role: 'user', content }], signal: AbortSignal.any([ctx.signal, AbortSignal.timeout(120_000)]),
    }));
    if (answer.ok) {
      const scores = (JSON.parse(stripFences(answer.text)) as { scores?: unknown }).scores;
      for (const s of Array.isArray(scores) ? scores : []) if (s?.i != null) byIndex.set(String(s.i), s);
    }
  } catch {
    // Ohne Bewertung wird trotzdem gespeichert; der nächste Lauf bewertet nach.
    ctx.signal.throwIfAborted();
  }
  return listed.map((x) => {
    const s = byIndex.get(String(x.i));
    const score = Number(s?.score);
    return { ...x, score: score >= 1 && score <= 4 ? Math.round(score) : null, reasoning: s?.reasoning ? String(s.reasoning) : null };
  });
}

// Die besten ab der Schwelle und eine darunter als Blick über den Tellerrand.
export function choose(scored: readonly { i: number; score: number | null }[], threshold: number, max: number): { shown: Set<number>; stretch: number | null } {
  const rated = scored.filter((s) => s.score !== null).sort((a, b) => b.score! - a.score!);
  const stretch = rated.find((s) => s.score! < threshold)?.i ?? null;
  const shown = new Set(rated.filter((s) => s.score! >= threshold).slice(0, max).map((s) => s.i));
  if (stretch !== null) shown.add(stretch);
  return { shown, stretch };
}

export default defineCron({
  scheduleKey: 'score_jobs',
  enableKey: 'score_jobs',
  // Je Person höchstens gut zwei Minuten Holen, 120 s Bewerten, dazu Speichern und Senden.
  timeoutS: 1800,
  async run(ctx) {
    const persons = await ctx.db.as('host').many<Person>(PERSONS);
    const n = { persons: persons.length, postings: 0, unrated: 0, cards: 0 };
    if (!persons.length) return n;
    const model = await modelId(ctx.db.as('host'), 'career', 'job_scorer');
    const keys = { adzunaId: ctx.secret('ADZUNA_APP_ID'), adzunaKey: ctx.secret('ADZUNA_APP_KEY'), jsearchKey: ctx.secret('JSEARCH_API_KEY') };
    let failure: unknown = null;
    // Eine umgebaute Börse meldet erst, wenn sonst nichts scheiterte: Gemeldet wird nur ein Code je Lauf.
    const seen = new Set<string>();
    const rebuilt = (source: string): void => {
      const code = `job_answer_${source}`;
      if (!seen.has(code)) ctx.log('tool_error', { run_id: ctx.runId, tool: 'career:score_jobs', code });
      seen.add(code);
    };
    for (const p of persons) {
      try {
        if (!Array.isArray(p.planning?.target_roles) || !p.planning.target_roles.length) continue;
        const postings = await fetchPostings({ http: ctx.http, signal: ctx.signal, rebuilt }, p, keys);
        if (!postings.length) continue;
        const scored = await rate(ctx, model, p, postings);
        const { shown, stretch } = choose(scored, Number(p.threshold), Number(p.max_per_run));
        n.postings += scored.length;
        n.unrated += scored.filter((s) => s.score === null).length;
        const cards: JobCard[] = [];
        for (const s of scored) {
          const r = await ctx.write({ fn: 'career.fn_record_job_match', role: 'host' }, {
            source: s.source, board: s.board, external_id: s.external_id, person_id: p.person_id, title: s.title, employer: s.employer, location: s.location,
            url: s.url, score: s.score, score_reasoning: s.reasoning, is_serendipity: s.i === stretch, raw: s.raw,
          });
          if (r.ok === true && shown.has(s.i)) cards.push({ ...s, id: Number(r.job_match_id), stretch: s.i === stretch, score: s.score! });
        }
        if (!cards.length) continue;
        const chatId = String(p.chat_id);
        const texts = await ctx.texts({ chatId, keys: JOB_CARD_KEYS });
        for (const card of cards) {
          const { text, buttons } = jobCard(texts, card);
          await ctx.tg.sendText(chatId, text, { buttons });
          n.cards++;
        }
      } catch (err) {
        // Der Fehler einer Person kostet die übrigen nichts; gemeldet wird am Ende der erste.
        if (ctx.signal.aborted || (err instanceof KernError && err.code === 'write_unknown')) throw err;
        failure ??= err;
      }
    }
    if (failure) throw failure;
    for (const code of seen) throw new KernError('run', code);
    return n;
  },
});
