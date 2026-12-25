// System-Prompt eines Agenten aus agent.core_contexts. Die Abfrage ist wörtlich die von
// packages/core/build/workflows/agent.tool_load_context.ps1 (Reihenfolge und Sichtbarkeit dort erklärt); prompt.test.ts vergleicht beide.
import type { AgentDef, ReadContext } from './types.ts';

export const LOAD_CONTEXT_SQL = `WITH static_docs AS (
  SELECT string_agg(content, E'\\n\\n---\\n\\n'
                    ORDER BY CASE
                                WHEN name = 'global_instructions' THEN 1
                                WHEN agent_name = NULLIF(($1::jsonb)->>'audience', '') THEN 2
                                WHEN agent_name IS NOT NULL THEN 3
                                ELSE 4 END,
                             name) AS static_part
    FROM agent.core_contexts
   WHERE load_strategy = 'static'
     AND (agent_name = (($1::jsonb)->>'agent_name') OR agent_name = NULLIF(($1::jsonb)->>'audience', '') OR agent_name IS NULL)
),
manifest AS (
  SELECT E'\\n\\n# Available lazy contexts (load via \`load_context\` tool by name)\\n\\n'
       || string_agg('- **' || name || '**: ' || description, E'\\n' ORDER BY name) AS manifest_part
    FROM agent.core_contexts
   WHERE load_strategy = 'lazy'
     AND (agent_name = (($1::jsonb)->>'agent_name') OR agent_name = NULLIF(($1::jsonb)->>'audience', '') OR agent_name IS NULL)
     AND NOT agent.fn_is_per_user_row(name)
)
SELECT COALESCE((SELECT static_part FROM static_docs), '')
    || CASE WHEN (($1::jsonb)->>'include_manifest') = 'false' THEN '' ELSE COALESCE((SELECT manifest_part FROM manifest), '') END AS system_prompt;`;

// Der wechselnde Teil steht immer am Ende: Alles davor bleibt byte-gleich und trifft den Zwischenspeicher des Anbieters.
export async function buildSystem(def: AgentDef, ctx: ReadContext): Promise<string> {
  const row = await ctx.db.as('host').one<{ system_prompt: string }>(LOAD_CONTEXT_SQL, [JSON.stringify({
    agent_name: def.context.agentName, include_manifest: String(def.context.manifest), audience: def.context.audience ?? '',
  })]);
  const base = row?.system_prompt ?? '';
  const tail = (await def.promptTail?.(ctx))?.trim();
  return tail ? `${base}\n\n${tail}` : base;
}
