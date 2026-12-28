// Gesprächs-Kopf der Plan-Berater: Stand des Plans, offene Frage und offene Punkte, gerechnet von core.fn_advisor_progress und Nachbarn.
// Zeichengleich mit New-AdvisorConversationRead (scripts/build/lib/build_helpers.ps1), geprüft in core_plan_tools.test.ts. Nie Datum
// oder Uhrzeit von heute: Der Kopf steht im System-Prompt.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { ReadContext } from '../../../../provisioning/kern/src/types.ts';

interface Progress {
  ok?: boolean; mode?: string; phase?: string; rollout_next?: string | null; parts_total?: number; parts_done?: number;
  current?: { n?: number; section_key?: string } | null;
  changes?: { new?: string[]; changed?: string[]; removed?: string[] } | null;
}
interface Row {
  progress: Progress | null;
  open_prompt: { id?: number | string; agent?: string; kind?: string; label?: string } | null;
  // Karte des Beraters, die noch nicht gesendet ist.
  waiting_card?: { id?: number | string; kind?: string; label?: string | null } | null;
  open_points: { id: number | string; text: string }[] | null;
  other_plans: string | null;
  review_block?: string | null;
}

const query = (reviewBlock: boolean): string => `SELECT core.fn_advisor_progress(jsonb_build_object('domain', $1::text, 'chat_id', $2::text)) AS progress,
       core.fn_open_chat_prompt($2) AS open_prompt,
       (SELECT jsonb_build_object('id', c.id, 'kind', c.kind, 'label', c.payload->>'label')
          FROM core.advisors a JOIN agent.chat_prompts c ON c.id = core.fn_chat_prompt_waiting($2, a.advisor_agent) WHERE a.domain = $1) AS waiting_card,
       core.fn_advisor_open_points($1, $2) AS open_points,
       ${reviewBlock ? 'core.fn_advisor_review_block($1, $2) AS review_block,' : ''}
       (SELECT string_agg(DISTINCT p.domain || CASE WHEN p.status = 'draft' THEN ' (draft)' ELSE '' END, ', '
                 ORDER BY p.domain || CASE WHEN p.status = 'draft' THEN ' (draft)' ELSE '' END)
          FROM agent.advisor_plans p JOIN core.advisors a ON a.domain = p.domain
         WHERE p.status IN ('active', 'draft') AND p.domain <> $1 AND core.fn_package_active(a.package)
           AND CASE WHEN p.person_id IS NULL THEN core.fn_sender_sees_household($2)
                    ELSE p.person_id = core.fn_chat_person($2)->>'person_id' END) AS other_plans`;

function lines(r: Row, agent: string): string[] {
  const out: string[] = [];
  const pr = r.progress ?? {};
  if (pr.ok === true) {
    const changed = [...pr.changes?.new ?? [], ...pr.changes?.changed ?? [], ...pr.changes?.removed ?? []].map((topic) => JSON.stringify(topic)).join(', ');
    const where = pr.phase === 'change' ? `small change to the published plan${changed ? ` (${changed})` : ''}`
      : `${pr.current?.n ? `part ${pr.current.n} of ${pr.parts_total || 0} (${pr.current.section_key})` : `all ${pr.parts_total || 0} parts present`} | ${pr.parts_done || 0} done`;
    out.push(`progress: ${where} | mode ${pr.mode} | phase ${pr.phase}${pr.rollout_next ? ` | next ${pr.rollout_next}` : ''}`);
  }
  const op = r.open_prompt;
  if (op?.id && op.agent === agent) out.push(`open_prompt: ${op.kind} ${JSON.stringify(String(op.label || ''))} (${op.id})`);
  const waiting = r.waiting_card;
  if (waiting?.id) out.push(`waiting_card: ${waiting.kind} ${JSON.stringify(String(waiting.label || ''))} (${waiting.id})`);
  if (Array.isArray(r.open_points) && r.open_points.length) out.push(`open_points: ${r.open_points.map((o) => `[${o.id}] ${o.text}`).join('; ')}`);
  if (r.other_plans) out.push(`other_plans: ${r.other_plans}`);
  if (r.review_block) out.push(r.review_block);
  return out;
}

// agent = voller Name (agent.<name>): Die offene Frage eines anderen Agenten steht nie im Kopf. lead = feste Zeilen vor den gelesenen;
// mit ihnen steht die Überschrift immer da, auch nach einem Lesefehler.
export async function conversationHead(ctx: ReadContext, o: { domain: string; agent: string; reviewBlock: boolean; lead: string }): Promise<string> {
  let read: string[] = [];
  try {
    const row = await ctx.db.as('host').one<Row>(query(o.reviewBlock), [o.domain, ctx.chatId]);
    if (row) read = lines(row, o.agent);
  } catch (err) {
    ctx.log('db_error', { where: 'conversation_head', run_id: ctx.runId, code: err instanceof KernError ? err.code : 'internal_error' });
  }
  const all = o.lead ? [o.lead, ...read] : read;
  return all.length ? ['## Conversation context', ...all].join('\n') : '';
}
