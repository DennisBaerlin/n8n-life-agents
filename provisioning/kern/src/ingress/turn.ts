// Was ein Lauf aus dem Eingang für seine Antwort braucht; steht als agent.runs.turn in der Datenbank und überlebt so eine Karte und einen
// Neustart. Schreibt der Eingang beim Start, liest finishTurn am Ende.
import type { Json, JsonObject, Lang } from '../types.ts';

export interface Turn {
  v: 1;
  mode: 'router' | 'command' | 'onboarding' | 'advisor' | 'advisor_net' | 'plain' | 'handoff';
  update_id: number; message_id: number | null; run_at: string; lang: Lang;
  smalltalk: string | null; has_file: boolean;
  // Nächster Einrichtungs-Schritt, Stand vor dem Lauf.
  next: { callback: string; state: string; generation: Json } | null;
  previous: { agent: string; agents: string[]; reply: string } | null;
  // Auftrag des Knopfs, fürs Netz.
  tap_task?: string;
  // tasks = Liste dieses Laufs, der erste Eintrag ist der laufende. ids = alles, was der Tipp beansprucht hat: Am Ende wird frei, was davon
  // noch läuft, auch ein Eintrag, dessen Karte abgebrochen wurde und der darum nicht mehr in tasks steht.
  handoff?: { domain: string; ids: number[]; tasks: JsonObject[] };
  // Zweiter Lauf der Berater-Kette: die Abgabe des ersten (HandSplit aus markers.ts), für den Fall, dass auch das Ziel nicht übernimmt.
  net?: { from: string; sentence: string; cut: boolean; rest: string };
  // Frühere Läufe desselben Tipps: Für den Nutzer ist es eine Anfrage, darum zählt agent.fn_run_saved sie mit.
  earlier?: string[];
}

// Schluss jedes Auftrags, den der Eingang selbst schreibt.
export const replyIn = (lang: Lang): string => ` Reply in the language with ISO code ${lang}.`;
