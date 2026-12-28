// „Was ist offen?“: dieselbe Liste wie oben in der Übersicht. Ein Befehl oder fester Satz ruft sie ohne Modell; bei jeder anderen Formulierung
// antwortet der Verteiler nur mit der Zeile OPEN_ITEMS, und die geht nie hinaus.
import { sendReadyText } from '../ready.ts';
import type { Db, LoopEnd, ReadyMessage, TelegramOut } from '../types.ts';

interface ListDeps { db: Db; tg: Pick<TelegramOut, 'sendText'> }

export async function sendOpenList(chatId: string, d: ListDeps): Promise<void> {
  const row = await d.db.as('host').one<{ m: ReadyMessage | null }>('SELECT core.fn_open_items_message($1) AS m', [chatId]);
  if (row?.m) await sendReadyText(chatId, row.m, d.tg);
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
