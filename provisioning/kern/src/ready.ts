// Fertige Nachrichten aus der Datenbank senden: Antwort eines Knopfs, „Was ist offen?“ und die Morgen-Nachricht. Zwilling von core.sub_send_messages.
import { escapeHtml, isWebUrl, linkHtml } from '../../../packages/core/kern/lib/card_html.ts';
import { noteProactiveTurn } from '../../../packages/core/kern/lib/proactive_note.ts';
import { sendPictures } from './pictures.ts';
import type { PictureDeps } from './pictures.ts';
import type { ReadyMessage, TelegramOut } from './types.ts';

export async function sendReadyText(chatId: string, m: ReadyMessage, tg: Pick<TelegramOut, 'sendText'>): Promise<void> {
  const buttons = m.buttons?.length ? { buttons: m.buttons } : {};
  if (!m.parts?.length) { await tg.sendText(chatId, m.text, buttons); return; }
  const html = m.parts.map(({ t = '', b, u }) => (isWebUrl(u) ? linkHtml(u, escapeHtml(t)) : b ? `<b>${escapeHtml(t)}</b>` : escapeHtml(t))).join('').trim();
  await tg.sendText(chatId, html, { html: true, ...buttons });
}

// Als Bild, sonst als Text, nie beides. Wirft, wenn auch der Text nicht ankam.
export async function sendReady(chatId: string, m: ReadyMessage, d: PictureDeps): Promise<void> {
  const p = m.picture;
  const shown = p && await sendPictures(d, { chatId, lang: p.lang ?? 'en', candidates: [[{ template: p.template, caption: p.caption ?? '', data: p.data }]], buttons: p.buttons ?? [] });
  if (!shown) await sendReadyText(chatId, m, d.tg);
  if (m.note) await noteProactiveTurn({ write: (call, params) => d.db.as('host').fn(call.fn, params) }, { chatId, ...m.note });
}
