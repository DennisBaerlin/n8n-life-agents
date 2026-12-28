// Mitschrift der Modell-Nutzung nach core.llm_usage (Kosten-Bericht). Nur Zahlen, Modell und Kennung, nie Inhalte.
// Gebündelt, damit eine Antwort nie auf die Mitschrift wartet; ein Fehler hier bricht keinen Lauf ab.
import { randomBytes } from 'node:crypto';
import type { Db, JsonObject, Log, ModelErrorCode, Usage } from './types.ts';
import { codeOf } from './log.ts';

// Felder von core.fn_import_llm_usage ohne id und t (setzt der Schreiber).
export interface UsageRow extends Usage { wf: string; model: string; keepalive: boolean; status: number; err: ModelErrorCode | null }

const FLUSH_MS = 1000;
// Obergrenze der Warteschlange, solange die Datenbank weg ist: danach fallen die ältesten Zeilen weg statt der Speicher voll.
const MAX_QUEUED = 5000;

export function emptyUsage(): Usage {
  return { input_tokens: 0, cache_creation_input_tokens: 0, ephemeral_1h_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 0, web_search_requests: 0 };
}

export function makeUsageWriter(deps: { db: Db; log: Log }): { add(row: UsageRow): void; flush(): Promise<void> } {
  const processId = randomBytes(3).toString('hex');
  let seq = 0;
  let queue: JsonObject[] = [];
  let timer: NodeJS.Timeout | null = null;
  let writing: Promise<void> = Promise.resolve();

  async function write(): Promise<void> {
    const rows = queue;
    if (!rows.length) return;
    queue = [];
    try {
      await deps.db.as('host').fn('core.fn_import_llm_usage', { rows });
    } catch (err) {
      // Wiederholen ist gefahrlos: die fn erkennt schon gespeicherte Zeilen an der id.
      queue = [...rows, ...queue].slice(-MAX_QUEUED);
      deps.log('db_error', { where: 'usage', code: codeOf(err), rows: rows.length });
    }
  }
  function flush(): Promise<void> {
    if (timer) { clearTimeout(timer); timer = null; }
    writing = writing.then(write);
    return writing;
  }

  return {
    add(row) {
      const now = new Date();
      seq = (seq + 1) % 1_000_000;
      const { err, ...rest } = row;
      queue.push({ id: `${String(now.getTime()).padStart(13, '0')}-${processId}-${String(seq).padStart(6, '0')}`, t: now.toISOString(), ...rest, ...(err ? { err } : {}) });
      if (!timer) { timer = setTimeout(() => { timer = null; void flush(); }, FLUSH_MS); timer.unref(); }
    },
    flush,
  };
}
