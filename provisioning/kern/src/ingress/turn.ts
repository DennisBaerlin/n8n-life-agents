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
  // Was nach diesem Lauf noch einzutragen ist.
  handoff?: { domain: string; tasks: JsonObject[] };
  // Zweiter Lauf der Berater-Kette: wer abgab und mit welchem Satz.
  net?: { from: string; sentence: string };
}
