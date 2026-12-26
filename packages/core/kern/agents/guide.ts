// Einrichtung des Haushalts und Hilfe zum Bot. Zwilling von packages/core/build/workflows/agent.guide.ps1.
import { defineAgent, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { Json, ReadContext } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';

// Ohne Haushalts-Sicht nennt persons nur Vorname und Rolle.
const HOUSEHOLD = `SELECT core.fn_sender_sees_household(p->>'chat_id') AS sees, core.fn_get_next_step(p) AS step,
       agent.fn_resolve_sender(CASE WHEN p->>'chat_id' ~ '^[0-9]{1,18}$' THEN (p->>'chat_id')::bigint END) AS sender,
       COALESCE((SELECT status FROM agent.guide_onboarding_state WHERE section_key = 'household'), 'unknown') AS household_status,
       COALESCE((SELECT string_agg(CASE WHEN core.fn_sender_sees_household(p->>'chat_id')
                   THEN format('- %s %s (person_id %s; role %s; birth date %s%s)', pp->>'first_name', pp->>'last_name', pp->>'person_id', pp->>'role',
                               CASE WHEN NULLIF(pp->>'birth_date', '') IS NULL THEN 'missing' ELSE 'stored' END,
                               COALESCE('; also stored: ' || (SELECT string_agg(k, ', ' ORDER BY k) FROM jsonb_object_keys(pp) AS k
                                 WHERE k NOT IN ('person_id', 'first_name', 'last_name', 'role', 'birth_date', 'as_of', 'telegram_user_id', 'aliases')), ''))
                   ELSE format('- %s (role %s)', pp->>'first_name', pp->>'role') END, E'\\n' ORDER BY x.ord)
                   FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) WITH ORDINALITY AS x(pp, ord)
                  WHERE c.name = 'family'), '') AS persons
  FROM (SELECT $1::jsonb AS p) q`;

interface Row {
  sees: boolean | null; household_status: string | null; persons: string;
  step: { kind?: string; label?: string; state?: string; offer?: boolean; example?: string | null } | null;
  sender: { found?: boolean; first_name?: string; role?: string } | null;
}

const oneLine = (v: Json | undefined): string => String(v ?? '').replace(/[\r\n"]+/g, ' ');

function nextStep(step: NonNullable<Row['step']>, role: string | undefined): string {
  if (step.kind !== 'section' && step.kind !== 'plan') return step.kind || 'none';
  const what = step.state === 'first' ? 'needed first, before the plan' : step.kind === 'plan' ? 'the plan' : role === 'owner' ? 'setup area' : 'own setup area, not related to any plan';
  return `"${oneLine(step.label)}" (${what})`;
}

function blocks({ sees, household_status, persons, step, sender }: Row): string[] {
  const out: string[] = [];
  if (household_status) {
    out.push(`## Household so far (from the installation and earlier onboarding - authoritative)\n${persons
      ? `${persons}\nDo NOT ask again for the name or birth date of anyone listed here - confirm briefly instead (e.g. Dich kenne ich schon aus der Installation). Ask only for what is still missing (e.g. partner, children, employment).`
      : 'No household members stored yet.'}\nHousehold onboarding status: ${household_status}`);
  }
  if (sender?.found === true) {
    out.push(['## Who is writing and the next step (from the system - authoritative)', `Current user: ${oneLine(sender.first_name || 'unknown')} (role ${sender.role || 'unknown'})`,
      `sees_household: ${sees === true ? 'yes' : 'no'}`, `next_step: ${nextStep(step ?? {}, sender.role)}`, `offer: ${step?.offer === true ? 'yes' : 'no'}`,
      `next_example: ${step?.example ? `"${oneLine(step.example)}"` : 'none'}`].join('\n'));
  }
  return out;
}

async function household(ctx: ReadContext): Promise<string[]> {
  const { stepOrder, planOrder } = packageKnowledge();
  try {
    // Nicht core_ro: Der Rolle fehlt core.fn_get_next_step, dort wählte das Modell die chat_id selbst.
    const row = await ctx.db.as('host').one<Row>(HOUSEHOLD, [JSON.stringify({ chat_id: ctx.chatId, order: stepOrder, plan_order: planOrder, with_example: true })]);
    return row ? blocks(row) : [];
  } catch (err) {
    ctx.log('db_error', { where: 'guide_household', run_id: ctx.runId, code: err instanceof KernError ? err.code : 'internal_error' });
    return [];
  }
}

export default defineAgent({
  name: 'guide',
  usageName: 'agent.guide',
  model: { configKey: 'guide', effort: 'medium', maxTokens: 16000 },
  maxIterations: 12,
  memory: { name: 'guide', turns: 15 },
  gates: { packageActive: false, coreOnboarding: false },
  context: { agentName: 'guide', manifest: true },
  // Jedes Ziel der Übergabe lehnte ein Kind ab, deshalb sieht es keins. core_ro liest alle Pakete, deshalb bekommt es keine freie Abfrage.
  noHousehold: { tools: ['load_context'], maxIterations: 6 },
  async promptTail(ctx) {
    return [...await household(ctx), ...(ctx.household ? [packageKnowledge().handoverTargets('guide')] : [])].join('\n\n');
  },
  tools: [
    {
      use: 'core:postgres_select', as: 'postgres_select',
      description: 'Run read-only SELECT queries (role core_ro: in the schemas `agent` and `core` only an allowlist of tables is readable - a permission error means the table is not readable for you, do not retry it; the schema of every installed package is readable). Use it to check which package areas still need onboarding (SELECT core.fn_onboarding_pending_packages()) and to look up details before capturing (dedup). The household onboarding status and the stored household members are already in your system prompt (Household so far). Views are narrow: SELECT * if unsure of columns. On a query error you receive it back - correct and retry. No write access.',
    },
    {
      use: 'core:load_context', as: 'load_context',
      description: 'Fetch the full content of a lazy context document by name (see manifest in your system prompt). Load `family` for the full household facts and prose (the member list is already in your prompt); load `capabilities_catalog` for the feature overview incl. the section of functions that can still be added on the server.',
      fieldHints: { context_name: 'Name of the lazy context document to load (e.g. family, capabilities_catalog)' },
    },
    { use: 'core:set_context_facts', as: 'tool_set_household_facts' },
    { use: 'core:set_onboarding_section' },
    { use: 'core:invite_household_member' },
  ],
});
