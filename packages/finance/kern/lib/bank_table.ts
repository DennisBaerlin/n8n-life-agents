// Export-Datei einer Bank als Raster aus Text-Zellen. Zwilling von packages/finance/build/workflows/bank_export_table.ps1. Was die Spalten
// bedeuten, weiß nur die Datenbank; die Kopfzeile bleibt darum stehen.
import type { JsonObject, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';
import { readTableFile } from '../../../core/kern/lib/telegram_files.ts';

const MAX_ROWS = 20_000;
const refuse = (code: string, error: string): ToolRefusal => ({ ok: false, code, error });

// RFC 4180; ein Zeilenende ist CRLF, LF oder CR.
function cells(text: string): string[][] {
  // Über mehrere Zeilen gezählt, weil vor der Kopfzeile ein Vorspann stehen darf.
  const head = text.split(/\r?\n/, 20).join('\n');
  const separator = head.split(';').length > head.split(',').length ? ';' : ',';
  const rows: string[][] = [];
  let row: string[] = [];
  let cell = '';
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i]!;
    if (quoted) {
      if (c !== '"') cell += c;
      else if (text[i + 1] === '"') { cell += c; i++; } else quoted = false;
    } else if (c === '"') quoted = true;
    else if (c === separator) { row.push(cell); cell = ''; } else if (c === '\n' || c === '\r') {
      if (c === '\r' && text[i + 1] === '\n') i++;
      rows.push([...row, cell]);
      row = [];
      cell = '';
    } else cell += c;
  }
  if (cell !== '' || row.length) rows.push([...row, cell]);
  return rows;
}

export async function readBankTable(ctx: ReadContext, fileId: string): Promise<{ ok: true; rows: string[][] } | ToolRefusal> {
  const file = await readTableFile(ctx, fileId);
  if (!file.ok) return file;
  const rows = 'rows' in file ? file.rows : file.text.trim() ? cells(file.text) : null;
  if (!rows) return refuse('not_an_export', 'This file is not a bank export (it is a photo or PDF). A printed bank statement goes to tool_reconcile_bank_statement.');
  if (!('rows' in file) && (rows.length < 2 || !rows.some((r) => r.length >= 2))) return refuse('export_invalid', 'The file has no readable table (header row missing).');
  if (rows.length > MAX_ROWS) return refuse('export_invalid', `The export is too long (more than ${MAX_ROWS} rows) - ask the user to export a shorter period (this year).`);
  return { ok: true, rows };
}

// Bank, Konto und Zeitraum einer Datei, nie eine Zeile. Fürs Werkzeug get_bank_export_facts und für agent.finance, der es vor dem Modell braucht.
export async function bankExportFacts(ctx: ReadContext, fileId: string): Promise<JsonObject> {
  const table = await readBankTable(ctx, fileId);
  if (!table.ok) return table;
  const facts = await ctx.db.as('finance_ro').fn('finance.fn_bank_export_facts', { table: { rows: table.rows } });
  return { ok: facts.ok === true, recognised: facts.recognised === true, facts };
}
