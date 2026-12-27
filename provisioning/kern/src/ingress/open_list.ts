// „Was ist offen?“: dieselbe Liste wie oben in der Übersicht. Ein Befehl oder fester Satz ruft sie ohne Modell; bei jeder anderen Formulierung
// antwortet der Verteiler nur mit der Zeile OPEN_ITEMS, und die geht nie hinaus.
import { escapeHtml } from '../../../../packages/core/kern/lib/card_html.ts';
import type { Db, InlineButton, LoopEnd, TelegramOut } from '../types.ts';

// Fertige Nachricht aus der Datenbank; parts = derselbe Text in Stücken, b = fett.
export interface ListMessage { text: string; parts?: { t?: string; b?: boolean }[] | null; buttons?: InlineButton[][] }
interface ListDeps { db: Db; tg: Pick<TelegramOut, 'sendText'> }

export async function sendMessage(chatId: string, m: ListMessage, d: Pick<ListDeps, 'tg'>): Promise<void> {
  const buttons = m.buttons?.length ? { buttons: m.buttons } : {};
  if (!m.parts?.length) { await d.tg.sendText(chatId, m.text, buttons); return; }
  const html = m.parts.map(({ t = '', b }) => (b ? `<b>${escapeHtml(t)}</b>` : escapeHtml(t))).join('').trim();
  await d.tg.sendText(chatId, html, { html: true, ...buttons });
}

export async function sendOpenList(chatId: string, d: ListDeps): Promise<void> {
  const row = await d.db.as('host').one<{ m: ListMessage | null }>('SELECT core.fn_open_items_message($1) AS m', [chatId]);
  if (row?.m) await sendMessage(chatId, row.m, d);
}

// Länger ist keiner der festen Sätze; so fragt nicht jede Nachricht die Datenbank.
const MAX_PHRASE = 60;

// Der ganze Text ist einer der festen Sätze, in irgendeiner Sprache.
export async function isOpenPhrase(text: string, db: Db): Promise<boolean> {
  const said = text.toLowerCase().replace(/[\u2018\u2019]/g, "'").replace(/[?!.\s]+$/, '').replace(/\s+/g, ' ').trim();
  if (!said || said.length > MAX_PHRASE) return false;
  const row = await db.as('host').one<{ hit: boolean }>(
    "SELECT EXISTS (SELECT 1 FROM core.ui_texts u, unnest(string_to_array(u.text, '|')) p WHERE u.key = 'core.open.phrases' AND lower(btrim(p)) = $1) AS hit", [said]);
  return row?.hit === true;
}

export const asksOpenList = (end: LoopEnd): boolean => end.kind === 'answer' && !end.steps.length && /^[\W_]*OPEN_ITEMS[\W_]*$/m.test(end.text);
