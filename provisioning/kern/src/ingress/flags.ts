// Merker am Ende des Verteiler-Prompts. Schreibweise wörtlich aus dem Knoten „Orchestrator agent“ (packages/core/build/workflows/agent.orchestrator.ps1).
import { codeOf } from '../log.ts';
import type { Json, Queryable, ReadContext } from '../types.ts';
import type { IngressContext, ManifestView } from './types.ts';

interface Pins { open_prompt_agent: string | null; interview_advisor: string | null; paused_advisor: string | null }
interface Step { kind?: string; label?: Json; state?: string; offer?: boolean; example?: Json }

const quoted = (v: Json | undefined): string => `"${String(v ?? '').replace(/[\r\n"]+/g, ' ')}"`;

function stepFlag(s: Step | null): string {
  if (s?.kind !== 'section' && s?.kind !== 'plan') return s?.kind || 'none';
  return `${quoted(s.label)}${s.state === 'first' ? ' (needed first, before the plan)' : s.kind === 'plan' ? ' (the plan)' : ' (setup area)'}`;
}

export async function runtimeFlags(ctx: ReadContext, m: Pick<ManifestView, 'nextStepOrder' | 'planOrder'>): Promise<string> {
  const { chatId, sender, turn } = ctx;
  const host = ctx.db.as('host');
  // Fällt eine Quelle aus, steht dort none, und der Verteiler antwortet trotzdem.
  const read = async <T>(where: string, from: (q: Queryable) => Promise<T | null>): Promise<T | null> => {
    try { return await from(host); } catch (err) {
      ctx.log('ingress_error', { run_id: ctx.runId, where, code: codeOf(err) });
      return null;
    }
  };
  const [pins, who, next, followup] = await Promise.all([
    read('flag_pins', (q) => q.fn<Pins>('core.fn_advisor_pins', { person_id: sender.person_id, role: sender.role, chat_id: chatId })),
    read('flag_sender', (q) => q.fn<IngressContext>('agent.fn_ingress_context', { telegram_user_id: chatId })),
    read('flag_next_step', (q) => q.fn<Step>('core.fn_get_next_step', {
      chat_id: chatId, order: m.nextStepOrder, plan_order: m.planOrder, smalltalk: turn?.smalltalk ?? '', with_example: ctx.task.startsWith('/start') })),
    // Der Eingang hat die Bindung schon verbraucht und ihren Agenten am Update vermerkt.
    turn ? read('flag_followup', (q) => q.one<{ agent: string | null }>("SELECT result->>'agent' AS agent FROM agent.tg_updates WHERE update_id = $1", [turn.update_id])) : null,
  ]);
  return `## Runtime flags
open_prompt_agent: ${pins?.open_prompt_agent || 'none'}
followup_agent: ${followup?.agent || 'none'}
interview_advisor: ${pins?.interview_advisor || 'none'}
paused_advisor: ${pins?.paused_advisor || 'none'}
onboarding_in_progress: ${who?.onboarding_in_progress === true}
Current user: ${who?.sender.full_name || 'unknown'} (${sender.role || 'unknown'})
persona: ${who?.sender.persona || 'neutral'}
user_style: ${who?.user_style || 'neutral'}
daypart: ${who?.daypart || 'day'}
next_step: ${stepFlag(next)}
offer: ${next?.offer === true ? 'yes' : 'no'}
next_example: ${next?.example ? quoted(next.example) : 'none'}`;
}
