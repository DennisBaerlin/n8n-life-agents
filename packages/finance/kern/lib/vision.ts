// Fotos und PDFs von einem Modell lesen lassen: Auszug, Dokument, Steuerbescheid. Nur gedruckte Werte, gerechnet wird in der Datenbank.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { ContentBlock, JsonObject, ModelReply, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';
import { answerText, stripFences } from '../../../core/kern/lib/model_answer.ts';
import { modelId } from '../../../core/kern/lib/model_id.ts';
import { readTelegramFiles } from '../../../core/kern/lib/telegram_files.ts';

const EXPORT_FILES = ['text/csv', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'];

// Eine Export-Datei gehört zu einem anderen Werkzeug. Zwilling von Get-FinanceFileErrorExpr (packages/finance/build/workflows/statement_chain.ps1).
export async function readPhotos(ctx: ReadContext, { file_id, more_file_ids }: { file_id: string; more_file_ids?: string }): Promise<{ ok: true; fileIds: string[]; blocks: ContentBlock[] } | ToolRefusal> {
  const read = await readTelegramFiles(ctx, [file_id, more_file_ids], { accept: 'image_or_pdf', max: 10 });
  if (read.ok) return read;
  const { error, mime, failed_file_id } = read;
  if (!EXPORT_FILES.includes(mime ?? '')) return { ok: false, error };
  // Nur bei mehreren Dateien beginnt der Satz mit dem Namen der Datei.
  return { ok: false, error: `File ${failed_file_id} is a bank export file (CSV or Excel), not a photo or PDF - call tool_import_bank_export with this file_id (unless the file prints its balance, it also needs the balance the bank app shows right now).${
    error.startsWith('File ') ? ' Nothing was read - call this tool again without it.' : ''}` };
}

export interface Reading { tool: string; system: string; blocks: ContentBlock[]; ask: string; maxTokens: number; timeoutMs: number; outputSchema?: JsonObject }
// error = kurzer Grund für die Meldung des Werkzeugs.
export async function readWithModel(ctx: ReadContext, r: Reading): Promise<{ ok: true; text: string } | { ok: false; error: string }> {
  const model = await modelId(ctx.db.as('host'), 'finance', 'vision_extract');
  const slow = AbortSignal.timeout(r.timeoutMs);
  let reply: ModelReply;
  try {
    reply = await ctx.model.create({
      usageName: `agent.finance.tool_${r.tool}`, model, system: r.system, maxTokens: r.maxTokens, effort: 'medium', noThinking: true, signal: AbortSignal.any([ctx.signal, slow]),
      ...(r.outputSchema ? { outputSchema: r.outputSchema } : {}), messages: [{ role: 'user', content: [...r.blocks, { type: 'text', text: r.ask }] }],
    });
  } catch (err) {
    if (ctx.signal.aborted || !(slow.aborted || err instanceof KernError)) throw err;
    return { ok: false, error: err instanceof KernError ? err.code : 'timeout' };
  }
  const answer = answerText(reply);
  return answer.ok ? { ok: true, text: stripFences(answer.text) } : answer;
}

// Schema einer Antwort: jedes Feld Pflicht, kein weiteres.
export const strict = (properties: { [name: string]: JsonObject }): JsonObject => ({ type: 'object', properties, required: Object.keys(properties), additionalProperties: false });

// Dateien, die nicht ein Schreiben sind: je Gruppe ein eigener Aufruf. Eine Datei, die das Modell keiner Gruppe gibt, ist eine eigene.
export function groupsOf(given: unknown, fileIds: string[]): string[][] {
  const seen = new Set<number>();
  const groups = (Array.isArray(given) ? given : []).map((g) => (Array.isArray(g) ? g as number[] : [])
    .filter((n) => Number.isInteger(n) && n >= 1 && n <= fileIds.length && !seen.has(n) && seen.add(n)).map((n) => fileIds[n - 1]!)).filter((g) => g.length);
  return [...groups, ...fileIds.filter((_, i) => !seen.has(i + 1)).map((id) => [id])];
}
