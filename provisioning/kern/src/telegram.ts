// Ausgang zu Telegram: die einzige Stelle, die die Bot-API ruft; nur Dateien holt telegram_file.ts. Vorbilder New-TelegramRelayChain
// (Teilen), New-TelegramPhotoSendChain (zweiter Foto-Versuch) und das Relay des Gateways (protect_content). Der Bot-Schlüssel steckt in
// jeder Adresse: Weder Adresse noch Fehlertext verlassen diese Datei.
import { setTimeout as sleep } from 'node:timers/promises';
import { KernError } from './types.ts';
import type { TgUpdate, UpdateSource } from './ingress/types.ts';
import type { InlineButton, JsonObject, Log, SendOptions, TelegramOut } from './types.ts';

export { escapeHtml } from '../../../packages/core/kern/lib/card_html.ts';

const LIMIT = 3500;
const HARD_LIMIT = 4096;
const TIMEOUT_MS = 15_000;
const EDIT_TIMEOUT_MS = 5_000;
// Telegram erlaubt etwa eine Nachricht je Sekunde und Chat.
const PACE_MS = 1_000;
// Längere Sperren wartet niemand ab: Eine Karte liefe darüber ab.
const MAX_RETRY_AFTER_S = 60;
// So lange hält Telegram einen Abruf ohne Neues offen; die Zeitgrenze der Anfrage liegt darüber.
const POLL_S = 50;
const POLL_TIMEOUT_MS = 60_000;

const plainOf = (html: string): string => html.replace(/<[^>]+>/g, '').replace(/&(lt|gt|quot|amp);/g, (_m, e: string) => ({ lt: '<', gt: '>', quot: '"', amp: '&' })[e]!);

// Teilt an Absätzen, dann Zeilen, dann Wörtern, zuletzt hart, aber nie in einem Zeichenpaar (halbes Emoji).
export function splitText(text: string): string[] {
  const chunks: string[] = [];
  const push = (s: string): void => { if (s.trim()) chunks.push(s); };
  let current = '';
  for (const paragraph of text.trim().split('\n\n')) {
    const joined = current ? `${current}\n\n${paragraph}` : paragraph;
    if (joined.length <= LIMIT) { current = joined; continue; }
    push(current);
    let rest = paragraph;
    while (rest.length > LIMIT) {
      let cut = rest.lastIndexOf('\n', LIMIT);
      if (cut < LIMIT / 2) cut = rest.lastIndexOf(' ', LIMIT);
      if (cut < LIMIT / 2) {
        cut = LIMIT;
        const last = rest.charCodeAt(cut - 1);
        if (last >= 0xD800 && last <= 0xDBFF) cut--;
      }
      push(rest.slice(0, cut));
      rest = rest.slice(cut).replace(/^\s+/, '');
    }
    current = rest;
  }
  push(current);
  return chunks;
}

type Payload = () => { body: string | FormData; headers?: Record<string, string> };
export const json = (fields: JsonObject): Payload => () => ({ body: JSON.stringify(fields), headers: { 'content-type': 'application/json' } });
// Je Versuch neu gebaut: Ein FormData-Körper ist nach dem Senden verbraucht.
const multipart = (fields: JsonObject, file: { field: string; name: string; mime: string; bytes: Buffer }): Payload => () => {
  const body = new FormData();
  for (const [k, v] of Object.entries(fields)) if (v !== undefined) body.set(k, typeof v === 'string' ? v : JSON.stringify(v));
  body.set(file.field, new Blob([new Uint8Array(file.bytes)], { type: file.mime }), file.name);
  return { body };
};

const keyboard = (rows: InlineButton[][] | undefined): JsonObject | undefined => (rows?.length
  ? { inline_keyboard: rows.map((r) => r.map((b): JsonObject => ({ text: b.text, ...(b.url ? { url: b.url } : { callback_data: b.data ?? '' }) }))) }
  : undefined);

interface Answer { ok?: boolean; result?: unknown; error_code?: number; parameters?: { retry_after?: number } }

export async function callBot(cfg: { baseUrl: string; token: string }, method: string, payload: Payload, timeoutMs: number, signal?: AbortSignal): Promise<unknown> {
  let status: number;
  let answer: Answer;
  try {
    const r = await fetch(`${cfg.baseUrl.replace(/\/+$/, '')}/bot${cfg.token}/${method}`, { method: 'POST', ...payload(), signal: AbortSignal.any([AbortSignal.timeout(timeoutMs), ...(signal ? [signal] : [])]) });
    status = r.status;
    answer = await r.json().catch(() => ({})) as Answer;
  } catch {
    signal?.throwIfAborted();
    throw new KernError('telegram', 'tg_unreachable');
  }
  if (status === 200 && answer?.ok === true) return answer.result;
  const code = status === 200 ? Number(answer?.error_code) || 500 : status;
  const after = Number(answer?.parameters?.retry_after);
  throw new KernError('telegram', `tg_${code}`, { status: code, ...(code === 429 && after > 0 ? { retryAfterS: after } : {}) });
}

// Wann abgeholt und wann gewartet wird, entscheidet src/ingress/poll.ts.
export function makeUpdateSource(cfg: { baseUrl: string; token: string }): UpdateSource {
  // Bis zum ersten Erfolg ohne Warten: Der Einbau erkennt am ersten gelungenen Abruf, dass der Bot empfängt.
  let received = false;
  return {
    async next(offset, signal) {
      const updates = await callBot(cfg, 'getUpdates', json({ offset, timeout: received ? POLL_S : 0, limit: 100, allowed_updates: ['message', 'callback_query'] }), POLL_TIMEOUT_MS, signal);
      if (!Array.isArray(updates)) throw new KernError('telegram', 'tg_bad_answer');
      received = true;
      return updates as TgUpdate[];
    },
    webhookUrl: async () => (await callBot(cfg, 'getWebhookInfo', json({}), TIMEOUT_MS) as { url?: string } | null)?.url ?? '',
  };
}

// Für Sender, deren Nachrichten nie eine Antwort sind.
export const unaskedOnly = (tg: TelegramOut): TelegramOut => ({
  ...tg,
  sendText: (chatId, text, o) => tg.sendText(chatId, text, { ...o, unasked: true }),
  sendPhoto: (chatId, png, o) => tg.sendPhoto(chatId, png, { ...o, unasked: true }),
  sendDocument: (chatId, doc, o) => tg.sendDocument(chatId, doc, { ...o, unasked: true }),
});

// Für einen Lauf: Wer selbst gefragt hat, bekommt seine Antwort; für alle anderen kommt die Nachricht ungefragt.
export function answersOnly(tg: TelegramOut, ownChat: string): TelegramOut {
  const unasked = unaskedOnly(tg);
  const to = (chatId: string): TelegramOut => (chatId === ownChat ? tg : unasked);
  return {
    ...tg,
    sendText: (chatId, text, o) => to(chatId).sendText(chatId, text, o),
    sendPhoto: (chatId, png, o) => to(chatId).sendPhoto(chatId, png, o),
    sendDocument: (chatId, doc, o) => to(chatId).sendDocument(chatId, doc, o),
  };
}

// quiet = gerade außerhalb des Erinnerungs-Fensters. wait: nur Tests.
export function makeTelegram(cfg: { baseUrl: string; token: string }, deps: { log: Log; quiet: () => Promise<boolean>; wait?: (ms: number) => Promise<unknown> }): TelegramOut {
  const wait = deps.wait ?? ((ms: number) => sleep(ms));
  const nextFree = new Map<string, number>();

  async function pace(chatId: string): Promise<void> {
    const now = Date.now();
    for (const [chat, at] of nextFree) if (at <= now) nextFree.delete(chat);
    const slot = Math.max(now, nextFree.get(chatId) ?? 0);
    nextFree.set(chatId, slot + PACE_MS);
    if (slot > now) await wait(slot - now);
  }

  // Kein zweiter Versuch nach einem sicheren Nein (4xx). Ein 5xx oder ein Abriss kann doch zugestellt sein: Eine doppelte Nachricht ist
  // harmloser als eine verlorene.
  async function send(method: string, chatId: string, payload: Payload, o: { attempts: number; pauseMs: number }): Promise<number> {
    for (let attempt = 1; ; attempt++) {
      await pace(chatId);
      try {
        const id = (await callBot(cfg, method, payload, TIMEOUT_MS) as { message_id?: number } | null)?.message_id;
        return typeof id === 'number' ? id : 0;
      } catch (err) {
        const e = err as KernError;
        const refused = e.status !== null && e.status >= 400 && e.status < 500 && e.status !== 429;
        const pause = e.status === 429 ? (e.retryAfterS ?? 1) * 1000 : o.pauseMs;
        if (refused || attempt >= o.attempts || pause > MAX_RETRY_AFTER_S * 1000) {
          deps.log('telegram_error', { method, code: e.code, attempts: attempt });
          throw e;
        }
        deps.log('telegram_retry', { method, code: e.code, attempt, wait_ms: pause });
        await wait(pause);
      }
    }
  }
  const TEXT = (o: SendOptions) => ({ attempts: o.once ? 1 : 3, pauseMs: 2_000 });
  const PHOTO = (o: SendOptions) => ({ attempts: o.once ? 1 : 2, pauseMs: 1_500 });

  // Nur Anzeige: Ein Fehler steht im Protokoll und hält nichts auf. Reißt die Verbindung ab, folgt sofort ein zweiter Versuch, sonst
  // blieben auf einer erledigten Karte die Knöpfe stehen. Beide teilen sich die Zeit: Nach einem Zeitablauf gibt es keinen.
  async function show(method: string, fields: JsonObject): Promise<boolean> {
    const end = Date.now() + EDIT_TIMEOUT_MS;
    for (let attempt = 1; ; attempt++) {
      try { await callBot(cfg, method, json(fields), Math.max(1, end - Date.now())); return true; }
      catch (err) {
        const { code } = err as KernError;
        if (attempt === 1 && code === 'tg_unreachable' && Date.now() < end) continue;
        deps.log('telegram_error', { method, code, attempts: attempt });
        return false;
      }
    }
  }

  const toned = async <T extends SendOptions>(o: T): Promise<T> => (o.unasked && o.silent === undefined ? { ...o, silent: await deps.quiet() } : o);
  const common = (o: SendOptions): JsonObject => ({ parse_mode: o.html ? 'HTML' : undefined, disable_notification: o.silent ? true : undefined });
  const file = (chatId: string, o: SendOptions & { caption?: string }): JsonObject =>
    ({ chat_id: chatId, caption: o.caption || undefined, ...common(o), reply_markup: keyboard(o.buttons) });

  return {
    async sendText(chatId, text, options = {}) {
      const opts = await toned(options);
      // Fertiges HTML bleibt ganz, sonst stünde ein Tag halb da. Ist es zu lang, geht der reine Text raus: lieber ohne Schmuck als gar nicht.
      const whole = opts.html === true && plainOf(text).length <= HARD_LIMIT;
      const chunks = whole ? [text] : splitText(opts.html ? plainOf(text) : text);
      if (!chunks.length || !chunks[0]!.trim()) throw new KernError('telegram', 'tg_empty_text');
      const markup = keyboard(opts.buttons) ?? (opts.forceReply ? { force_reply: true, selective: true } : undefined);
      const ids: number[] = [];
      for (const [i, chunk] of chunks.entries()) {
        const last = i === chunks.length - 1;
        ids.push(await send('sendMessage', chatId, json({ chat_id: chatId, text: chunk, disable_web_page_preview: true, ...common({ ...opts, html: whole }), reply_markup: last ? markup : undefined }), TEXT(opts)));
      }
      return ids;
    },
    // Bild-Karten lassen sich nicht weiterleiten (docs/reference/ui.md *Bild-Karten*); ein Dokument soll es können.
    sendPhoto: async (chatId, png, opts = {}) => send('sendPhoto', chatId, multipart({ ...file(chatId, await toned(opts)), protect_content: true }, { field: 'photo', name: 'card.png', mime: 'image/png', bytes: png }), PHOTO(opts)),
    sendDocument: async (chatId, doc, opts = {}) => send('sendDocument', chatId, multipart(file(chatId, await toned(opts)), { field: 'document', name: doc.name, mime: doc.mime, bytes: doc.bytes }), PHOTO(opts)),
    sendSticker: (chatId, webp) => send('sendSticker', chatId, multipart({ chat_id: chatId }, { field: 'sticker', name: 'sticker.webp', mime: 'image/webp', bytes: webp }), { attempts: 1, pauseMs: 0 }),
    react: (chatId, messageId, emoji) => show('setMessageReaction', { chat_id: chatId, message_id: messageId, reaction: [{ type: 'emoji', emoji }] }),
    // Ohne reply_markup nimmt Telegram die Knöpfe weg.
    editText: (chatId, messageId, html) => show('editMessageText', { chat_id: chatId, message_id: messageId, text: html, parse_mode: 'HTML', disable_web_page_preview: true }),
    editCaption: (chatId, messageId, html) => show('editMessageCaption', { chat_id: chatId, message_id: messageId, caption: html, parse_mode: 'HTML' }),
    editButtons: (chatId, messageId, buttons) => show('editMessageReplyMarkup', { chat_id: chatId, message_id: messageId, reply_markup: keyboard(buttons) }),
    answerCallback: (callbackId, text) => show('answerCallbackQuery', { callback_query_id: callbackId, text: text || undefined }),
    // Leerer Entwurf = Anzeige „Thinking…“; es gibt sie nur in privaten Chats.
    showThinking: (chatId) => show('sendMessageDraft', { chat_id: chatId, draft_id: 1, text: '' }),
  };
}
