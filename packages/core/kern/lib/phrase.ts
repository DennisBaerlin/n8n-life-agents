// Fertigen Bericht eines Zeitplans vom Modell freundlicher formulieren lassen. Zwilling von New-AdvisorPhrasingTail
// (scripts/build/lib/build_helpers.ps1).
import type { CronContext } from '../../../../provisioning/kern/src/types.ts';
import { answerText } from './model_answer.ts';

// Deutlich unter timeoutS jedes rufenden Zeitplans: Hinge das Modell bis zu dessen Abbruch, ginge auch der fertige Text nicht mehr hinaus.
const TIMEOUT_MS = 120_000;

// prompt = Anweisung, darin schon die Sprache des Empfängers; der fertige Text (fallback) hängt direkt dahinter. model kommt aus modelId, bevor
// der Zeitplan seinen Merker setzt: Sonst gälte bei fehlender Einstellung etwas als gemeldet, das niemand bekam. Aus demselben Grund wirft hier
// nur ein abgebrochener Lauf. Eine abgeschnittene oder verweigerte Antwort ersetzt den Bericht nicht: Ihr fehlten Zahlen.
export async function rephrase(ctx: CronContext, o: { usageName: string; model: string; prompt: string; fallback: string }): Promise<string> {
  const slow = AbortSignal.timeout(TIMEOUT_MS);
  try {
    const answer = answerText(await ctx.model.create({
      usageName: o.usageName, model: o.model, system: '', messages: [{ role: 'user', content: o.prompt + o.fallback }], maxTokens: 16_000, effort: 'low',
      signal: AbortSignal.any([ctx.signal, slow]),
    }));
    return answer.ok ? answer.text : o.fallback;
  } catch (err) {
    if (ctx.signal.aborted) throw err;
    // Der Modell-Zugang hält jeden Abbruch für gewollt und vermerkt keinen Fehler.
    if (slow.aborted) ctx.log('model_error', { run_id: ctx.runId, wf: o.usageName, model: o.model, code: 'timeout' });
    return o.fallback;
  }
}
