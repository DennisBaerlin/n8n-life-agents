// Sprachnachricht zu Text (Vorbild agent.tool_transcribe_telegram_voice), der einzige Aufruf an Google. Ein Ausfall wird ein Ergebnis; nur ein
// Abbruch und ein Fehler der Datenbank werfen. Einzelheiten stehen im Protokoll von telegram_file.ts und http.ts, nie der Schlüssel oder der Text.
import { KernError } from '../types.ts';
import type { Db, FileReply, HttpClient, TelegramFiles } from '../types.ts';
import type { Transcript, Voice } from '../ingress/types.ts';

const URL_GENERATE = 'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent';
const TIMEOUT_MS = 60_000;
// Ohne den Satz zu <noise> erfand Google bei Stille in 8 von 15 Aufnahmen Worte, mit ihm in keiner von 60; leise und verrauschte Sprache litt nicht.
const INSTRUCTION = 'Generate a transcript of the speech, in the language spoken. If the recording contains no intelligible speech, answer with exactly <noise> and nothing else. Never invent words.';

interface Answer { promptFeedback?: { blockReason?: string }; candidates?: { content?: { parts?: { text?: string; thought?: boolean }[] } }[] }

// Telegram nennt die Art nur, wenn der Absender sie kennt; telegram_file.ts kennt nicht jede Endung (m4a, wav).
function audioType(given: string | undefined, file: string | null): string {
  if (given?.startsWith('audio/')) return given;
  return file === null || file === 'application/octet-stream' ? 'audio/ogg' : file;
}

function spokenText(answer: Answer | null): string {
  if (answer?.promptFeedback?.blockReason) return '';
  const text = (answer?.candidates?.[0]?.content?.parts ?? []).map((p) => (p.thought ? '' : p.text ?? '')).join('').trim();
  return /^(?:(?:<[^<>]*>|\[[^[\]]*\])\s*)+$/.test(text) ? '' : text;
}

export function makeVoice(deps: { db: Db; http: HttpClient; files: TelegramFiles; googleApiKey: string | undefined }): Voice {
  // Der Datei-Zugang kennt kein Signal; ohne dies wartete der Stopp des Dienstes auf seine Zeitgrenzen.
  async function load(fileId: string, signal: AbortSignal): Promise<FileReply> {
    signal.throwIfAborted();
    let onAbort = (): void => {};
    const aborted = new Promise<never>((_, reject) => { onAbort = () => reject(signal.reason); });
    signal.addEventListener('abort', onAbort, { once: true });
    try { return await Promise.race([deps.files.fetch(fileId), aborted]); } finally { signal.removeEventListener('abort', onAbort); }
  }

  return {
    async transcribe({ fileId, mime }, signal): Promise<Transcript> {
      const row = await deps.db.as('host').one<{ provider: string }>("SELECT core.fn_config_require('core', 'transcription', 'provider') AS provider");
      if (row!.provider !== 'google') return { ok: false, error: 'voice_unavailable', reason: 'provider_missing', provider: row!.provider };
      if (!deps.googleApiKey) return { ok: false, error: 'voice_unavailable', reason: 'key_missing' };
      const file = await load(fileId, signal);
      if (!file.ok) return { ok: false, error: 'voice_unavailable', reason: 'file' };
      let text: string;
      try {
        const reply = await deps.http.request({
          url: URL_GENERATE, headers: { 'x-goog-api-key': deps.googleApiKey }, timeoutMs: TIMEOUT_MS, signal,
          json: { contents: [{ role: 'user', parts: [{ text: INSTRUCTION }, { inlineData: { mimeType: audioType(mime, file.mime), data: file.bytes.toString('base64') } }] }] },
        });
        if (reply.status !== 200) return { ok: false, error: 'voice_unavailable', reason: 'provider_error' };
        text = spokenText(reply.json<Answer | null>());
      } catch (err) {
        if (signal.aborted || !(err instanceof KernError)) throw err;
        return { ok: false, error: 'voice_unavailable', reason: 'provider_error' };
      }
      return text ? { ok: true, text } : { ok: false, error: 'voice_empty' };
    },
  };
}
