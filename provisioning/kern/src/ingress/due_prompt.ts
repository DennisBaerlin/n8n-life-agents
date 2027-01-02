// Die offene Frage unter der Antwort: eine Karte, die der Lauf angelegt hat, die wartende eines Beraters, der schwieg, oder die eben angelegte
// Auswahl. Welche dran ist, entscheidet core.fn_next_chat_prompt.
import { cardHtml, escapeHtml } from '../../../../packages/core/kern/lib/card_html.ts';
import type { Card } from '../../../../packages/core/kern/lib/card_html.ts';
import { noticePictures } from '../card_picture.ts';
import { sendPictures } from '../pictures.ts';
import type { PictureDeps } from '../pictures.ts';
import type { InlineButton, JsonObject, Lang, TelegramOut } from '../types.ts';
import { orLog } from './menus/menu.ts';

export interface PromptDeps extends PictureDeps { tg: Pick<TelegramOut, 'sendText' | 'sendPhoto' | 'editText' | 'editCaption'> }

export interface DuePrompt {
  replied: boolean;
  // Leer nach einem Tipp auf eine Frage.
  runStartedAt: string;
  // Ungefragt kommen nur diese beiden: notice = der Zeitplan eines Pakets sendet seine wartende Meldung, nichts anderes; morning = die Frage ist die
  // einzige Sache der Morgen-Nachricht und wurde eben mit core.fn_chat_prompt_recall_id aufgerufen.
  sendNext: 'true' | 'text' | 'notice' | 'morning' | 'false';
  // Wer geantwortet hat oder schwieg, sonst leer.
  agent: string;
  // Schon angelegte Auswahl: Sie geht statt einer Karte hinaus.
  choice?: { prompt_id: string; text: string; buttons: InlineButton[][] };
  // Geht mit Eingabefeld vor der Karte hinaus.
  noteText?: string;
}

// part = Texte für eine Karte auf mehreren Bildern (nur Vorlage notice).
interface Picture { template: string; lang: string; data: JsonObject; caption: string; rows: InlineButton[][]; part?: { tag: string; caption: string } }
// text_only = nur an der Text-Fassung, nie am Bild (core.fn_render_prompt, card.extra_buttons).
type PromptButton = InlineButton & { text_only?: boolean };
interface NextPrompt {
  // fixed_rows = buttons und picture.rows sind fertige Reihen und gehen unverändert hinaus.
  send?: boolean; prompt_id?: string | number; card?: Card; buttons?: PromptButton[][]; fixed_rows?: boolean;
  picture?: { template?: string; lang?: string; data?: JsonObject; caption?: string; buttons_extra?: InlineButton[][]; rows?: InlineButton[][]; part?: Picture['part'] };
  stale?: { message_id?: string | number; card?: Card; photo?: boolean; caption?: string; own?: boolean }[];
}
export interface BuiltPrompt {
  card: { id: string; html: string; buttons: InlineButton[][]; picture: Picture | null } | null;
  // Nachrichten, deren Knöpfe nicht mehr gelten; own = frühere Nachricht der Karte, die jetzt hinausgeht.
  stale: { message_id: string; photo: boolean; html: string; own?: true }[];
}

type Button = { text: string; data: string };
const SHAPES = ['1', '2', '3', '1+1', '1+1+1'];
const plain = (b: Partial<InlineButton>): Button => ({ text: String(b.text || '?'), data: String(b.data || '').slice(0, 64) });
const filledRows = (rows: InlineButton[][] | undefined): Button[][] => (rows ?? []).filter((r) => r.length).map((r) => r.map(plain));

// Mehr als drei Knöpfe hat keine Frage ohne feste Reihen; Zusatz-Knöpfe stehen hinten und fallen zuerst weg.
function fitting(all: PromptButton[][] | undefined): Button[][] {
  const rows = filledRows(all);
  return rows.length && !SHAPES.includes(rows.map((x) => x.length).join('+')) ? rows.flat().slice(0, 3).map((b) => [b]) : rows;
}

function rowsOnPicture(p: NextPrompt): Button[][] {
  if (p.fixed_rows) return filledRows(p.picture?.rows);
  const buttons = fitting(p.buttons?.map((row) => row.filter((b) => !b.text_only))).flat();
  const off = (b: { data: string }): boolean => b.data.startsWith('cron_off:');
  const answers = buttons.filter((b) => !off(b));
  return [...Array.from({ length: Math.ceil(answers.length / 2) }, (_, i) => answers.slice(i * 2, i * 2 + 2)), ...filledRows(p.picture?.buttons_extra), ...buttons.filter(off).map((b) => [b])];
}

function pictureOf(next: NextPrompt): Picture | null {
  const p = next.picture;
  if (!p?.template || !p.data) return null;
  const rows = rowsOnPicture(next);
  return rows.length > 4 ? null : { template: p.template, lang: p.lang || 'en', data: p.data, caption: p.caption || '', rows, ...(p.part ? { part: p.part } : {}) };
}

export function buildPrompt(r: JsonObject, choice?: DuePrompt['choice'] | JsonObject): BuiltPrompt {
  const next = r as unknown as NextPrompt;
  const own = choice as DuePrompt['choice'];
  const text = own?.prompt_id ? own.text.trim() : '';
  const send = text ? { id: own!.prompt_id, html: escapeHtml(text), rows: own!.buttons }
    : next.send === true && next.prompt_id && next.card ? { id: next.prompt_id, html: cardHtml(next.card), rows: next.buttons } : null;
  return {
    card: send && { id: String(send.id), html: send.html, buttons: !text && next.fixed_rows ? filledRows(send.rows) : fitting(send.rows), picture: choice ? null : pictureOf(next) },
    stale: (next.stale ?? []).filter((x) => x.message_id && (x.photo ? x.caption : x.card))
      .map((x) => ({ message_id: String(x.message_id), photo: !!x.photo, html: x.photo ? escapeHtml(x.caption!) : cardHtml(x.card), ...(x.own ? { own: true as const } : {}) })),
  };
}

// Wirft nie. sent nur, wenn Telegram etwas angenommen hat.
export async function sendDuePrompt(chatId: string, p: DuePrompt, d: PromptDeps): Promise<{ sent: boolean; prompt_id: string | null }> {
  const host = d.db.as('host');
  const next = p.sendNext === 'false' ? null : await orLog(d, 'due_prompt_read', host.fn<JsonObject>('core.fn_next_chat_prompt',
    { chat_id: chatId, replied: p.replied, run_started_at: p.runStartedAt || null, agent: p.agent || null, text_only: p.sendNext === 'text', notice: p.sendNext === 'notice' }));
  const { card, stale } = buildPrompt(next ?? {}, p.choice);
  const note = p.noteText?.trim();
  if (note) await orLog(d, 'due_prompt_note', d.tg.sendText(chatId, note, { forceReply: true }));
  let id: number | null = null;
  if (card) {
    const { picture } = card;
    // Gemerkt wird das letzte Bild: Dort hängen Frage und Knöpfe.
    const photo = picture && (await sendPictures(d, { chatId, lang: picture.lang as Lang, candidates: picture.part ? noticePictures(picture, picture.part) : [[picture]], buttons: picture.rows }))?.ids.at(-1);
    id = photo ?? (await orLog(d, 'due_prompt_send', d.tg.sendText(chatId, card.html, { html: true, buttons: card.buttons })))?.at(-1) ?? null;
    // Auch ohne Nummer: Dann darf ein neuer Tipp sofort noch einmal senden.
    await orLog(d, 'due_prompt_sent', host.fn('core.fn_chat_prompt_sent', { prompt_id: card.id, message_id: id ? String(id) : '', photo: typeof photo === 'number' ? 'true' : 'false' }));
  }
  // Kam die neue nicht an, bleibt die frühere tippbar.
  for (const s of stale) if (!s.own || id) await (s.photo ? d.tg.editCaption : d.tg.editText)(chatId, Number(s.message_id), s.html);
  return { sent: id !== null, prompt_id: card?.id ?? null };
}
