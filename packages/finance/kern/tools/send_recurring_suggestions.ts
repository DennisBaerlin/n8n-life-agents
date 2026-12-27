// Offene Dauerauftrags-Vorschläge des Chats: einzeln mit Knöpfen, ab mehreren als eine Frage, die der Eingang am Ende des Laufs stellt.
// Texte und Knopf-Daten kommen fertig aus der Datenbank, in der Sprache des Empfängers.
import { defineSendNowTool, KernError } from '../../../../provisioning/kern/src/types.ts';

interface Item { id: number; version: number; message: string; btn_accept: string; btn_decline: string; data_ok: string; data_no: string }
interface Queue { items?: Item[]; rejected?: { id: number; version: number }[]; more?: number; open_count?: number }
type Queued = { queued: true; count: number; more: number; open_count: number } | { queued: false; queue?: Queue };

const follow = (more: number): string => (more > 0 ? ` and say that ${more} more follow when the user asks for the open suggestions.` : '.');

export default defineSendNowTool({
  description: 'SEND THE OPEN STANDING-ORDER SUGGESTIONS of this chat as separate messages, each with the buttons add / do not add (up to 10 per call, the most certain first). Call it once right after tool_reconcile_bank_statement or tool_import_recurring_suggestions reported new suggestions (recurring.unsent_count or unsent_count > 0), and when the user asks for the open suggestions. Writes nothing itself: a standing order is created only when the user taps add, with the values of the message; you never type suggestion values into tool_create_recurring_payment. The chat stays free meanwhile. Do not repeat or list the suggestions afterwards; follow the note of the result. Whether the user tapped add you learn from the database later (finance.recurring_payments), not in this turn.',
  fields: {},
  noCard: 'legt nichts an; angelegt wird erst per Knopf des Nutzers',
  async run(_input, ctx) {
    // Nicht über ctx.write: Die Rückgabe trägt Zahlungen aus einem Kontoauszug und stünde sonst in agent.run_steps. Ein zweiter Aufruf
    // legt keine zweite Frage an, solange eine offen ist.
    const r = await ctx.db.as('host').fn<Queued>('finance.fn_queue_recurring_group', { chat_id: ctx.chatId });
    const group = r.queued ? r.count : 0;
    const q: Queue = r.queued ? { more: r.more, open_count: r.open_count } : r.queue ?? {};
    const { items = [], rejected = [], more = 0 } = q;
    const sent: { id: number; version: number }[] = [];
    for (const { id, version, ...m } of items) {
      // Ohne Vermerk geht ein gescheiterter Vorschlag beim nächsten Aufruf hinaus.
      try { await ctx.tg.sendText(ctx.chatId, m.message, { buttons: [[{ text: m.btn_accept, data: m.data_ok }, { text: m.btn_decline, data: m.data_no }]] }); sent.push({ id, version }); } catch (err) {
        if (!(err instanceof KernError && err.kind === 'telegram')) throw err;
      }
    }
    if (sent.length || rejected.length) await ctx.write({ fn: 'finance.fn_record_recurring_suggestions_sent', role: 'host' }, { chat_id: ctx.chatId, sent, rejected });
    const open_count = (q.open_count ?? 0) - rejected.length;
    const failed = items.length - sent.length;
    const note = group > 0 ? `The ${group} suggestions go out as one picture with the buttons add all / decide one by one / add none right after your reply. Do not repeat or list them; reply with at most one short sentence, no offer and no question${follow(more)}`
      : sent.length ? `The suggestions were already sent as separate messages with the buttons add / do not add. Do not repeat or list them; reply with at most one short sentence, no offer and no question${follow(more)}${failed ? ' Some could not be sent right now; they go out on the next call.' : ''}`
        : open_count > 0 ? 'All open suggestions are already above in the chat with their buttons. Reply with exactly one short sentence saying so, no offer and no question.'
          : 'There are no open suggestions. Reply with exactly one short sentence saying so, no offer and no question.';
    return { ok: true, sent: sent.length + group, failed, open_count, more, note };
  },
});
