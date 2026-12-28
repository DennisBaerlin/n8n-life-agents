// Meinungen erfundener Fachleute, verteilt auf zwei Modelle. Zusammenfassen muss der rufende Berater selbst, damit Widerspruch sichtbar bleibt.
// Zwilling von packages/core/build/workflows/tools/expert_panel.ps1.
import { defineReadTool, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { Json, ReadContext } from '../../../../provisioning/kern/src/types.ts';
import { answerText } from '../lib/model_answer.ts';
import { modelId } from '../lib/model_id.ts';

interface Persona { role: string; focus: string }
type Opinion = { role: string; model: string; opinion: string };

function personasOf(parsed: unknown): Persona[] {
  const list: unknown[] = Array.isArray(parsed) ? parsed : parsed ? [parsed] : [];
  return list.map((entry): Persona => {
    if (typeof entry === 'string') return { role: entry, focus: '' };
    const p = (entry ?? {}) as { role?: unknown; focus?: unknown };
    return { role: String(p.role || '').trim(), focus: String(p.focus || '').trim() };
  }).filter((p) => p.role).slice(0, 6);
}

function lanePrompt(personas: readonly Persona[], dossier: string, question: string): string {
  const list = personas.map((p, i) => `${i + 1}. ${p.role}${p.focus ? ` (focus: ${p.focus})` : ''}`).join('\n');
  return `You simulate an INDEPENDENT expert panel. For EACH persona below, write one focused opinion (max 200 words) strictly from that persona's professional perspective. Disagree where the perspective warrants it; do not converge to consensus. Base yourself ONLY on the dossier facts and general professional knowledge.\n\nPERSONAS:\n${list}\n\nDOSSIER (identical facts for all personas):\n${dossier || '(none provided)'}\n\nQUESTION:\n${question}\n\nReturn ONLY a JSON array, no prose: [{"role":"<persona role>","opinion":"<their opinion>"}]`;
}

// Kein lesbares JSON: Der ganze Text zählt als Meinung der ersten Person, so geht auch eine abgeschnittene Antwort nicht verloren.
function opinionsOf(text: string, personas: readonly Persona[], model: string): Opinion[] {
  try {
    const entries: unknown = JSON.parse(/\[[\s\S]*\]/.exec(text)?.[0] ?? text);
    if (!Array.isArray(entries)) throw new TypeError('no list');
    return (entries as ({ role?: unknown; opinion?: unknown } | null)[]).filter((o) => o?.opinion)
      .map((o, i) => ({ role: String(o!.role || personas[i]?.role || 'expert'), model, opinion: String(o!.opinion).slice(0, 2500) }));
  } catch {
    return text ? [{ role: personas[0]!.role, model, opinion: text.slice(0, 2500) }] : [];
  }
}

// Fällt eine Seite aus, zählt die andere; nur ein abgebrochener Lauf beendet beide.
async function orNull<T>(ctx: ReadContext, work: Promise<T>): Promise<T | null> {
  try { return await work; } catch (err) {
    if (ctx.signal.aborted || !(err instanceof KernError)) throw err;
    ctx.log('tool_error', { run_id: ctx.runId, tool: 'core:expert_panel', code: err.code });
    return null;
  }
}

export default defineReadTool({
  description: 'Convene an independent expert panel: 2 to 6 personas you define, distributed over two model families, each giving a focused opinion. Pass personas as a JSON array string: [{"role":"...","focus":"..."}]. Returns {role, model, opinion}[] - synthesize yourself and surface disagreements explicitly.',
  fields: {
    question: { type: 'string', required: true, description: 'The decision question the panel should answer' },
    dossier: { type: 'string', required: true, description: 'All relevant facts compiled ONCE for all personas' },
    personas: { type: 'string', required: true, description: 'JSON array string of 2-6 personas, each {role, focus}' },
  },
  async run(input, ctx): Promise<Json> {
    let parsed: unknown;
    try { parsed = JSON.parse(input.personas); } catch { return { ok: false, error: `personas is not valid JSON: ${input.personas.slice(0, 120)}` }; }
    const personas = personasOf(parsed);
    if (!personas.length) return { ok: false, error: 'No personas given. Pass personas as a JSON array like [{"role":"tax advisor","focus":"German capital gains tax"}].' };
    const question = input.question.trim();
    if (!question) return { ok: false, error: 'question must be non-empty.' };

    const host = ctx.db.as('host');
    const models = await Promise.all(['panel_a', 'panel_b'].map((key) => orNull(ctx, modelId(host, 'core', key))));
    const lanes = await Promise.all(models.map(async (model, lane): Promise<Opinion[]> => {
      const own = personas.filter((_, i) => i % 2 === lane);
      if (!own.length || model === null) return [];
      const reply = await orNull(ctx, ctx.model.create({
        usageName: 'agent.tool_expert_panel', model, system: '', messages: [{ role: 'user', content: lanePrompt(own, input.dossier.trim(), question) }],
        maxTokens: 16_000, effort: 'high', signal: ctx.signal,
      }));
      return reply ? opinionsOf(answerText(reply).text, own, model) : [];
    }));
    const opinions = lanes.flat();
    if (!opinions.length) return { ok: false, error: 'Both panel lanes failed - no expert opinions available. Proceed with your own analysis and tell the user the panel was unavailable.' };
    const source = models[0] !== models[1] ? 'two different models' : 'the same model in two independent runs';
    return { ok: true, opinions, note: `Independent opinions from ${source}. Synthesize yourself and surface disagreements explicitly - do not average them away.` };
  },
});
