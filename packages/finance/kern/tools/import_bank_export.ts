// Bank-Export (CSV, Excel) für den Monats-Abgleich, ohne Modell. Höchstens zwei Karten in einem Aufruf: Belegt die Datei die einzelnen Käufe
// einer Bestandsübernahme, ersetzt die erste diese Übernahme; dann folgt der Abgleich, den auch ein Nein zur ersten nicht aufhält.
import { defineWriteTool, instead, withCard } from '../../../../provisioning/kern/src/types.ts';
import { SENTENCE_REPLY } from '../../../core/kern/lib/final_reply.ts';
import type { CardLine, Instead, Json, JsonObject, ReadContext, ToolRefusal, WithCard } from '../../../../provisioning/kern/src/types.ts';
import { readBankTable } from '../lib/bank_table.ts';
import { askCardBill, prepareStatement, sayBooked, statementCancel, statementCard, statementGate, statementRejected, statementResult, statementWrite } from '../lib/statement_gate.ts';
import type { Booking } from '../lib/statement_gate.ts';

const LOTS = 'finance.fn_replace_takeover_with_lots';
const SAVED = 'The single purchases of positions_replaced_by_purchases were confirmed on the first card and stay entered; only the monthly check was not booked. Tell the user both.';
// Erste Karte. mismatched reist nur mit: Positionen, deren Käufe die Datei nicht vollständig belegt.
type Lots = JsonObject & { mismatched: Json };
type Saved = { positions_replaced_by_purchases: Json[]; purchases_cash_effect: Json };
const isLots = (p: Lots | Booking): p is Lots => !('report' in p);

function setupStep(r: JsonObject): JsonObject {
  return { ok: r.ok === true, setup: true, phase: r.phase || '', code: r.code || '', say: r.say || r.reason || '', ask: r.ask || null, card: r.card || null, interest_source: r.interest_source || '' };
}

export default defineWriteTool({
  description: 'MONTHLY CHECK FROM A BANK EXPORT FILE — import the transaction export (CSV or Excel FILE) of a bank that offers one (SELECT finance.fn_bank_export_profiles() lists them) for the EXISTING account it belongs to (cash account, or a P2P account like Bondora Go&Grow). When the account, the depot or the start point is still missing it starts a guided first-time setup instead (result setup=true: follow say, card and ask, then use tool_import_setup; never offer a monthly check meanwhile, never ask for the file again; a new file during an open setup comes here too, the database continues or replaces the setup). No language model reads the file: a fixed reader turns it into the monthly check of that account (period = the printed period for an export with its own balances, otherwise after the last confirmed day up to yesterday), books savings-plan executions with the exact units, books buys, sells, dividends and staking income (reward) that are not booked yet and books everything else as ONE rest total. If a position was recorded as ONE takeover (existing position) and the export proves its individual purchases, a first card offers to replace it by the real purchases (same units, real cost; purchases after the confirmed balance date become real purchases that reduce the cash); then the monthly-check card follows. Call it when the task contains an [attachment ...] marker with ext=csv, ext=xlsx or ext=xls (also without a caption - then call it right away; the section Bank export file in this message names its bank and account), when the user calls the file a CSV / Excel / export / Transaktionsexport, or when another tool answered that the file is a bank export; pass file_id verbatim. account_name: pass it whenever the user names the account in this conversation, also in passing (e.g. the balance on that account) - never infer it from the conversation topic or from another account; otherwise leave it empty and the database picks the account of the bank that made the file. closing_balance: an export that prints its own balances (Bondora Go&Grow account statement, Excel) needs none - leave it empty; for any other export (Trade Republic or N26 CSV) it is REQUIRED: the balance the bank app shows RIGHT NOW, exactly as the user says it - never compute, estimate or reuse it: only digits in the CURRENT message count (DB-checked); else call without it: the tool answers closing_balance_required with account_name -> ask for the current balance of that account (one short question) and call again with the same file_id. Results: ok:true -> AFTER BOOKING below; if the user cancels the card because a suggested IBAN does not belong to that account, offer to store that account\'s correct IBAN with tool_set_account (then it is no longer suggested); transfers to and from own accounts are booked as transfers (a P2P account pairs its deposits and withdrawals with its settlement account; without one they stay in the rest - offer to set it with tool_set_account); payments to or from a provider\'s shared account (Bondora) are paired with the right P2P account by its reference (account number in the payment purpose); ok:false code=transfer_choice_required -> one such payment fits two accounts: ask the user which of the candidates it belongs to (name payment_amount and payment_date, or none), then call again with the same inputs plus transfer_account; ok:false code=closing_balance_required -> ask for the balance; no_starting_point -> the account has no confirmed balance date yet: confirm today\'s balance with tool_reconcile_account, then send the export again; export_profile_unknown -> this bank\'s export is not supported yet (a printed statement goes to tool_reconcile_bank_statement); multiple_sub_accounts -> ask to export each account on its own; not_an_export -> it is a photo or PDF: tool_reconcile_bank_statement; already_covered -> nothing new since the last check: the balance is confirmed up to covered_until, a later export helps from useful_from on (dates as DD.MM.YYYY); export_account_mismatch -> the file comes from bank and does not fit account_name: tell the user and ask which of the candidates it belongs to (never pick another account yourself); account_unknown/account_ambiguous -> ask which existing account (candidates; bank = the bank of the file) or offer to create it, without asking for a balance when the export prints its own; not_bookable -> a depot or loan account was named: ask for the cash account (candidates). If the account is unclear, ask the user - never search documents or other archives to find it out. Undo the latest check with tool_void_bank_statement. AFTER BOOKING (ok:true): repeat tell_user (translate if needed), no further amount; user_also_asked true -> answer it in its own paragraph. Several statements: one tell_user each. tell_user empty -> say booked up to period_end and any outlook shortfall. question_open -> then ask ONE short question with a question mark, in its own paragraph, clear by itself, the first that applies: (1) unknown_direct_debits -> is it a new contract to add? (tool_create_recurring_payment); (2) iban_ambiguous -> which own account does that IBAN belong to? (store it with tool_set_account); (3) provider_payments_unassigned above 0 -> for deposits offer to store the reference as the account number of the provider account, for payouts to set its settlement account (tool_set_account); (4) open_difference or difference_before_period not 0 and difference_candidates not empty -> name the most likely booking (for = unexplained, drift, rest or export_gap) with date and amount and propose the next step (e.g. a wrong opening booking -> tool_void_transaction, which shows its own card); (5) plan_suggestions -> offer to plan the new amount from now on (tool_set_recurring_payment). The other fields only answer later questions: take figures from them or from the database, never compute them. Money the user explains later: first look for a booking with that amount, then propose. Never offer to void the rest itself: it keeps the balance equal to the bank balance. Never write without the card of the tool. balance_after is booked up to period_end; a balance the user named may already contain later payments, the next export brings them - never call that a difference. outlook = lowest balance until the next income; everyday_known=false -> everyday spending is missing in it, the balance can really be lower; buffer_source none = this account needs no buffer. transfers_unclear = a transfer that may already be in the total of the other account, nothing was booked for it, both balances are right. STATEMENTS DUE: when the user asks what is missing, statements_due is the only list - an account not in it is not missing, even if an earlier message said so. ok:false code=export_invalid (bank export file only) -> the bank was recognised but one row of the file cannot be read: tell the user in plain words which row (row_no = line number in the file, counted with the header row) and what is wrong with it (error), and ask for a corrected or fresh export; never say the file or bank was not recognised (that is export_profile_unknown).',
  confidential: true,
  fields: {
    file_id: { type: 'string', required: true, description: 'The file_id from the attachment marker, verbatim' },
    account_name: { type: 'string', description: 'The account the user named, also in passing: its exact name; empty only if the user named none (the database then picks the account of the bank that made the file)' },
    closing_balance: { type: 'string', description: 'The balance the bank app shows right now, as written in the current message (e.g. "1234.56"); else empty' },
    transfer_account: { type: 'string', description: 'ONLY after transfer_choice_required: the account the user chose from the candidates (exact name), or none' },
    payment_corrections: { type: 'string', description: 'Only after a card was shown: what the user says about an expected payment, wrong on the card or missing there ("the gym is paid too, 80"). Then never leave it out. Form "Name = amount", several separated by ";", names as in recognised_payments, else as the user says them. 0 = not part of this payment (all salary -> the other name = 0; not salary at all -> every name of it = 0), otherwise its share; never compute a share yourself. Another payment or several dates: "Name | YYYY-MM-DD = amount" (never guess the date), and = 0 with the old date. Pass all other values again. correction_unknown or correction_not_possible: if candidates or payment_dates leave one clear match, call again with it, else ask. A new planned amount for the future is no correction: book first, then tool_set_recurring_payment' },
    user_also_asked: { ...SENTENCE_REPLY.user_also_asked, required: true },
    user_language: { ...SENTENCE_REPLY.user_language, required: true },
  },
  action: 'the monthly check from the bank export (no statement was booked)',
  write: statementWrite,
  alsoWrites: [LOTS],
  async params({ file_id, account_name, closing_balance, transfer_account, payment_corrections, ...reply }, ctx: ReadContext, again): Promise<ToolRefusal | Instead | WithCard<Lots | Booking, JsonObject>> {
    const db = ctx.db.as('finance_rw');
    const file = again ? { ok: true as const, rows: (again.table as { rows: Json[] }).rows } : await readBankTable(ctx, file_id);
    if (!file.ok) return file;
    const table = { rows: file.rows };
    const statement = { source: 'file', account_name, closing_balance, table, transfer_account, payment_corrections, user_message: ctx.task };
    let mismatched: Json = again?.mismatched ?? [];
    let prep: JsonObject | undefined;
    if (!again) {
      const setup = await db.fn('finance.fn_setup_begin', { chat_id: ctx.chatId, file_id, table });
      if (setup.setup === true || setup.ok === false) return instead(async () => setupStep(setup));
      // Erst hier: Jede Rückfrage kommt vor der ersten Karte, die es darum genau einmal gibt.
      prep = await prepareStatement(ctx, statement);
      if (prep.ok === true || prep.code === 'already_covered') {
        const lots = (await db.one<{ r: JsonObject }>('SELECT core.fn_dry_run($1::regprocedure, $2::jsonb) AS r', [`${LOTS}(jsonb)`, JSON.stringify({ account_name, table })]))!.r;
        mismatched = lots.mismatched ?? [];
        if (lots.ok === true && ((lots.replaced ?? []) as Json[]).length > 0) {
          const params: Lots = { account_name, table, fingerprint: lots.fingerprint, mismatched };
          return withCard(params, {} as JsonObject, { fn: LOTS, action: 'replacing the takeover by the single purchases (nothing was changed)' });
        }
      }
    }
    const saved: Saved = { positions_replaced_by_purchases: (again?.replaced ?? []) as Json[], purchases_cash_effect: again?.cash_effect || 0 };
    return statementGate(ctx, statement, {
      origin: 'file', prep, reply, unbooked: { ...saved, already_saved: saved.positions_replaced_by_purchases.length ? SAVED : '' },
      booked: () => ({ positions_replaced_by_purchases: saved.positions_replaced_by_purchases, positions_not_matching_export: mismatched }),
    });
  },
  card: (p, preview, prep) => (isLots(p)
    ? { title: 'finance.hitl.replace_takeover_lots', title_params: { account: preview.account_label }, card_kind: 'book', lines: (preview.card_lines ?? []) as unknown as CardLine[] }
    : statementCard('finance.hitl.import_bank_export', prep)),
  cancel: {
    adjustAskMore: ' If proposal has a closing_balance, ask in the same question also for the current balance as the bank app shows it now, because every new message must state it again.',
    extra: ({ params, outcome }) => (isLots(params) ? {} : statementCancel.extra({ params, outcome })),
  },
  rejected: (r, p) => statementRejected(r, p),
  result: (r, p) => (isLots(p) ? { positions_replaced_by_purchases: r.replaced || [], purchases_cash_effect: r.settlement_change || 0 } : {
    ...statementResult(r, p), trades_not_booked: r.trades_blocked || [], unknown_export_rows: r.export_unknown || [],
  }),
  // Diese drei Listen nennt der fertige Satz nicht.
  async after(p, r, ctx) {
    if (isLots(p)) return undefined;
    await askCardBill(ctx, r);
    return sayBooked(p, r, ctx, [r.trades_blocked, r.export_unknown, p.report.booked.positions_not_matching_export].some((l) => ((l ?? []) as Json[]).length > 0));
  },
  next: ({ params: p, result }) => (isLots(p) ? { table: p.table, mismatched: p.mismatched, replaced: result.positions_replaced_by_purchases ?? [], cash_effect: result.purchases_cash_effect ?? 0 } : null),
});
