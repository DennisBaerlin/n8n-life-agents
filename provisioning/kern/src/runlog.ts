// Lauf-Protokoll: dünne Hülle um agent.fn_run_start, fn_run_step und fn_run_finish. Jede Methode ist eine Anweisung; Regeln und
// Reihenfolge prüft die Datenbank.
import { isPlainObject } from './check_input.ts';
import type { Turn } from './ingress/turn.ts';
import type { Db, Deliver, Json, JsonObject, RunKind, Sender, StepKind, ToolRefusal, Usage } from './types.ts';

// write_finished fehlt mit Absicht: Den Schritt schreibt nur core.fn_run_write_finished in der Transaktion des Schreibvorgangs.
export interface RunStep { kind: Exclude<StepKind, 'write_finished'>; name?: string; ref?: string; ok?: boolean; code?: string; ms?: number; usage?: Usage; content?: Json }
export interface RunLog { readonly runId: string; step(s: RunStep): Promise<number>; finish(state: 'done' | 'failed' | 'expired', o: { output?: string; code?: string }): Promise<void> }

// Was von einem Ergebnis im Schritt steht; confidential siehe ToolBase in types.ts.
export function stepContent(r: Json, confidential: boolean | undefined): Json {
  if (!confidential) return r;
  const { ok, code, error } = isPlainObject(r) ? r : {};
  // Manche Werkzeuge nennen ihre feste Kennung error; ein Satz dort könnte Inhalt tragen.
  const known = typeof code === 'string' && code ? code : typeof error === 'string' && /^[a-z_]+$/.test(error) ? error : null;
  return { ok: ok !== false, ...(known ? { code: known } : {}) };
}

// Was agent.fn_run_saved meldet, als Satz an den Nutzer; bei none sagt der Aufrufer selbst etwas. Gleiche Zuordnung: agent.fn_run_answer.
export const SAVED_TEXT: Readonly<Record<string, string>> = { all: 'core.run.interrupted_saved', partly: 'core.run.interrupted_partly', unclear: 'core.run.interrupted_unclear' };

// existing: Die Zeile zu dieser run_id gab es schon. fresh: An ihr ist noch kein Schritt vermerkt.
export async function startRun(db: Db, p: { kind: RunKind; name: string; chat_id?: string; task?: string; parent_run_id?: string; deliver?: Deliver; run_id?: string; turn?: Turn; update_id?: number }): Promise<{ log: RunLog; depth: number; sender: Sender | null; existing: boolean; fresh: boolean } | ToolRefusal> {
  const r = await db.as('host').fn<{ ok: boolean; reason?: string; run_id: string; depth: number; sender: Sender | null; existing: boolean; fresh: boolean }>('agent.fn_run_start', { ...p, turn: p.turn && { ...p.turn } });
  if (!r.ok) return { ok: false, error: r.reason ?? 'run_refused' };
  return { log: openRun(db, r.run_id), depth: r.depth, sender: r.sender, existing: r.existing, fresh: r.fresh };
}

// Der Owner kann ein Konto trennen, während der Lauf auf eine Karte wartet: true = der Chat gehört nicht mehr der Person, die ihn begann.
// Fremde und Test-Chats hatten nie eine.
export async function senderLeft(db: Db, runId: string): Promise<boolean> {
  const row = await db.as('host').one<{ gone: boolean }>(
    "SELECT person_id IS NOT NULL AND person_id IS DISTINCT FROM agent.fn_run_sender(chat_id)->>'person_id' AS gone FROM agent.runs WHERE run_id = $1", [runId]);
  return row?.gone === true;
}

export function openRun(db: Db, runId: string): RunLog {
  const host = db.as('host');
  return {
    runId,
    async step({ usage, ...s }) {
      const tokens: JsonObject = usage ? {
        input_tokens: usage.input_tokens, cache_write_tokens: usage.cache_creation_input_tokens,
        cache_read_tokens: usage.cache_read_input_tokens, output_tokens: usage.output_tokens,
      } : {};
      return (await host.fn<{ seq: number }>('agent.fn_run_step', { run_id: runId, ...s, ...tokens })).seq;
    },
    // ok:false (not_running) heißt: Neustart oder Ablauf hat den Lauf schon beendet; dessen Stand gilt.
    async finish(state, o) {
      try { await host.fn('agent.fn_run_finish', { run_id: runId, state, output: o.output, error_code: o.code }); } catch (err) {
        // Nur die Bestätigung ging verloren: Der Lauf ist beendet, und die Antwort muss noch hinaus.
        const now = await host.fn<{ run?: { state: string } }>('agent.fn_run_get', { run_id: runId }).catch(() => null);
        if (now?.run?.state !== state) throw err;
      }
    },
  };
}
