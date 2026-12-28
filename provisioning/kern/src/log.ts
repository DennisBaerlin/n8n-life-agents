// Protokoll des Kerns: eine JSON-Zeile je Ereignis. Hinein gehören nur Kennungen, Zahlen und feste Codes (LogFields).
import { KernError } from './types.ts';
import type { Log, LogFields } from './types.ts';

const MAX_TEXT = 200;

// Langer Text ist fast immer Inhalt (Nachricht, Datenbank-Fehler), nie eine Kennung: ganz ersetzen statt kürzen.
function clean(value: unknown): LogFields[string] {
  if (typeof value === 'string') return value.length > MAX_TEXT ? 'too_long' : value;
  if (value === null || value === undefined || typeof value === 'boolean') return value;
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  return 'not_a_scalar';
}

export function makeLog(write: (line: string) => void = (line) => { process.stdout.write(`${line}\n`); }): Log {
  return (event, fields = {}) => {
    const row: LogFields = { t: new Date().toISOString(), event };
    for (const [key, value] of Object.entries(fields)) if (key !== 't' && key !== 'event') row[key] = clean(value);
    write(JSON.stringify(row));
  };
}

// Fester Kurzname eines Fehlers für Protokoll, agent.runs.error_code und Alarm. Der Text einer fremden Ausnahme verlässt den Prozess nie.
export function codeOf(err: unknown): string {
  return err instanceof KernError && /^[a-z][a-z0-9_]{1,63}$/.test(err.code) ? err.code : 'internal_error';
}
