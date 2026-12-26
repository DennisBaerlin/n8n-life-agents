// Die offene Frage unter der Antwort: eine wartende Karte, dieselbe noch einmal oder die eben angelegte Auswahl. Welche dran ist, entscheidet
// core.fn_next_chat_prompt. Form und Grenzen wie core.sub_send_chat_prompt (Zwillings-Probe in test/ingress_deliver.test.ts).
import { checkPictureSequence, makePainter } from '../card_picture.ts';
import { escapeHtml } from '../telegram.ts';
import type { InlineButton, JsonObject, Lang } from '../types.ts';
import { orLog } from './menus/menu.ts';
import type { DeliverDeps } from './types.ts';

export interface DuePrompt {
  replied: boolean;
  // Leer nach einem Tipp auf eine Frage.
  runStartedAt: string;
  sendNext: 'true' | 'text' | 'false';
  // Wer geantwortet hat, sonst leer.
  agent: string;
  // Schon angelegte Auswahl: Sie geht statt einer Karte hinaus.
  choice?: { prompt_id: string; text: string; buttons: InlineButton[][] };
  // Geht mit Eingabefeld vor der Karte hinaus.
  noteText?: string;
}

interface Line { kind?: string; text?: string; title?: string; items?: { state?: string; text?: string }[]; symbol?: string; name?: string; value?: string; note?: string; flag?: string }
interface Card { lines?: Line[] }
interface Picture { template: string; lang: string; data: JsonObject; caption: string; rows: InlineButton[][] }
interface NextPrompt {
  send?: boolean; prompt_id?: string | number; card?: Card; buttons?: InlineButton[][];
  picture?: { template?: string; lang?: string; data?: JsonObject; caption?: string; buttons_extra?: InlineButton[][] };
  stale?: { message_id?: string | number; card?: Card; photo?: boolean; caption?: string }[];
}
export interface BuiltPrompt {
  card: { id: string; html: string; buttons: InlineButton[][]; picture: Picture | null } | null;
  // Nachrichten, deren Knöpfe nicht mehr gelten.
  stale: { message_id: string; photo: boolean; html: string }[];
}

const LIMIT = 4096;
const WARN = '⚠️';
const MARK: Record<string, string> = { done: '✅', current: '▶️', open: '◻️' };
const filled = (value: unknown): string => (value === null || value === undefined ? '' : escapeHtml(String(value).trim()));

function segment(l: Line): string {
  const text = filled(l.text);
  switch (l.kind) {
    case 'list': return (l.items ?? []).flatMap((x) => (filled(x.text) ? [`${MARK[x.state ?? ''] ?? MARK.open} ${filled(x.text)}`] : [])).join('\n');
    case 'item': return filled(l.name) && [`${filled(l.symbol)} <b>${filled(l.name)}</b>`.trim(), filled(l.value), filled(l.note), filled(l.flag) && `${WARN} ${filled(l.flag)}`].filter(Boolean).join(' · ');
  }
  if (!text) return '';
  switch (l.kind) {
    case 'head': case 'label': case 'total': return `<b>${text}</b>`;
    case 'expand': return `<blockquote expandable>${filled(l.title) && `<b>${filled(l.title)}</b>\n`}${text}</blockquote>`;
    case 'warning': return text.startsWith(WARN[0]!) ? text : `${WARN} ${text}`;
    case 'hint': return `<i>${text}</i>`;
    default: return text;
  }
}

const isBlock = (kind: string): boolean => kind === 'quote' || kind === 'expand';
function joined(lines: Line[]): string {
  const parts: { kind: string; html: string }[] = [];
  for (const l of lines) {
    const html = segment(l);
    if (!html) continue;
    const kind = l.kind || 'text';
    const prev = parts.at(-1);
    if (prev && ((kind === prev.kind && ['quote', 'row', 'item'].includes(kind)) || (kind === 'item' && prev.kind === 'label'))) { prev.html += `\n${html}`; prev.kind = kind; } else parts.push({ kind, html });
  }
  // Einen Zitat-Block setzt Telegram selbst mit Abstand ab.
  return parts.map((p, i) => `${i === 0 ? '' : isBlock(p.kind) || isBlock(parts[i - 1]!.kind) ? '\n' : '\n\n'}${p.kind === 'quote' ? `<blockquote>${p.html}</blockquote>` : p.html}`).join('');
}

function cardHtml(card: Card | undefined): string {
  let lines = (card?.lines ?? []).map((l) => ({ ...l }));
  let html = joined(lines);
  // Zu lang: erst die längsten Fließtexte kürzen, dann Zeilen vom Ende weglassen.
  for (let i = 0; i < 20 && html.length > LIMIT; i++) {
    const longest = lines.filter((l) => l.kind === 'text' || l.kind === 'expand').reduce<Line | null>((best, l) => ((l.text?.length ?? 0) > (best?.text?.length ?? 0) ? l : best), null);
    if (!longest?.text || longest.text.length < 40) break;
    longest.text = `${longest.text.slice(0, Math.max(20, longest.text.length - (html.length - LIMIT) - 20)).replace(/\s+\S*$/, '')} …`;
    html = joined(lines);
  }
  while (html.length > LIMIT && lines.length > 1) { lines = lines.slice(0, -1); html = joined(lines); }
  return html.slice(0, LIMIT);
}

type Button = { text: string; data: string };
const SHAPES = ['1', '2', '3', '1+1', '1+1+1'];
const plain = (b: Partial<InlineButton>): Button => ({ text: String(b.text || '?'), data: String(b.data || '').slice(0, 64) });
const filledRows = (rows: InlineButton[][] | undefined): Button[][] => (rows ?? []).filter((r) => r.length).map((r) => r.map(plain));

function pictureOf(p: NextPrompt['picture'], buttons: Button[]): Picture | null {
  if (!p?.template || !p.data) return null;
  const off = (b: { data: string }): boolean => b.data.startsWith('cron_off:');
  const answers = buttons.filter((b) => !off(b));
  const rows = [...Array.from({ length: Math.ceil(answers.length / 2) }, (_, i) => answers.slice(i * 2, i * 2 + 2)), ...filledRows(p.buttons_extra), ...buttons.filter(off).map((b) => [b])];
  return rows.length > 4 ? null : { template: p.template, lang: p.lang || 'en', data: p.data, caption: p.caption || '', rows };
}

export function buildPrompt(r: JsonObject, choice?: DuePrompt['choice'] | JsonObject): BuiltPrompt {
  const next = r as unknown as NextPrompt;
  const own = choice as DuePrompt['choice'];
  const text = own?.prompt_id ? own.text.trim() : '';
  const send = text ? { id: own!.prompt_id, html: escapeHtml(text), rows: own!.buttons }
    : next.send === true && next.prompt_id && next.card ? { id: next.prompt_id, html: cardHtml(next.card), rows: next.buttons } : null;
  let rows = filledRows(send?.rows);
  // Mehr als drei Knöpfe hat keine Frage; Zusatz-Knöpfe stehen hinten und fallen zuerst weg.
  if (rows.length && !SHAPES.includes(rows.map((x) => x.length).join('+'))) rows = rows.flat().slice(0, 3).map((b) => [b]);
  return {
    card: send && { id: String(send.id), html: send.html, buttons: rows, picture: choice ? null : pictureOf(next.picture, rows.flat()) },
    stale: (next.stale ?? []).filter((x) => x.message_id && (x.photo ? x.caption : x.card))
      .map((x) => ({ message_id: String(x.message_id), photo: !!x.photo, html: x.photo ? escapeHtml(x.caption!) : cardHtml(x.card) })),
  };
}

// null: kein Bild, dann geht die Text-Fassung hinaus.
async function sendPicture(chatId: string, p: Picture, d: DeliverDeps): Promise<number | null> {
  const c = await d.db.as('host').one<{ theme: string; budget: string }>("SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget");
  const spec = { template: p.template, data: p.data, caption: p.caption };
  if (checkPictureSequence([spec], [p.caption])) return null;
  const painted = await makePainter({ url: d.painterUrl }, d.http)(spec, { theme: c!.theme === 'dark' ? 'dark' : 'light', lang: p.lang as Lang, budgetMs: Number(c!.budget) });
  return painted.ok ? d.tg.sendPhoto(chatId, painted.png, { caption: p.caption, buttons: p.rows }) : null;
}

// Wirft nie. sent nur, wenn Telegram etwas angenommen hat.
export async function sendDuePrompt(chatId: string, p: DuePrompt, d: DeliverDeps): Promise<{ sent: boolean; prompt_id: string | null }> {
  const host = d.db.as('host');
  const next = p.sendNext === 'false' ? null : await orLog(d, 'due_prompt_read', host.fn<JsonObject>('core.fn_next_chat_prompt',
    { chat_id: chatId, replied: p.replied, run_started_at: p.runStartedAt || null, agent: p.agent || null, text_only: p.sendNext === 'text' }));
  const { card, stale } = buildPrompt(next ?? {}, p.choice);
  const note = p.noteText?.trim();
  if (note) await orLog(d, 'due_prompt_note', d.tg.sendText(chatId, note, { forceReply: true }));
  let id: number | null = null;
  if (card) {
    const photo = card.picture && await orLog(d, 'due_prompt_picture', sendPicture(chatId, card.picture, d));
    id = photo ?? (await orLog(d, 'due_prompt_send', d.tg.sendText(chatId, card.html, { html: true, buttons: card.buttons })))?.at(-1) ?? null;
    // Auch abgelehnt gilt sie als gesendet: Sonst hielte eine Auswahl, die Telegram nicht nahm, alle weiteren Fragen auf.
    await orLog(d, 'due_prompt_sent', host.fn('core.fn_chat_prompt_sent', { prompt_id: card.id, message_id: id ? String(id) : '', photo: typeof photo === 'number' ? 'true' : 'false' }));
  }
  for (const s of stale) await (s.photo ? d.tg.editCaption : d.tg.editText)(chatId, Number(s.message_id), s.html);
  return { sent: id !== null, prompt_id: card?.id ?? null };
}
