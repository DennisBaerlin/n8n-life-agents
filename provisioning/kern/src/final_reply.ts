// Fertige Antwort statt Modell-Text. Ein Werkzeug, dessen Ergebnis schon alles sagt, liefert final_reply: '' = die Karte im Chat genügt,
// sonst der fertige Satz; null oder kein Feld = das Modell antwortet. Prompt-Regeln allein halten nur meistens. Im Zweifel bleibt der
// Modell-Text: lieber zu viel als eine verlorene Antwort. Zwilling von Get-FinalReplyJs in scripts/build/lib/agent_routing.ps1.
import { splitHandover } from './ingress/markers.ts';
import type { JsonObject, StepNote } from './types.ts';

const QUESTION = /[?？]/;

// Nur was der Nutzer schrieb: Hinter seiner Nachricht hängt der Verteiler Systemtext an, das Abgabe-Netz stellt ihn davor.
const saidBy = (task: string): string => task.split('\n\n[System context, not written by the user')[0]!.split('User message (verbatim):').pop()!;

function read({ tool, input, result, ok }: StepNote) {
  const j = ((Array.isArray(result) ? result[0] : result) ?? {}) as JsonObject;
  const failed = j.ok === false;
  return {
    tool, input: JSON.stringify(input), open: j.question_open === true,
    text: ok && !failed && !j.error && typeof j.final_reply === 'string' ? j.final_reply.trim() : null,
    // Stiller Fehlversuch, den der Berater selbst behebt; bei handoff_* muss er den Nutzer fragen (advisor_conversation.md).
    retry: failed && !/handoff_/.test(`${String(j.code ?? '')}${String(j.error ?? '')}`),
  };
}

export function finalReply(raw: string, task: string, notes: readonly StepNote[], o: { emptyOk: boolean; specialists: readonly string[] }): string {
  const steps = notes.map(read);
  const first = steps.findIndex((s) => s.text !== null);
  const said = saidBy(task);
  if (first < 0 || QUESTION.test(said) || splitHandover(raw, o.specialists).hand) return raw;
  const ready = steps.slice(first);
  if (ready.some((s) => s.text === null)) return raw;
  const text = ready.map((s) => s.text).filter(Boolean).join('\n');
  // Das Ergebnis eines Schreib-Werkzeugs davor (abgelehnt, abgebrochen, unlesbar) kennt nur der Modell-Text.
  if (steps.slice(0, first).some((s) => /^tool_(?!list_|get_)/.test(s.tool) && !(s.retry && !text && s.tool === steps[first]!.tool))) return raw;
  if (!text) return o.emptyOk ? '' : raw;
  // Eine geschickte Datei ohne Buchung: Was mit ihr ist, sagt nur das Modell.
  if ([...said.matchAll(/\[attachment file_id=([^\s\]]+)/g)].some(([, id]) => !ready.some((s) => s.input.includes(id!)))) return raw;
  if (!raw.trim()) return text;
  // Von einer Rückfrage bleibt der letzte eigene Absatz. Ist laut Werkzeug etwas zu fragen und fehlt das Fragezeichen, bleibt der ganze Text.
  const paragraphs = raw.trim().split(/\n\s*\n/);
  const question = paragraphs.length > 1 && QUESTION.test(paragraphs.at(-1)!) ? paragraphs.pop()! : '';
  if (QUESTION.test(paragraphs.join('\n')) || (!question && ready.some((s) => s.open))) return raw;
  return question ? `${text}\n\n${question}` : text;
}
