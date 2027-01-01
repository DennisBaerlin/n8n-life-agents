// Monats-Abgleich eines Kontos: Vorschau der Datenbank, Karte, Buchung. Geteilt von reconcile_bank_statement (Foto, PDF) und import_bank_export
// (Datei). Rechnen und Karten-Zeilen kommen aus der Datenbank; hier steht nur, was das Modell erfährt, und das sind nie Zeilen des Auszugs.
import { instead, KernError, withCard } from '../../../../provisioning/kern/src/types.ts';
import { replyFor } from '../../../core/kern/lib/final_reply.ts';
import type { AfterContext, CardLine, CardSummary, Instead, Json, JsonObject, ReadContext, WithCard, WriteCall } from '../../../../provisioning/kern/src/types.ts';

export const STAGE_RECURRING: WriteCall = { fn: 'finance.fn_import_stage_recurring', role: 'finance_rw' };
const text = (v: Json | undefined): string => (v === undefined || v === null ? '' : String(v));

type Reply = { user_also_asked: boolean; user_language: string };
// Reist mit den Schreib-Werten bis zum Ergebnis; die Buchung übergeht den Schlüssel. unbooked und booked sind die eigenen Felder des Werkzeugs.
type Report = {
  account_id: Json; account_label: Json; account_name: Json; period_start: Json; period_end: Json; currency: Json; open_difference: Json; on_the_way: Json; iban_ambiguous: Json; plan_suggestions: Json;
  pool_unassigned: Json; recognised: JsonObject[]; unbooked: JsonObject; booked: JsonObject; reply: Reply;
};
export type Booking = JsonObject & { report: Report };

const recognised = (prep: JsonObject): JsonObject[] => ((prep.matched ?? []) as JsonObject[]).filter((m) => m.kind === 'recurring').map((m) => ({ name: m.name, amount: m.amount, payment_date: m.line_date }));

const notReady = (p: JsonObject, more: JsonObject): JsonObject => ({
  ok: false, code: p.code, error: p.reason, row_no: text(p.row_no), candidates: p.candidates || [], bank: p.bank || '', account_label: p.account_label || '', account_name: p.account_name || '',
  account_number: p.account_number || '', difference: text(p.difference), balance_verified: p.balance_verified === true, closing_balance: text(p.closing_balance), balance_date: p.balance_date || '',
  currency: p.currency || '', owner_person: p.owner_person || '', owner_joint: p.owner_joint === true, payment_amount: text(p.amount), payment_date: p.date || '', payment_dates: p.payment_dates || [],
  covered_until: p.covered_until || '', useful_from: p.useful_from || '', ...more,
});

export interface Gate {
  origin: 'statement' | 'file';
  reply: Reply;
  // Schon gerufen, wo das Werkzeug die Vorschau vorher selbst braucht.
  prep?: JsonObject;
  unbooked?: JsonObject;
  booked?: (prep: JsonObject) => JsonObject;
  // Zeilen für die Suche nach Daueraufträgen: Ist der Monat schon bestätigt, bleibt sie der einzige Nutzen des Auszugs.
  recurring?: JsonObject;
}
export const prepareStatement = (ctx: ReadContext, params: JsonObject): Promise<JsonObject> => ctx.db.as('finance_rw').fn('finance.fn_statement_prepare', params);

// Die Antwort steht schon fest: Ein Fehler hier darf sie nicht ersetzen.
export async function aside<T>(ctx: ReadContext, tool: string, work: () => Promise<T>): Promise<T | null> {
  try { return await work(); } catch (err) {
    ctx.signal.throwIfAborted();
    ctx.log('tool_error', { run_id: ctx.runId, tool, code: err instanceof KernError ? err.code : 'internal_error' });
    return null;
  }
}

export async function statementGate(ctx: ReadContext, params: JsonObject, o: Gate): Promise<Instead | WithCard<Booking, JsonObject>> {
  const prep = o.prep ?? await prepareStatement(ctx, params);
  const db = ctx.db.as('finance_rw');
  if (prep.ok !== true) {
    const { account_id, balance_verified } = prep;
    const covered = o.recurring && ['already_covered', 'already_imported'].includes(text(prep.code));
    // Ein unbekanntes Konto mit geprüftem Endstand: Mit dem Angebot nimmt tool_create_account den Stand an, ohne nachzufragen.
    const more = covered
      ? { recurring: await aside(ctx, STAGE_RECURRING.fn, () => db.fn(STAGE_RECURRING.fn, { mode: 'statement', account_id, balance_verified: balance_verified === true, chat_id: ctx.chatId, ...o.recurring })) ?? {} }
      : void await aside(ctx, 'finance.fn_offer_statement_balance', () => db.one('SELECT finance.fn_offer_statement_balance($1::jsonb, $2, $3) AS r', [JSON.stringify(prep), ctx.chatId, o.origin]));
    return instead(async () => notReady(prep, { ...o.unbooked, ...more }));
  }
  const { account_id, account_label, account_name, period_start, period_end, currency, open_difference, on_the_way, iban_ambiguous, plan_suggestions, fingerprint } = prep as { [key: string]: Json };
  const report: Report = {
    account_id: account_id!, account_label: account_label!, account_name: account_name!, period_start: period_start!, period_end: period_end!, currency: currency!,
    open_difference: open_difference || 0, on_the_way: on_the_way || 0, iban_ambiguous: iban_ambiguous || [], plan_suggestions: plan_suggestions || [],
    pool_unassigned: prep.pool_unassigned || 0, recognised: recognised(prep), unbooked: o.unbooked ?? {}, booked: o.booked?.(prep) ?? {}, reply: o.reply,
  };
  return withCard({ ...params, chat_id: ctx.chatId, fingerprint, report }, prep);
}

// Was gebucht würde, aus Kennungen, Tagen und Beträgen: Ein neu gelesenes Foto schreibt Namen und Zweck anders, die Lage bleibt dieselbe.
// Je Liste eine eigene Kennung: Auch erkannte, aber nicht gebuchte Zahlungen lassen sich korrigieren.
function adjustKey(p: JsonObject): string {
  const payments = ['matched', 'already_booked', 'blocked', 'savings_plan_pending'].flatMap((list) => ((p[list] || []) as JsonObject[])
    .map((m) => [list, m.kind, m.recurring_payment_id, m.due_date, m.line_date, m.amount, m.other_account_id].join(':')));
  return [p.account_id, p.cut, p.period_end, p.drift, p.closing_balance, ...payments.sort()].join('|');
}
export const statementCard = (title: string, prep: JsonObject): CardSummary => ({
  title, title_params: { account: prep.account_label }, card_kind: 'book', adjust_key: adjustKey(prep), lines: (prep.card_lines ?? []) as unknown as CardLine[],
});

export const statementWrite: WriteCall = { fn: 'finance.fn_apply_bank_statement', role: 'finance_rw' };
export const statementCancel = {
  extra: ({ params: { report }, outcome }: { params: Booking; outcome: string }): JsonObject =>
    ({ recognised_payments: outcome === 'adjust' || outcome === 'unchanged' ? report.recognised : [], ...report.unbooked }),
};
export const statementRejected = (r: JsonObject, params: Partial<Booking>): JsonObject => ({ code: r.code || '', error: r.reason, ...params.report?.unbooked });

// Die fertige Antwort, erst nach der Buchung: Scheitert der Satz, bleibt sie gültig, und das Modell antwortet aus den Feldern. In einer
// Sprache ohne Katalog-Text bekommt es den englischen Satz zum Übersetzen. moreToSay = das Ergebnis nennt etwas, das im Satz fehlt.
export async function sayBooked(p: Booking, r: JsonObject, ctx: ReadContext, moreToSay = false): Promise<JsonObject> {
  const { reply, iban_ambiguous, plan_suggestions, open_difference, pool_unassigned } = p.report;
  const said = await aside(ctx, 'core.fn_person_ui_text', () => ctx.db.as('finance_rw').one<{ say: string | null; say_en: string | null }>(
    `SELECT core.fn_person_ui_text($1, $2::jsonb, $3) AS say, core.fn_person_ui_text($1, $2::jsonb, 'en') AS say_en`, [ctx.chatId, JSON.stringify(r.report ?? []), reply.user_language]));
  // Die Anlässe der einen Rückfrage aus der Beschreibung des Werkzeugs (AFTER BOOKING), in derselben Reihenfolge.
  const asks = [r.unknown_mandates, iban_ambiguous, r.drift_amount || open_difference ? r.difference_candidates : [], plan_suggestions];
  return {
    tell_user: said?.say || said?.say_en || '', final_reply: replyFor(reply, said?.say || null, !moreToSay),
    question_open: asks.some((l) => ((l ?? []) as Json[]).length > 0) || Number(pool_unassigned) > 0,
  };
}

// Meldung und Frage zu Kreditkartenabrechnungen dieses Auszugs, nach allen anderen Schritten; hinaus gehen sie nach der Antwort.
const QUEUE_CARD_BILL: WriteCall = { fn: 'finance.fn_queue_card_bill', role: 'finance_rw' };
export async function askCardBill(ctx: AfterContext, r: JsonObject): Promise<void> {
  if (r.has_card_bill === true) await aside(ctx, QUEUE_CARD_BILL.fn, () => ctx.write(QUEUE_CARD_BILL, { statement_id: r.statement_id ?? null, chat_id: ctx.chatId }));
}

// Dazu kommt die fertige Antwort aus sayBooked; die übrigen Felder tragen Rückfragen. Die Einzelwerte des Rests fehlen bewusst: Das Modell
// baut daraus sonst eine zweite Karte aus Text.
export const statementResult = (r: JsonObject, { report: p }: Booking): JsonObject => ({
  account_label: p.account_label, account_name: p.account_name, period_start: p.period_start, period_end: p.period_end, currency: p.currency,
  provider_payments_unassigned: p.pool_unassigned, open_difference: p.open_difference, on_the_way: p.on_the_way, transfers: r.transfers || [], difference_before_period: r.drift_amount || 0, difference_candidates: r.difference_candidates || [],
  transfers_unclear: r.transfers_unclear || [], iban_ambiguous: p.iban_ambiguous, loan_payments_resplit: r.loan_payments_resplit || [], plan_suggestions: p.plan_suggestions,
  savings_plan_estimated: r.savings_plan_estimated || [], unknown_direct_debits: r.unknown_mandates || [], balance_after: r.balance_after, outlook: r.outlook || {},
  statements_due: r.statements_due || [], ...p.booked,
});
