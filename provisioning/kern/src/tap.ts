// Tipp auf eine Karte (callback_data hitl:<token>:<wahl>), Vorbild core.sub_hitl_tap. Prüfen und Vermerken macht agent.fn_tap_hitl_card; hier
// folgt nur die Quittung, das Wecken und die Text-Fassung hinter „Als Text zeigen“.
import { codeOf } from './log.ts';
import { escapeHtml } from './telegram.ts';
import { KernError } from './types.ts';
import type { CardButton, Db, InlineButton, Json, Log, TelegramOut } from './types.ts';

export interface TapDeps { db: Db; tg: TelegramOut; log: Log; wake(ref: { token: string }): Promise<void> }

export const cardButtons = (token: string, rows: CardButton[][]): InlineButton[][] =>
  rows.map((r) => r.map((b) => ({ text: b.text, data: `hitl:${token}:${b.choice}` })));

// Nachrichten mit Knöpfen kommen an die Karte, damit sie nach dem Tipp markiert werden können.
export async function rememberMessage(deps: Pick<TapDeps, 'db' | 'log'>, token: string, message: { id: number; kind: 'photo' | 'text'; text: string }): Promise<void> {
  if (!(message.id > 0)) return;
  try { await deps.db.as('host').fn('agent.fn_set_hitl_card_message', { token, messages: [message] }); }
  catch (err) { deps.log('db_error', { where: 'card_message', code: codeOf(err) }); }
}

// Text-Fassung wie core.sub_hitl_send: alle Teile, Knöpfe nur am letzten. „Als Text zeigen“ gehört nur ans Bild.
export async function sendCardText(deps: Pick<TapDeps, 'db' | 'tg' | 'log'>, card: { token: string; chatId: string; parts: string[]; buttons: CardButton[][] }): Promise<void> {
  const parts = card.parts.filter((p) => p.trim());
  if (!parts.length) throw new KernError('card', 'card_no_text');
  const rows = card.buttons.map((r) => r.filter((b) => b.choice !== 't')).filter((r) => r.length);
  for (const [i, part] of parts.entries()) {
    const last = i === parts.length - 1 && rows.length > 0;
    // Als HTML, damit der Ausgang einen Karten-Teil (bis 4000 Zeichen) nicht noch einmal teilt.
    const ids = await deps.tg.sendText(card.chatId, escapeHtml(part), { html: true, ...(last ? { buttons: cardButtons(card.token, rows) } : {}) });
    if (last) await rememberMessage(deps, card.token, { id: ids.at(-1) ?? 0, kind: 'text', text: part });
  }
}

interface Tapped { ok: boolean; action?: 'decide' | 'text'; toast?: string; token?: string; stage?: string; choice?: string }

export async function handleTap(p: { data: string; chat_id: string; chat_type: string; callback_id?: string }, deps: TapDeps): Promise<{ handled: boolean }> {
  if (!p.data.startsWith('hitl:')) return { handled: false };
  const host = deps.db.as('host');
  const answer = async (toast?: string): Promise<void> => { if (p.callback_id) await deps.tg.answerCallback(p.callback_id, toast); };
  let r: Tapped;
  try {
    // Der Owner kann das Konto seit der Karte getrennt haben. Dann vermerkt der Tipp nichts, wie in core.fn_dispatch_callback. Gruppen
    // weist agent.fn_tap_hitl_card selbst ab.
    if (p.chat_type === 'private') {
      const who = await host.one<{ person_id: string | null; toast: string }>(`SELECT agent.fn_run_sender($1)->>'person_id' AS person_id,
        core.fn_ui_text('core.toast.unresolved_sender', agent.fn_person_lang(NULL)->>'lang') AS toast`, [p.chat_id]);
      if (!who?.person_id) { await answer(who?.toast); return { handled: true }; }
    }
    r = await host.fn<Tapped>('agent.fn_tap_hitl_card', { data: p.data, chat_id: p.chat_id, chat_type: p.chat_type });
  } catch (err) {
    // Nichts vermerkt: Die Knöpfe stehen noch, ein zweiter Tipp zählt.
    deps.log('db_error', { where: 'tap', code: codeOf(err) });
    await answer();
    return { handled: true };
  }
  const token = p.data.split(':')[1] ?? '';
  // Nicht abwarten: Das Weitermachen dauert so lange wie der Agent. Geht der Weckruf verloren, findet der Minuten-Durchgang die Wahl.
  if (r.ok && r.action === 'decide') deps.wake({ token }).catch((err) => { deps.log('run_failed', { where: 'wake', code: codeOf(err) }); });
  await answer(r.ok ? undefined : r.toast);
  if (r.ok && r.action === 'text') {
    try {
      const c = await host.fn<{ card_chat_id: string; card_parts: string[]; buttons: CardButton[][] } & { [key: string]: Json }>('agent.fn_get_hitl_card_message', { token });
      await sendCardText(deps, { token, chatId: c.card_chat_id, parts: c.card_parts, buttons: c.buttons });
    } catch (err) { deps.log('telegram_error', { where: 'card_text', code: codeOf(err) }); }
  }
  return { handled: true };
}
