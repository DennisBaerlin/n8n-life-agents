// Datei, die der Nutzer dem Bot geschickt hat (Vorbild agent.tool_fetch_telegram_file). Der Bot-Schlüssel steckt in beiden Adressen: Weder
// Adresse noch Fehlertext verlassen diese Datei, auch nicht als cause. Was in der Datei steckt, erkennt packages/core/kern/lib/telegram_files.ts.
import { extname } from 'node:path/posix';
import { setTimeout as sleep } from 'node:timers/promises';
import { codeOf } from './log.ts';
import { callBot, json } from './telegram.ts';
import { KernError } from './types.ts';
import type { FileReply, Log, TelegramFiles } from './types.ts';

const MAX_BYTES = 10 * 1024 * 1024;
const LOOKUP_TIMEOUT_MS = 15_000;
const DOWNLOAD_TIMEOUT_MS = 60_000;
const ATTEMPTS = 2;
const PAUSE_MS = 3_000;

// Wie im Telegram-Knoten von n8n zählt die Endung des Pfads, nicht die Angabe des Servers.
const MIME = new Map(Object.entries({
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp', gif: 'image/gif', heic: 'image/heic', heif: 'image/heif',
  bmp: 'image/bmp', tif: 'image/tiff', tiff: 'image/tiff', svg: 'image/svg+xml', pdf: 'application/pdf',
  csv: 'text/csv', txt: 'text/plain', md: 'text/markdown', html: 'text/html', rtf: 'application/rtf', xls: 'application/vnd.ms-excel',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', doc: 'application/msword',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document', odt: 'application/vnd.oasis.opendocument.text',
  zip: 'application/zip', mp4: 'video/mp4', mp3: 'audio/mpeg', oga: 'audio/ogg', ogg: 'audio/ogg',
}));
// null = Name ohne Endung; nur dann darf der Inhalt auch als Text-Tabelle gelten. n8n nennt beide Fälle application/octet-stream.
function mimeOf(path: string): string | null {
  const ext = extname(path).slice(1).toLowerCase();
  return ext ? MIME.get(ext) ?? 'application/octet-stream' : null;
}

const no = (error: string): FileReply => ({ ok: false, error });
const tooLarge = no('file too large (max 10 MB)');

// null = über der Grenze; abgebrochen wird schon beim Lesen.
async function download(url: string): Promise<Buffer | null> {
  let status = 0;
  try {
    const r = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(DOWNLOAD_TIMEOUT_MS) });
    status = r.status;
    if (status === 200) {
      const chunks: Uint8Array[] = [];
      let size = Number(r.headers.get('content-length') ?? 0) > MAX_BYTES ? Infinity : 0;
      if (size === 0) {
        for await (const chunk of r.body ?? []) {
          size += chunk.length;
          if (size > MAX_BYTES) break;
          chunks.push(chunk);
        }
      } else await r.body?.cancel();
      return size > MAX_BYTES ? null : Buffer.concat(chunks);
    }
    await r.body?.cancel();
  } catch { throw new KernError('telegram', 'tg_unreachable'); }
  throw new KernError('telegram', `tg_${status}`, { status });
}

// wait: nur Tests.
export function makeTelegramFiles(cfg: { baseUrl: string; token: string }, deps: { log: Log; wait?: (ms: number) => Promise<unknown> }): TelegramFiles {
  const files = `${cfg.baseUrl.replace(/\/+$/, '')}/file/bot${cfg.token}/`;
  const wait = deps.wait ?? ((ms: number) => sleep(ms));

  return {
    async fetch(fileId) {
      const id = fileId.trim();
      if (!id) return no('No file_id given.');
      for (let attempt = 1; ; attempt++) {
        let method = 'getFile';
        try {
          const found = await callBot(cfg, method, json({ file_id: id }), LOOKUP_TIMEOUT_MS) as { file_path?: unknown; file_size?: unknown } | null;
          const path = found?.file_path;
          if (typeof path !== 'string' || !path) throw new KernError('telegram', 'tg_no_file_path');
          if (Number(found?.file_size) > MAX_BYTES) return tooLarge;
          method = 'downloadFile';
          const bytes = await download(files + path.split('/').map(encodeURIComponent).join('/'));
          if (!bytes) return tooLarge;
          return bytes.length ? { ok: true, bytes, mime: mimeOf(path) } : no('empty file');
        } catch (err) {
          const code = codeOf(err);
          if (attempt === ATTEMPTS) {
            deps.log('telegram_error', { method, code, attempts: attempt });
            return no('no binary file received from Telegram');
          }
          deps.log('telegram_retry', { method, code, attempt, wait_ms: PAUSE_MS });
          await wait(PAUSE_MS);
        }
      }
    },
  };
}
