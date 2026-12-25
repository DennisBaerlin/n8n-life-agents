// Frei-SQL-Lesewerkzeug postgres_select, je Paket mit eigener Rolle und Beschreibung. Zwilling von New-PostgresSelectToolNode
// (scripts/build/lib/build_helpers.ps1).
import { defineReadTool, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { ReadToolDef, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';

const MAX_ROWS = 200;
// Verbindung, Anmeldung, Abschaltung: Das kann keine andere Abfrage beheben.
const NOT_THE_QUERY = /^db_(08|28|57p|3d000|53300|unreachable|closed)/;

// Meldung der Datenbank für das Modell, damit es Abfrage oder Namen berichtigt; sie gehört nie ins Protokoll. Nur für Lese-Rollen: Bei einem
// Schreibvorgang stünde die abgelehnte Zeile darin. Alles andere fliegt weiter und erreicht so den Owner.
export function readRefusal(err: unknown): ToolRefusal {
  if (!(err instanceof KernError) || err.kind !== 'db' || NOT_THE_QUERY.test(err.code) || !(err.cause instanceof Error)) throw err;
  return { ok: false, error: err.cause.message };
}

export function postgresSelect(o: { role: `${string}_ro`; description: string }): ReadToolDef {
  return defineReadTool({
    role: o.role,
    description: o.description,
    fields: { query: { type: 'string', required: true, description: 'A read-only PostgreSQL SELECT statement' } },
    async run(input, ctx) {
      const query = input.query.trim();
      if (!query) return { ok: false, error: 'The query argument is missing - call postgres_select again with one read-only SELECT statement in query.' };
      try {
        const rows = await ctx.db.freeSql(o.role, query, { maxRows: MAX_ROWS + 1 });
        if (rows.length <= MAX_ROWS) return rows;
        // Ohne den Hinweis zöge das Modell Schlüsse aus einem abgeschnittenen Ergebnis.
        return { rows: rows.slice(0, MAX_ROWS), truncated: true, note: `Only the first ${MAX_ROWS} rows are shown - narrow the query or aggregate in SQL.` };
      } catch (err) { return readRefusal(err); }
    },
  });
}
