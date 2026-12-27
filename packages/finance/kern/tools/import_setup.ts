// Ersteinrichtung aus einer Export-Datei: Die Datenbank leitet jeden Schritt aus den Fakten ab, die Datei geht nie ans Modell. Gebucht wird
// mit den Karten von create_account und commit_import; eine eigene Karte hat nur das Umstellen des Startpunkts.
import { defineWriteTool, instead, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { readBankTable } from '../lib/bank_table.ts';
import { fetchHistoricPrice } from '../lib/yahoo.ts';

const step = (r: JsonObject): JsonObject => ({
  ok: r.ok === true, phase: r.phase || '', say: r.say || r.reason || '', ask: r.ask || null, card: r.card || null, done: r.done === true, batch_id: r.batch_id || '', file_id: r.file_id || '',
  account_label: r.account_label || '', account_name: r.account_name || '', interest_source: r.interest_source || '', open_count: r.open_count || 0, notes: r.notes || [], held: r.held || [],
});

export default defineWriteTool({
  description: 'FIRST-TIME SETUP FROM ONE EXPORT FILE — continue the guided setup that tool_import_bank_export started (result setup=true). The setup lives in the database with the file, so never ask the user to send the file again and never compute anything yourself. Call it after each card and after each answer of the user (also a short answer such as a balance). Follow the returned say text exactly: card.tool + card.params = call that tool with those values; ask = ask the user that one question and call again with question_key = ask.key plus answer and/or amount; phase done = summarise in one or two sentences and name anything left out. action cancel ends the setup (confirmed data stays; say so) when the user wants to stop; action reanchor only when the result says so. The monthly check does not run while a setup is open.',
  confidential: true,
  fields: {
    action: { type: 'string', description: 'continue (default), cancel or reanchor' },
    question_key: { type: 'string', description: 'ask.key of the question the user answered; empty otherwise' },
    answer: { type: 'string', description: 'The answer as the user gave it: a balance, yes/no, skip, accept, total or per_share' },
    amount: { type: 'string', description: 'A cost the user named in the CURRENT message, exactly as said; empty otherwise (never one from an earlier message)' },
  },
  action: 'moving the account start (nothing changed)',
  write: { fn: 'finance.fn_setup_reanchor', role: 'finance_rw' },
  async params({ action = 'continue', question_key = null, answer = null, amount = null }, ctx) {
    const db = ctx.db.as('finance_rw');
    // Speichert nur den Arbeitsstand der Einrichtung.
    const advance = async (more: JsonObject) => {
      const r = await db.fn('finance.fn_setup_advance', { chat_id: ctx.chatId, action, ...more });
      return instead(async () => step(r));
    };
    if (action === 'cancel') return advance({});
    const open = (await db.one<{ file_id: string | null }>(
      'SELECT (array_agg(file_id ORDER BY updated_at DESC))[1] AS file_id FROM finance.setup_session WHERE chat_id = $1 AND created_at > finance.fn_setup_session_cutoff()', [ctx.chatId]))!;
    if (!open.file_id) return { ok: false, code: 'no_open_setup', error: 'There is no open first-time setup. Ask the user to send the export file.' };
    const file = await readBankTable(ctx, open.file_id);
    if (!file.ok) return file;
    const table = { rows: file.rows };
    const peek = await db.fn('finance.fn_setup_next', { chat_id: ctx.chatId, table });
    if (action === 'reanchor' && peek.phase === 'reanchor') return withCard({ chat_id: ctx.chatId, table }, peek.account_label);
    const { isin, date, shares } = (peek.ask ?? {}) as { isin?: string; date?: string; shares?: string | number };
    const historic_price = peek.phase === 'open_items' && isin && date && Number(shares) > 0 ? await fetchHistoricPrice(ctx, { isin, date, currency: String(peek.currency || 'EUR') }) : null;
    return advance({ question_key, answer, amount, user_message: ctx.task, table, historic_price });
  },
  card: (_, preview, account) => ({ title: 'finance.hitl.setup_reanchor', title_params: { account }, card_kind: 'change', lines: (preview.card_lines ?? []) as unknown as CardLine[] }),
  rejected: step,
  result: step,
});
