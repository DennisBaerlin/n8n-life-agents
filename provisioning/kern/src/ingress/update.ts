// Reine Regeln für ein Telegram-Update, ohne Zugriffe. Vorbild: agent.orchestrator.ps1 (Private chat?, Human message?, Which type of message, Chat message normalization).
import type { Intake, MessageKind, TgMessage, TgUpdate } from './types.ts';

// Dienst-Meldungen von Telegram; der Anfang des Schlüssels genügt.
const SERVICE = /^(pinned_message|forum_topic_|message_auto_delete|chat_background|write_access|connected_website|proximity_alert|successful_payment|refunded_payment|gift|unique_gift|checklist_tasks)/;

// Was hier wegfällt, berührt die Datenbank nie.
export function intakeOf(u: TgUpdate): Intake {
  const { message, callback_query: tap } = u;
  if ((message?.chat ?? tap?.message?.chat)?.type !== 'private') return { kind: 'drop', ...(tap ? { answerCallbackId: tap.id } : {}) };
  if (tap) return { kind: 'callback' };
  return message && !message.from?.is_bot && !Object.keys(message).some((k) => SERVICE.test(k)) ? { kind: 'message' } : { kind: 'drop' };
}

export function messageKind(m: TgMessage): MessageKind {
  if (m.audio?.file_id) return 'audio';
  if (m.voice?.file_id) return 'voice';
  if (m.text !== undefined) return 'text';
  if (m.photo?.length) return 'photo';
  if (m.document?.file_id) return 'document';
  // location steht auch an einem venue.
  return m.video || m.video_note || m.location || m.contact || m.rich_message || m.checklist ? 'unsupported' : 'none';
}

// Der Dateiname selbst geht nie ans Modell, nur seine Endung.
function marker(f: { file_id: string; type: 'photo' | 'document'; file_name?: string }): string {
  const ext = f.type === 'document' ? /\.([A-Za-z0-9]{1,8})$/.exec(f.file_name ?? '')?.[1]?.toLowerCase() : undefined;
  return ` [attachment file_id=${f.file_id} type=${f.type}${ext ? ` ext=${ext}` : ''}]`;
}

// Auftrag für ein Foto oder Dokument; die festen Sätze sind Eingabe fürs Modell, kein Text an den Nutzer.
export function attachmentTask(m: TgMessage): string {
  const photo = m.photo?.at(-1);
  const main = photo ? { file_id: photo.file_id, type: 'photo' as const } : { ...m.document!, type: 'document' as const };
  const extra = m.extra_files ?? [];
  const what = extra.length ? 'mehrere Dateien' : photo ? 'ein Foto' : 'ein Dokument';
  return (m.caption || `Der Nutzer hat ${what} ohne Bildunterschrift gesendet.`) + [main, ...extra].map(marker).join('');
}

// name mit Schrägstrich und klein, wie im Manifest; null = kein Befehl.
export function commandOf(text: string): { name: string; rest: string } | null {
  const [, name, rest] = /^(\/\S*)\s*([\s\S]*)$/.exec(text.trim()) ?? [];
  return name === undefined ? null : { name: name.toLowerCase(), rest: rest ?? '' };
}
