// Listen, die der Bot fertig in den Chat stellt: ein Weg für die Werkzeuge und für den Knopf „Als Text zeigen“ (provisioning/kern/src/main.ts).
// Zwilling von agent.tool_show_list, agent.tool_send_handoff_overview und core.sub_send_handoff_picture. Ohne pictures geht nur der Text
// hinaus: So holt der Knopf ihn nach einem Bild.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CardValue, DbRole, InlineButton, JsonObject, Log, Queryable, Renderer, SendPictures, TelegramOut, TextAccess, ToolRefusal, UiTexts } from '../../../../provisioning/kern/src/types.ts';
import { cardHtml, escapeHtml } from './card_html.ts';
import type { Line } from './card_html.ts';
import { inSequence, listLimits, listPicture, SEQUENCE_KEYS, textButton } from './list_picture.ts';
import type { ListCard, ListRow } from './list_picture.ts';

export interface SendAccess extends TextAccess { runId?: string; db: { as(role: DbRole): Queryable }; tg: Pick<TelegramOut, 'sendText'>; log: Log }

// question = Nachfrage zu Lücken in der Text-Fassung, picture_question = ihre kurze Fassung unter dem letzten Bild.
type Card = ListCard & { more?: { params: { n: { value: number } } }; question?: CardValue; picture_question?: CardValue };
type ListReply = { ok: true; count: number; gaps?: JsonObject; picture?: string; card: Card; ui: UiTexts } | { ok?: false; reason?: string; code?: string };

const NOTES = {
  empty: 'This list is empty, nothing was sent. Say so in one short sentence and ask one question (for example whether to add the first entry).',
  sent: 'The list was already sent to the user, together with the question about missing entries when gaps.total is above 0. Your whole reply is exactly the single line NO_REPLY: no sentence about the list, no repeated question, no entry, amount or sum. Only if the user message also asked for something else, answer just that other part instead. gaps names what is missing: if the user agrees in the next message, look up those entries and offer to add the missing data.',
  failed: 'The list could not be delivered. Tell the user in one sentence and offer to try again; do not type the list yourself.',
};

// Knoten Render list.
function listHtml(card: Card, r: Renderer): string {
  const v = (x: CardValue): string => (r.isEmpty(x) ? '' : r.val(x));
  const shown = card.groups.reduce((n, g) => n + g.rows.length, 0);
  const total = shown + Number(card.more?.params.n.value ?? 0);
  const detail = (row: ListRow): string => (row.detail ?? []).map(v).filter(Boolean).join(' · ');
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

async function listAsPictures(card: Card, count: number, data: string, chatId: string, r: Renderer, d: SendAccess, pictures: SendPictures): Promise<boolean> {
  const limits = await listLimits(d);
  if (!limits) return false;
  const v = (x: CardValue): string => (r.isEmpty(x) ? '' : r.val(x));
  const head = v(card.headline) || v(card.title);
  const note = v(card.headline_note);
  const line = note ? r.fill('core.list.caption', { head, note }) : head;
  const question = v(card.picture_question);
  const candidates = listPicture(card, r, { ...limits, count, caption: line });
  return candidates.length > 0 && await pictures({ chatId, lang: r.lang, candidates, ...(question ? { caption: question } : {}), ...inSequence(r, line, data),
    buttons: (n) => [[textButton(r, n, data)]] }) !== null;
}

export type ListSent = ToolRefusal | { ok: true; sent: boolean; count?: number; gaps?: JsonObject; reason?: string; note: string };
export async function sendList(p: { package: string; list: string; chatId: string }, d: SendAccess, pictures?: SendPictures): Promise<ListSent> {
  const list = p.list.trim().toLowerCase();
  let r: ListReply;
  try { r = await d.db.as('host').fn<ListReply>('core.fn_list_card', { list, package: p.package, chat_id: p.chatId }); } catch (err) {
    if (!(err instanceof KernError && err.kind === 'db')) throw err;
    d.log('db_error', { where: 'list_card', run_id: d.runId, code: err.code });
    r = {};
  }
  if (r.ok !== true) return { ok: false, error: `List not shown: ${r.reason || r.code || 'unknown'}. Allowed keys are named in the tool description; on forbidden say nothing about other people and do not list anything yourself.` };
  if (!(r.count > 0)) return { ok: true, sent: false, count: 0, note: NOTES.empty };
  const ui = d.renderer(r.ui);
  const shown = pictures && r.picture && await listAsPictures(r.card, r.count, `list:${p.package}:${list}`, p.chatId, ui, d, pictures);
  if (!shown && !await delivered(d, p.chatId, listHtml(r.card, ui), { html: true })) return { ok: true, sent: false, reason: 'send_failed', note: NOTES.failed };
  return { ok: true, sent: true, count: r.count, gaps: r.gaps ?? { total: 0 }, note: NOTES.sent };
}

// rows null: Das Paket kann seine Einträge nicht als Zeilen zeigen.
interface Overview { count: number; planned: number; max_task_id: number; msg: JsonObject; rows: ListRow[] | null; effect: JsonObject | null }
type Domain = { domain: string; chatId: string };
const overview = (p: Domain, via: 'advisor' | 'rollout', d: SendAccess) => d.db.as('host').fn<Overview>('core.fn_handoff_overview', { domain: p.domain, chat_id: p.chatId, via });

async function overviewAsPictures(p: Domain, ov: Overview, captionKey: string, d: SendAccess, pictures: SendPictures): Promise<boolean> {
  if (!ov.rows || ov.rows.length !== ov.count) return false;
  const limits = await listLimits(d);
  if (!limits) return false;
  const r = await d.texts({ chatId: p.chatId, keys: [...SEQUENCE_KEYS, 'core.handoff.pic_note', 'core.handoff.btn_go', captionKey], doc: ov.rows as unknown as JsonObject[] });
  const caption = r.fill(captionKey, { n: ov.count });
  const card: ListCard = { headline: String(ov.count), headline_note: r.text('core.handoff.pic_note'), groups: [{ rows: ov.rows }], stamp: limits.today };
  const candidates = listPicture(card, r, { ...limits, count: ov.count, caption });
  const data = `handoff:${p.domain}:${ov.max_task_id}`;
  const go = [{ text: r.text('core.handoff.btn_go'), data }];
  return candidates.length > 0 && await pictures({ chatId: p.chatId, lang: r.lang, candidates, ...inSequence(r, caption, `${data}:text`),
    buttons: (n) => (n > 1 ? [go] : [go, [textButton(r, n, `${data}:text`)]]) }) !== null;
}

// max_task_id nur nach dem Senden: bis zu diesem Eintrag gilt die Liste als gezeigt. Den Merker setzt nur das Werkzeug.
export type OverviewSent = { ok: true; sent: boolean; open_count: number; reason?: string; max_task_id?: number };
export async function sendHandoff(p: Domain, d: SendAccess, pictures?: SendPictures): Promise<OverviewSent> {
  const ov = await overview(p, 'advisor', d);
  if (!(ov.count > 0)) return { ok: true, sent: false, open_count: 0, reason: ov.planned > 0 ? 'after_publishing' : 'nothing_open' };
  const sent: OverviewSent = { ok: true, sent: true, open_count: ov.count, max_task_id: ov.max_task_id };
  if (pictures && await overviewAsPictures(p, ov, 'core.handoff.why_advisor', d, pictures)) return sent;
  const r = await d.texts({ chatId: p.chatId, keys: ['core.handoff.btn_go'], doc: ov.msg });
  const buttons = [[{ text: r.text('core.handoff.btn_go'), data: `handoff:${p.domain}:${ov.max_task_id}` }]];
  return await delivered(d, p.chatId, r.msg([ov.msg]), { buttons }) ? sent : { ok: true, sent: false, open_count: ov.count, reason: 'send_failed' };
}

// Für die geführte Abfolge (RolloutDeps.handoffPicture): nur das Bild; bei false schickt sie ihren eigenen Text. Was die Einträge bewirken,
// steht dort im Text und kommt hier als eigene Nachricht nach dem Bild.
export async function sendHandoffPicture(p: Domain, d: SendAccess & { pictures: SendPictures }): Promise<boolean> {
  const ov = await overview(p, 'rollout', d);
  if (!await overviewAsPictures(p, ov, 'core.handoff.pic_caption', d, d.pictures)) return false;
  if (ov.effect) await delivered(d, p.chatId, (await d.texts({ chatId: p.chatId, keys: [], doc: ov.effect })).msg([ov.effect]), {});
  return true;
}

// Beide Sender für die Knopf-Wege, immer als Text.
export const listSenders = (d: SendAccess) => ({
  list: async (p: { package: string; list: string; chatId: string }) => ({ sent: false, ...await sendList(p, d) }),
  handoffText: (p: Domain) => sendHandoff(p, d),
});
