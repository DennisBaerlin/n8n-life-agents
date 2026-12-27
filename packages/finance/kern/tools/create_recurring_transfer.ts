import { DATE_HINT, DATE_HINT_FORWARD, DATE_HINT_PAYDAY } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, CardValue, JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, lines, rhythm, text, tpl } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { oneAccount } from '../lib/resolve.ts';

// Teilen sich die Werkzeuge für Daueraufträge: Satz, den die fn dem Modell mitgibt, und Abweichung vom vereinbarten Plan-Eintrag; sonst leer.
export const noteOf = (fold: CardValue): string => String((fold as { note?: string } | null | undefined)?.note ?? '');
export const handoffDiff = (r: JsonObject): string => (Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '');
// Hinweise zu until_free_money. free = Rest nach dem letzten Termin, 0 ist ein Wert. preview.execution sagt, wer überweist: Davon hängt ab, was
// der Nutzer am Ende tun muss.
export function freeMoneyNotes(p: JsonObject, preview: JsonObject, account: CardValue, currency: CardValue): CardLine[] {
  if (!p.last_execution) return [];
  const last = preview.execution === 'bank' ? 'finance.note.until_free_money_bank' : preview.execution === 'manual' ? 'finance.note.until_free_money_manual' : 'finance.note.until_free_money_unsure';
  return [
    { kind: 'note', value: 'finance.note.until_free_money', params: { account, free: { kind: 'money', value: p.free_after, currency } } },
    { kind: 'note', value: last, params: { date: { kind: 'date', value: p.last_execution } } },
  ];
}

const ask = 'Ask the user which exact account.';

export default defineWriteTool({
  description: `Set up a RECURRING internal transfer between TWO of the user's OWN accounts (e.g. a monthly standing order of 200 EUR from the owner's account to a child's custodial-depot cash account). This is for a REPEATING move - for a ONE-OFF move between own accounts use tool_book_transfer, and for a standalone income/expense to/from an EXTERNAL party use tool_create_recurring_payment. An internal transfer is cashflow-neutral (it is NOT counted as a household expense or savings amount); the booking each period is two-legged (debit on the source, credit on the destination) and runs through the recurring scheduler. amount is always positive (money leaving the source); the tool stores the sign and books the magnitude. schedule_unit day|week|month|year with schedule_interval (e.g. 1 + month = monthly). Required: name, from_account_name, to_account_name, amount, schedule_unit, first_payment_date. Optional: schedule_interval (default 1), schedule_day_of_month (1-28, -1 for last day or -2 for second-to-last day), valid_from (default first_payment_date), valid_to, notes, until_free_money, executed_by (only when the user says so). MOVING MONEY GRADUALLY ("shift my Tagesgeld into the depot step by step", "until the free money is used up"): until_free_money=true lets the database set the end - the last transfer before money that belongs to savings goals on the source account would be touched; never compute an end date yourself and do not pass valid_to with it. The card shows the last transfer and its closing sentence already tells the user what to do at the end date: add no bank reminder of your own and never say a standing order exists at the bank unless the user said so. Rejections: no_free_money = nothing free to move; funding_unknown, source_short or free_money_beyond_horizon = ask the user for an end date instead. A depot or loan account is never a leg (ok:false): transfer to the cash account that settles the depot; loan rates belong to the loan.`,
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    name: { type: 'string', required: true, description: 'Display name (e.g. Sparübertrag Kinderdepot)' },
    from_account_name: { type: 'string', required: true, description: 'Exact name of the SOURCE account (money leaves here)' },
    to_account_name: { type: 'string', required: true, description: 'Exact name of the DESTINATION account (money arrives here)' },
    amount: { type: 'number', required: true, description: 'Amount per occurrence in the source account currency, always positive (leaving the source account)' },
    schedule_unit: { type: 'string', required: true, description: 'day, week, month or year' },
    first_payment_date: { type: 'string', required: true, description: `Date of the first transfer (${DATE_HINT_PAYDAY})` },
    schedule_interval: { type: 'string', description: 'Every N units (e.g. 1 with unit month = monthly). Default 1.' },
    schedule_day_of_month: { type: 'string', description: 'Day of month 1-28, -1 for last day or -2 for second-to-last day. Empty = relative to first transfer.' },
    valid_from: { type: 'string', description: `Start of validity (${DATE_HINT}). Empty = first_payment_date.` },
    valid_to: { type: 'string', description: `Last day the payment is still valid (inclusive), (${DATE_HINT_FORWARD}). Empty = indefinite.` },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
    until_free_money: { type: 'string', description: 'true only when the user wants the transfers to run until the free money of the source account is used up (the database sets the end); otherwise empty' },
    executed_by: { type: 'string', description: 'bank only when the user says the transfer runs as a standing order at their bank; manual only when the user says they transfer it themselves; otherwise empty (never guess)' },
  },
  action: 'the create_recurring_transfer action',
  write: { fn: 'finance.fn_create_recurring_transfer', role: 'finance_rw' },
  async params({ from_account_name, to_account_name, ...entry }, ctx) {
    const from = await oneAccount(ctx, from_account_name, { what: 'Source account', ask });
    if ('ok' in from) return from;
    const to = await oneAccount(ctx, to_account_name, { what: 'Target account', ask });
    if ('ok' in to) return to;
    return withCard({ ...entry, chat_id: ctx.chatId, from_account_id: from.id, to_account_id: to.id }, { from, to: to.label });
  },
  card: (p, preview, { from, to }) => {
    // Setzt nur die fn, bei until_free_money.
    const { last_execution } = p as JsonObject;
    return {
      title: 'finance.hitl.create_recurring_transfer', card_kind: 'create',
      lines: lines(
        text('core.label.name', p.name),
        text('finance.label.from', from.label),
        text('finance.label.to', to),
        { label: 'core.label.amount', kind: 'money', value: p.amount, currency: from.currency ?? undefined },
        rhythm('finance.label.cycle', p.schedule_interval, p.schedule_unit),
        tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, 'finance.value.relative_to_start'), { day: p.schedule_day_of_month }),
        { label: 'finance.label.first_transfer', kind: 'date', value: p.first_payment_date },
        { label: 'finance.label.valid_from', kind: 'date', value: p.valid_from || p.first_payment_date },
        last_execution ? { label: 'finance.label.last_transfer', kind: 'date', value: last_execution }
          : tpl('finance.label.valid_to', p.valid_to ? 'finance.tpl.plain' : 'finance.value.unlimited', { value: { kind: 'date', value: p.valid_to } }),
        !!p.notes && text('core.label.note', p.notes),
        freeMoneyNotes(p, preview, from.label, from.currency),
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({ handoff_diff: handoffDiff(r), recurring_payment_id: r.recurring_payment_id, monthly_equivalent: r.monthly_equivalent, savings_funding: noteOf(r.savings_funding) }),
});
