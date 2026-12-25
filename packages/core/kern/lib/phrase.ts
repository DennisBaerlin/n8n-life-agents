// Fertigen Bericht eines Zeitplans vom Modell freundlicher formulieren lassen. Zwilling von New-AdvisorPhrasingTail
// (scripts/build/lib/build_helpers.ps1).
import type { CronContext } from '../../../../provisioning/kern/src/types.ts';
import { answerText } from './model_answer.ts';

// prompt = Anweisung, darin schon die Sprache des Empfängers; der fertige Text (fallback) hängt direkt dahinter. model kommt aus modelId, bevor
// der Zeitplan seinen Merker setzt: Sonst gälte bei fehlender Einstellung etwas als gemeldet, das niemand bekam. Aus demselben Grund wirft hier
// nur ein abgebrochener Lauf. Eine abgeschnittene oder verweigerte Antwort ersetzt den Bericht nicht: Ihr fehlten Zahlen.
export async function rephrase(ctx: CronContext, o: { usageName: string; model: string; prompt: string; fallback: string }): Promise<string> {
  try {
    const answer = answerText(await ctx.model.create({
      usageName: o.usageName, model: o.model, system: '', messages: [{ role: 'user', content: o.prompt + o.fallback }], maxTokens: 16_000, effort: 'low', signal: ctx.signal,
    }));
    return answer.ok ? answer.text : o.fallback;
  } catch (err) {
    if (ctx.signal.aborted) throw err;
    return o.fallback;
  }
}
