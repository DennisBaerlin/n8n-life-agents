// Fotos und PDFs, die der Nutzer geschickt hat, als Blöcke fürs Modell. Zwilling von New-TelegramFilesReader (scripts/build/lib/build_helpers.ps1)
// und dem Knoten To base64 aus packages/core/build/workflows/tools/fetch_telegram_file.ps1, ohne dessen Tabellen-Zweige (accept = 'table').
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { ContentBlock, FileReply, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';

const MB = 1024 * 1024;
const MAX_IMAGE_BASE64 = 5 * MB;
const MAX_TOTAL_BASE64 = 30 * MB;
const PDF = 'application/pdf';
const MODEL_TYPES = [PDF, 'image/jpeg', 'image/png', 'image/webp', 'image/gif'];
const HEIC = ['image/heic', 'image/heif'];
const CSV = 'text/csv';
const EXCEL = ['application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'application/vnd.ms-excel'];

const base64Length = (bytes: Buffer): number => Math.ceil(bytes.length / 3) * 4;

// Art am Inhalt, wenn der Dateiname nichts sagt (PDF ohne Endung). Eine Text-Tabelle gilt nur bei einem Namen ganz ohne Endung.
function sniff(bytes: Buffer, nameless: boolean): string | null {
  const ascii = (from: number, to: number): string => bytes.toString('latin1', from, to);
  if (ascii(0, 5) === '%PDF-') return PDF;
  if (ascii(0, 8) === '\x89PNG\r\n\x1a\n') return 'image/png';
  if (bytes[0] === 0xFF && bytes[1] === 0xD8 && bytes[2] === 0xFF) return 'image/jpeg';
  if (['GIF87a', 'GIF89a'].includes(ascii(0, 6))) return 'image/gif';
  if (ascii(0, 4) === 'RIFF' && ascii(8, 12) === 'WEBP') return 'image/webp';
  if (ascii(4, 8) === 'ftyp' && /^(heic|heix|hevc|hevx|heim|heis|mif1|msf1)$/.test(ascii(8, 12))) return HEIC[0]!;
  if (ascii(0, 2) === 'PK') return bytes.includes('xl/workbook') ? EXCEL[0]! : null;
  if (ascii(0, 4) === '\xD0\xCF\x11\xE0') return bytes.includes('Workbook', 0, 'utf16le') || bytes.includes('Book\0', 0, 'utf16le') ? EXCEL[0]! : null;
  if (nameless && !bytes.includes(0)) {
    const lines = bytes.toString('utf8', 0, Math.min(bytes.length, 65536)).split(/\r?\n/).filter((l) => l.trim()).slice(0, 20);
    const count = (line: string, separator: string): number => line.split(separator).length - 1;
    if ([';', ','].some((s) => lines.some((l, i) => i > 0 && count(l, s) > 0 && count(l, s) === count(lines[i - 1]!, s)))) return CSV;
  }
  return null;
}

type Usable = { ok: true; mime: string } | { ok: false; error: string; mime?: string };
// given = Art laut Endung, null ohne Endung. Unbekanntes geht nie als Foto ans Modell.
function usable(bytes: Buffer, given: string | null): Usable {
  const known = given !== null && [CSV, ...MODEL_TYPES, ...HEIC, ...EXCEL].includes(given);
  const mime = known ? given : sniff(bytes, given === null) ?? given ?? 'application/octet-stream';
  if (mime === CSV) return { ok: false, mime, error: 'this is a CSV file, not a photo or PDF' };
  if (EXCEL.includes(mime)) return { ok: false, mime: EXCEL[0]!, error: 'this is an Excel file, not a photo or PDF' };
  if (HEIC.includes(mime)) return { ok: false, error: 'HEIC/HEIF images are not supported - ask the user to send it as a normal photo (JPG/PNG) or as PDF' };
  if (!MODEL_TYPES.includes(mime)) return { ok: false, error: `unsupported file type ${mime} (send a photo or PDF)` };
  if (mime !== PDF && base64Length(bytes) > MAX_IMAGE_BASE64) return { ok: false, error: 'image too large (max 5 MB) - ask the user to send a smaller photo or a PDF' };
  return { ok: true, mime };
}

export type FileRefusal = ToolRefusal & { failed_file_id?: string; mime?: string };

// parts = Angaben des Modells (file_id, more_file_ids), beliebig getrennt. Unbrauchbar ist immer der ganze Satz, nie still ein Teil davon.
export async function readTelegramFiles(ctx: ReadContext, parts: readonly (string | undefined)[], o: { accept: 'image_or_pdf'; max: number }): Promise<{ ok: true; fileIds: string[]; blocks: ContentBlock[] } | FileRefusal> {
  const fileIds = [...new Set(parts.join(',').split(/[^A-Za-z0-9_-]+/).filter((id) => id && !/^(none|null|undefined|empty)$/i.test(id)))];
  if (!fileIds.length) return { ok: false, error: 'No file_id given.' };
  if (fileIds.length > o.max) return { ok: false, error: `More than ${o.max} files in one call - call this tool in several groups of at most ${o.max} files.` };

  const several = fileIds.length > 1;
  const replies: { id: string; reply: FileReply }[] = [];
  // Der Datei-Zugang kennt das Signal des Laufs nicht und wirft bei einer Störung nicht: Ohne dies wartete der Stopp des Dienstes je Datei
  // bis zu zweieinhalb Minuten. Die begonnene Anfrage läuft im Hintergrund in ihre eigene Zeitgrenze.
  let onAbort = (): void => {};
  const aborted = new Promise<never>((_, reject) => { onAbort = () => reject(ctx.signal.reason); });
  ctx.signal.addEventListener('abort', onAbort, { once: true });
  try {
    for (const id of fileIds) {
      ctx.signal.throwIfAborted();
      try { replies.push({ id, reply: await Promise.race([ctx.files.fetch(id), aborted]) }); } catch (err) {
        if (ctx.signal.aborted || !(err instanceof KernError) || (err.kind !== 'telegram' && err.kind !== 'http')) throw err;
      }
    }
  } finally {
    // Node hält ein zusammengesetztes Signal fest, solange jemand zuhört; mit dem Zuhörer blieben alle Dateien bis zum Ende des Dienstes im Speicher.
    ctx.signal.removeEventListener('abort', onAbort);
  }
  if (replies.length < fileIds.length) return { ok: false, error: `Only ${replies.length} of ${fileIds.length} files could be fetched - ask the user to send them again.` };

  const files: { bytes: Buffer; mime: string }[] = [];
  for (const { id, reply } of replies) {
    const check: Usable = reply.ok ? usable(reply.bytes, reply.mime) : reply;
    if (!check.ok) {
      const error = several ? `File ${id}: ${check.error} Nothing was read - call this tool again without this file_id.` : check.error;
      return { ok: false, error, failed_file_id: id, ...(check.mime ? { mime: check.mime } : {}) };
    }
    if (reply.ok) files.push({ bytes: reply.bytes, mime: check.mime });
  }
  if (files.reduce((sum, f) => sum + base64Length(f.bytes), 0) > MAX_TOTAL_BASE64) return { ok: false, error: 'These files are too large together - call this tool in smaller groups of files.' };

  const blocks = files.flatMap((f, i): ContentBlock[] => [
    ...(several ? [{ type: 'text' as const, text: `File ${i + 1} of ${files.length}:` }] : []),
    { type: f.mime === PDF ? 'document' : 'image', source: { type: 'base64', media_type: f.mime, data: f.bytes.toString('base64') } },
  ]);
  return { ok: true, fileIds, blocks };
}
