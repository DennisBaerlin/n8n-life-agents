// Gemeinsame Typen des Eingangs. Sie stehen hier und nicht in ihren Modulen, damit jedes Modul gegen die anderen baut, ohne sie einzubinden.
import type { Runner } from '../agent.ts';
import type { Alert } from '../error_notify.ts';
import type { Services } from '../services.ts';
import type { Db, HttpClient, JsonObject, Lang, Log, Registry, TelegramOut, TextAccess } from '../types.ts';
import type { DoneArea } from './menus/onboarding.ts';

// ---- Telegram: nur die Felder, die der Eingang liest ----------------------------------------------------------------
export interface TgFrom { id: number; is_bot?: boolean; first_name?: string; last_name?: string; username?: string; language_code?: string }
export interface TgEntity { type: string; offset: number; length: number; url?: string; language?: string }
export interface TgMessage {
  message_id: number; date?: number; chat?: { id: number; type: string }; from?: TgFrom; text?: string; caption?: string;
  photo?: { file_id: string; file_size?: number; width?: number }[]; document?: { file_id: string; file_name?: string };
  voice?: { file_id: string; mime_type?: string }; audio?: { file_id: string; mime_type?: string };
  video?: unknown; video_note?: unknown; location?: unknown; contact?: unknown; rich_message?: unknown; checklist?: unknown;
  // Weitere Dateien eines Bündels; setzt die Datenbank beim Zusammenlegen, nicht Telegram.
  extra_files?: { file_id: string; type: 'photo' | 'document'; file_name?: string }[];
  reply_to_message?: { from?: TgFrom }; forward_origin?: unknown; forward_date?: number;
  entities?: TgEntity[]; caption_entities?: TgEntity[]; reply_markup?: { inline_keyboard?: { text: string; callback_data?: string }[][] };
}
export interface TgUpdate { update_id: number; message?: TgMessage; callback_query?: { id: string; data?: string; from: TgFrom; message?: TgMessage } }

// ---- update.ts: intakeOf(u), messageKind(m) -------------------------------------------------------------------------
export type Intake = { kind: 'message' | 'callback' } | { kind: 'drop'; answerCallbackId?: string };
export type MessageKind = 'audio' | 'voice' | 'text' | 'photo' | 'document' | 'unsupported' | 'none';

// ---- Abholen und Schlange -------------------------------------------------------------------------------------------
// next ohne offset: alles, was noch offen ist. webhookUrl leer: Telegram liefert über next.
export interface UpdateSource { next(offset: number | undefined, signal: AbortSignal): Promise<TgUpdate[]>; webhookUrl(): Promise<string> }
// agents_missing: eingeschaltet, aber diese Agenten installierter Pakete sind nicht geladen; dann holt der Kern nichts ab.
export interface PollStatus { on: boolean; last_ok_at: string | null; failures: number; blocked: 'webhook_set' | 'conflict' | null; agents_missing?: string[] }
// updateId = führende Zeile des Bündels; update.update_id kann eine andere sein. Gerechnet wird immer mit updateId.
export interface Claimed { updateId: number; update: TgUpdate; attempts: number; result?: JsonObject }
export interface Queue { message(chatId: string): void; tap(updateId: number): void; stop(waitMs: number): Promise<void> }

// ---- Nachrichten- und Knopf-Weg: handleMessage(c, d), handleCallback(c, d) --------------------------------------------
export interface IngressSender { found: boolean; person_id: string | null; full_name: string; first_name: string; role: string | null; persona: string; chat_id: string; lang: Lang }
// Rückgabe von agent.fn_ingress_context.
export interface IngressContext { sender: IngressSender; owner: { chat_id: string; person_id: string; lang: Lang }; smalltalk: 'thanks' | 'greeting' | 'ping' | null; user_style: string; daypart: string; run_at: string; onboarding_in_progress: boolean }
export interface IngressDeps {
  db: Db; tg: TelegramOut; log: Log; alert: Alert; services: Services; texts: TextAccess['texts']; runner: Runner; registry: Registry;
  manifests: ManifestView; thinking: Thinking; voice: Voice; menus: Menus; ownerChatId: string;
  // Abgebrochen, wenn beim Anhalten die Frist um ist.
  signal: AbortSignal;
}
// Was über eine einfache Nachricht hinausgeht: Karte als Bild und Sticker.
export interface DeliverDeps extends IngressDeps {
  http: HttpClient; painterUrl: string;
  // name = Rückgabe von agent.fn_claim_persona_sticker. Wirft nie: Fehlt die Datei, bleibt nur der Sticker aus.
  sticker(chatId: string, name: string): Promise<void>;
}
// Was in n8n der Build aus den Manifesten einsetzt, einmal beim Start gelesen. Agenten heißen hier und im Runner ohne „agent.“ davor; die
// Datenbank kennt sie mit.
export interface ManifestView {
  routed: { name: string; package: string; description: string; audience: 'all' | 'adults'; emptyOk: boolean }[];
  attachmentFallback: string | null;
  // Berater -> Ersatz
  handoffAgent: ReadonlyMap<string, string>;
  advisors: ReadonlyMap<string, { domain: string; agent: string; handoffAgent: string | null; planStep: boolean }>;
  // Paket -> Agent
  onboardingAgent: ReadonlyMap<string, string>;
  commands: ReadonlyMap<string, { agent: string; package: string; task: string }>;
  nextStepOrder: string[]; planOrder: string[]; languages: { code: string; name: string }[];
}

// key: thinkingKey aus launch.ts, je Update eine Anzeige
export interface Thinking { open(chatId: string, key: string): Promise<void>; close(key: string): Promise<void> }

export type Transcript =
  | { ok: true; text: string }
  | { ok: false; error: 'voice_empty' }
  | { ok: false; error: 'voice_unavailable'; reason: 'provider_missing' | 'key_missing' | 'file' | 'provider_error'; provider?: string };
export interface Voice { transcribe(file: { fileId: string; mime?: string }, signal: AbortSignal): Promise<Transcript> }

export interface Menus {
  onboarding(chatId: string, area?: string, done?: DoneArea): Promise<void>;
  reminders(chatId: string): Promise<void>;
  language(p: { personId: string; chatId: string; mode: 'self' | 'other'; suggest?: string; unasked?: true }): Promise<void>;
  persona(personId: string, chatId: string): Promise<void>;
  cost(chatId: string): Promise<void>;
  sharePlan(p: { domain: string; version: number; chatId: string }): Promise<{ ok: boolean; sent: number; failed: number; already: number; none: boolean; reason?: string }>;
  // true = mindestens ein Schritt kam an
  rolloutNext(p: { chatId: string; footerKey: string; skip: boolean; agent: string; runStartedAt: string }): Promise<boolean>;
}
