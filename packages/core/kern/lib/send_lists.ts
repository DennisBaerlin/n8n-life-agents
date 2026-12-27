// Listen, die der Bot fertig in den Chat stellt: ein Weg für die Werkzeuge und für den Knopf „Als Text zeigen“ (provisioning/kern/src/main.ts).
// Zwilling von agent.tool_show_list und der Text-Fassung von agent.tool_send_handoff_overview.
// Nur Text: Den Maler der Bild-Karten erreicht ein Paket noch nicht. Es geht der Text hinaus, den n8n ohne Bild schickt.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CardValue, DbRole, InlineButton, JsonObject, Log, Queryable, Renderer, TelegramOut, TextAccess, ToolRefusal, UiTexts } from '../../../../provisioning/kern/src/types.ts';
import { cardHtml, escapeHtml } from './card_html.ts';
import type { Line } from './card_html.ts';

export interface SendAccess extends TextAccess { runId?: string; db: { as(role: DbRole): Queryable }; tg: Pick<TelegramOut, 'sendText'>; log: Log }

interface Row { symbol?: string; name: string; value?: CardValue; note?: CardValue; flag?: { text: CardValue } | null; detail?: CardValue[] | null }
interface Group { label?: CardValue; sum?: CardValue; sum_note?: CardValue; rows: Row[] }
interface ListCard { headline: CardValue; headline_note?: CardValue; groups: Group[]; more?: { params: { n: { value: number } } }; question?: CardValue }
type ListReply = { ok: true; count: number; gaps?: JsonObject; card: ListCard; ui: UiTexts } | { ok?: false; reason?: string; code?: string };

const NOTES = {
  empty: 'This list is empty, nothing was sent. Say so in one short sentence and ask one question (for example whether to add the first entry).',
  sent: 'The list was already sent to the user, together with the question about missing entries when gaps.total is above 0. Your whole reply is exactly the single line NO_REPLY: no sentence about the list, no repeated question, no entry, amount or sum. Only if the user message also asked for something else, answer just that other part instead. gaps names what is missing: if the user agrees in the next message, look up those entries and offer to add the missing data.',
  failed: 'The list could not be delivered. Tell the user in one sentence and offer to try again; do not type the list yourself.',
};

// Knoten Render list.
function listHtml(card: ListCard, r: Renderer): string {
  const v = (x: CardValue): string => (r.isEmpty(x) ? '' : r.val(x));
  const shown = card.groups.reduce((n, g) => n + g.rows.length, 0);
  const total = shown + Number(card.more?.params.n.value ?? 0);
  const detail = (row: Row): string => (row.detail ?? []).map(v).filter(Boolean).join(' · ');
  const question = v(card.question);

  function build(limit: number): { html: string; whole: boolean } {
    const lines: Line[] = [{ kind: 'head', text: v(card.headline) }, { kind: 'text', text: v(card.headline_note) }];
    let left = limit;
    let last = '';
    for (const g of card.groups) {
      const rows = g.rows.slice(0, left);
      left -= rows.length;
      if (!rows.length) continue;
      if (g.label) lines.push({ kind: 'label', text: v(g.label) + (g.sum ? ` · ${r.fill('core.list.sum', { sum: g.sum })}${g.sum_note ? ` ${v(g.sum_note)}` : ''}` : '') });
      for (const row of rows) lines.push({ kind: 'item', symbol: row.symbol, name: row.name, value: v(row.value), note: v(row.note), flag: v(row.flag?.text) });
      last = rows.at(-1)!.name.trim();
      const details = rows.flatMap((row) => (detail(row) ? [`${row.name}: ${detail(row)}`] : []));
      if (details.length) lines.push(total === 1 ? { kind: 'text', text: detail(rows[0]!) } : { kind: 'expand', title: r.text('core.list.details'), text: details.join('\n') });
    }
    const more = total - Math.min(limit, shown);
    const hint = more > 0 ? r.fill('core.list.more', { n: { kind: 'number', value: more, digits: 0 } }) : '';
    lines.push({ kind: 'hint', text: hint }, { kind: 'text', text: question });
    const html = cardHtml({ lines });
    return { html, whole: html.includes(question || hint ? escapeHtml(question || hint) : `<b>${escapeHtml(last)}</b>`) };
  }

  // cardHtml kürzt von hinten: Dann fehlten Zeilen ohne Hinweis. Lieber hier Zeilen weglassen und zählen.
  let out = build(shown);
  for (let n = shown - 1; n > 0 && !out.whole; n--) out = build(n);
  return out.html;
}

// false: Telegram nahm die Nachricht nicht an (telegram_error steht schon im Protokoll).
async function delivered(d: SendAccess, chatId: string, text: string, opts: { html?: true; buttons?: InlineButton[][] }): Promise<boolean> {
  try { await d.tg.sendText(chatId, text, opts); return true; } catch (err) {
    if (err instanceof KernError && err.kind === 'telegram') return false;
    throw err;
  }
}

export type ListSent = ToolRefusal | { ok: true; sent: boolean; count?: number; gaps?: JsonObject; reason?: string; note: string };
export async function sendList(p: { package: string; list: string; chatId: string }, d: SendAccess): Promise<ListSent> {
  let r: ListReply;
  try { r = await d.db.as('host').fn<ListReply>('core.fn_list_card', { list: p.list.trim().toLowerCase(), package: p.package, chat_id: p.chatId }); } catch (err) {
    if (!(err instanceof KernError && err.kind === 'db')) throw err;
    d.log('db_error', { where: 'list_card', run_id: d.runId, code: err.code });
    r = {};
  }
  if (r.ok !== true) return { ok: false, error: `List not shown: ${r.reason || r.code || 'unknown'}. Allowed keys are named in the tool description; on forbidden say nothing about other people and do not list anything yourself.` };
  if (!(r.count > 0)) return { ok: true, sent: false, count: 0, note: NOTES.empty };
  if (!await delivered(d, p.chatId, listHtml(r.card, d.renderer(r.ui)), { html: true })) return { ok: true, sent: false, reason: 'send_failed', note: NOTES.failed };
  return { ok: true, sent: true, count: r.count, gaps: r.gaps ?? { total: 0 }, note: NOTES.sent };
}

// max_task_id nur nach dem Senden: bis zu diesem Eintrag gilt die Liste als gezeigt. Den Merker setzt nur das Werkzeug.
export type OverviewSent = { ok: true; sent: boolean; open_count: number; reason?: string; max_task_id?: number };
export async function sendHandoffText(p: { domain: string; chatId: string }, d: SendAccess): Promise<OverviewSent> {
  const ov = await d.db.as('host').fn<{ count: number; planned: number; max_task_id: number; msg: JsonObject }>('core.fn_handoff_overview', { domain: p.domain, chat_id: p.chatId, via: 'advisor' });
  if (!(ov.count > 0)) return { ok: true, sent: false, open_count: 0, reason: ov.planned > 0 ? 'after_publishing' : 'nothing_open' };
  const r = await d.texts({ chatId: p.chatId, keys: ['core.handoff.btn_go'], doc: ov.msg });
  const buttons = [[{ text: r.text('core.handoff.btn_go'), data: `handoff:${p.domain}:${ov.max_task_id}` }]];
  if (!await delivered(d, p.chatId, r.msg([ov.msg]), { buttons })) return { ok: true, sent: false, open_count: ov.count, reason: 'send_failed' };
  return { ok: true, sent: true, open_count: ov.count, max_task_id: ov.max_task_id };
}

// Beide Sender für die Knopf-Wege.
export const listSenders = (d: SendAccess) => ({
  list: async (p: { package: string; list: string; chatId: string }) => ({ sent: false, ...await sendList(p, d) }),
  handoffText: (p: { domain: string; chatId: string }) => sendHandoffText(p, d),
});
