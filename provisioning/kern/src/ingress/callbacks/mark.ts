// Getippte Nachricht: Text samt Formatierung bleibt, darunter steht die Wahl, die Knöpfe verschwinden.
import { codeOf } from '../../log.ts';
import { markedHtml } from '../../park.ts';
import { escapeHtml } from '../../telegram.ts';
import { isWebUrl, linkHtml } from '../../../../../packages/core/kern/lib/card_html.ts';
import type { Db, InlineButton, Log, TelegramOut } from '../../types.ts';
import type { TgEntity, TgMessage } from '../types.ts';

// choice = mit Zeile · plain = veralteter Knopf, ohne Zeile · replace = die Zeile ersetzt die Bildunterschrift, bei Text wie choice ·
// rows = der Text bleibt, nur die Knöpfe wechseln (Liste mit Knöpfen je Nummer). Bei choice und replace kommen mitgegebene Knöpfe zusammen mit
// der Zeile an die Nachricht („Bei <Bank> erledigt“): In zwei Aufrufen stünde dazwischen die Antwort ohne Knopf da.
export type MarkMode = 'choice' | 'plain' | 'replace' | 'rows';

const TAGS = new Map(Object.entries({ bold: 'b', italic: 'i', underline: 'u', strikethrough: 's', code: 'code', spoiler: 'tg-spoiler', blockquote: 'blockquote', expandable_blockquote: 'blockquote expandable' }));

// offset und length zählen UTF-16-Einheiten wie JavaScript, darum stimmen sie auch hinter Emoji.
export function fromEntities(text: string, entities: readonly TgEntity[] = []): string {
  const isLink = (e: TgEntity): boolean => e.type === 'text_link' && isWebUrl(e.url);
  const open = (e: TgEntity): string => (isLink(e) ? linkHtml(e.url!, '').replace('</a>', '') : `<${TAGS.get(e.type)}>`);
  const close = (e: TgEntity): string => (isLink(e) ? '</a>' : `</${TAGS.get(e.type)!.split(' ')[0]}>`);
  const marks = entities.filter((e) => (TAGS.has(e.type) || isLink(e)) && e.length > 0);
  let out = '';
  for (let at = 0; at <= text.length; at++) {
    // Innen zuerst schließen, außen zuerst öffnen; bei gleicher Länge schließt zuerst, was zuletzt aufging. Sonst lehnt Telegram ab.
    for (const e of marks.filter((m) => m.offset + m.length === at).reverse().sort((a, b) => a.length - b.length)) out += close(e);
    for (const e of marks.filter((m) => m.offset === at).sort((a, b) => b.length - a.length)) out += open(e);
    out += escapeHtml(text[at] ?? '');
  }
  return out;
}

// append fehlt: Die Vergangenheitsform des gedrückten Knopfs steht da. chatId = wer tippt, seine Sprache gilt. Wirft nie.
export async function markTapped(p: { message?: TgMessage; data: string; chatId: string; mode: MarkMode; append?: string; rows?: InlineButton[][] }, d: { db: Db; tg: TelegramOut; log: Log }): Promise<void> {
  const m = p.message;
  const buttons = m?.reply_markup?.inline_keyboard?.flat() ?? [];
  // Ohne Knöpfe ist sie schon markiert (zweiter Tipp).
  if (!m?.chat || !buttons.length) return;
  if (p.mode === 'rows' && p.rows?.length) { await d.tg.editButtons(String(m.chat.id), m.message_id, p.rows); return; }
  const photo = m.text === undefined;
  const body = photo ? m.caption : m.text;
  if (body === undefined) return;
  let line = '';
  if (p.mode !== 'plain') {
    line = p.append?.trim() ?? '';
    const label = buttons.find((b) => b.callback_data === p.data)?.text ?? '';
    if (!line) {
      try { line = (await d.db.as('host').fn<{ line: string | null }>('core.fn_tap_line', { label, chat_id: p.chatId })).line?.trim() ?? ''; }
      catch (err) { d.log('db_error', { where: 'tap_line', code: codeOf(err) }); }
    }
  }
  const html = photo && p.mode === 'replace' && line
    ? escapeHtml(line.slice(0, 1000))
    : markedHtml(photo ? 'photo' : 'text', body, line, fromEntities(body, photo ? m.caption_entities : m.entities));
  if (html) await (photo ? d.tg.editCaption : d.tg.editText)(String(m.chat.id), m.message_id, html, ...(p.rows?.length ? [p.rows] : []));
}
