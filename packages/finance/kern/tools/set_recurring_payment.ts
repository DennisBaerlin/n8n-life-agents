import { DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, lines, text, tpl } from '../lib/card_lines.ts';
import { change } from '../lib/change_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { ambiguous } from '../lib/resolve.ts';
import type { Hit } from '../lib/resolve.ts';
import { freeMoneyNotes, handoffDiff, noteOf } from './create_recurring_transfer.ts';

export default defineWriteTool({
  description: 'Update a STANDALONE recurring income or expense (salary, rent, subscription, pension payout) - NOT one owned by an insurance/loan/savings goal/pension (ok:false: use their own set tools). A new amount splits: the current entry ends at valid_from and a NEW one starts (sign kept), e.g. a salary raise or an Elterngeld switch. Without an amount it edits in place: pause, resume, end (valid_to), rename, debit day, notes. PAUSE FOR A PERIOD = two calls, each with its own card: from today only status paused, from a later day only valid_to = the last day it runs; once confirmed, status active with valid_from = the day it runs again and, if it had an end before (last_valid_day, read it first), valid_to = that end. RESUME (status active, also an ended payment): runs again from valid_from (default today), missed payments are never requested; new amount, day and end go in the same call; first_due = next payment. Codes: already_active (runs from active_from: follow the reason), no_payment_left (ask until when it should run), end_before_first_payment, day_not_monthly. A new debit day keeps exactly one payment per month (payments already booked or overdue stay on the old day); the result field first_due is the first payment date at the new terms - quote it, never name a month yourself. Rejections for a new day: has_successor (a planned change exists - change that later entry), day_before_start (change the day alone first, then the amount). Status and end apply to the whole payment incl. a planned change (new amount from a future date). Correct a planned change with the same valid_from; code planned_change (planned_from, planned_amount): ask whether to correct it or to delete it first (tool_delete_recurring_payment). Finds paused ones too (ambiguity -> candidates to pick from). ok:false if valid_from is not after the current entry start or the last booked/skipped payment (last_booked), or the end lies before it. A split keeps accounts, status, end date and rhythm of the old entry. until_free_money=true (only for a standing transfer between own accounts, without amount and valid_to): the database ends it with the last transfer before money of savings goals on the source account would be touched ("until the free money is used up"); the card shows the last transfer and tells the user what to do at the end date: add no bank reminder of your own and never say a standing order exists at the bank unless the user said so. executed_by (only for a transfer between own accounts, only when the user says so). Rejections: no_free_money, funding_unknown, source_short, not_running, free_money_beyond_horizon -> say why and ask for an explicit end date instead.',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    payment_name: { type: 'string', required: true, description: 'Exact name of the recurring payment to update' },
    amount: { type: 'string', description: 'New amount per occurrence in the account currency (positive magnitude); applies from valid_from on. Leave empty for pause/resume/end/rename.' },
    valid_from: { type: 'string', description: `Effective date of the new amount, or with status active the day it runs again (${DATE_HINT_FORWARD}) (default today). A new amount: after the current entry start, or exactly the start of a planned change to correct it.` },
    status: { type: 'string', description: 'paused (from today, never with a date), or active to let a paused or ended payment run again. Empty unless the user asks for it' },
    valid_to: { type: 'string', description: `Last day the payment is still valid (inclusive), (${DATE_HINT_FORWARD}) - pass the date the user names, e.g. runs until 2026-12-31 -> 2026-12-31` },
    schedule_day_of_month: { type: 'string', description: 'New debit day 1-28, -1 for last day or -2 for second-to-last day' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    notes: { type: 'string', description: 'New free-text notes' },
    until_free_money: { type: 'string', description: 'true only when the user wants this standing transfer to run until the free money of its source account is used up (the database sets the end); otherwise empty' },
    executed_by: { type: 'string', description: 'bank only when the user says this transfer runs as a standing order at their bank; manual only when the user says they transfer it themselves; otherwise empty (never guess)' },
  },
  action: 'the set_recurring_payment action',
  write: { fn: 'finance.fn_set_recurring_payment', role: 'finance_rw' },
  async params({ payment_name, new_name, ...entry }, ctx) {
    const db = ctx.db.as('finance_rw');
    // Auch pausierte und beendete: Sie lassen sich hier wieder aufnehmen.
    const hit = (await db.one<Hit>('SELECT id, hit_count, candidates FROM finance.fn_resolve_recurring_payment($1, FALSE)', [payment_name]))!;
    if (hit.hit_count !== 1) return ambiguous('Recurring payment', payment_name, hit, 'Ask the user which exact entry (by valid_from / status).');
    const account = (await db.one<{ currency: string; account_label: string; is_first: boolean }>(
      'SELECT a.currency, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label, rp.predecessor_id IS NULL AS is_first FROM finance.recurring_payments rp JOIN finance.accounts a ON a.id = rp.account_id WHERE rp.id = $1', [hit.id]))!;
    return withCard({ ...entry, name: new_name, chat_id: ctx.chatId, recurring_payment_id: hit.id }, { payment_name, asked_from: entry.valid_from, ...account });
  },
  card: (p, v, c) => {
    const { last_execution } = p as JsonObject;
    const day = p.schedule_day_of_month;
    // Ein neuer Tag schiebt den ersten Termin vor oder hinter das genannte Datum; nach einer Pause gilt bis dahin kein alter Betrag.
    // Vor der ersten Zahlung korrigiert (split false): Es gab keinen alten Betrag, der bis dahin gilt.
    const early = !!p.amount && v.split === false && c.is_first && !!v.first_due;
    const fromDue = !!v.first_due && (!!day || early || (!!v.resumed && !c.asked_from));
    // Bloß mitgeschickter Status, an dem sich nichts ändert: keine Zeile, außer er ist die einzige Angabe.
    const other = p.amount || p.name || p.valid_to || day || p.notes || p.until_free_money || p.executed_by;
    const status = (value: typeof p.status) => ({ kind: 'enum' as const, value, enum: 'finance.enum.status' });
    return {
      title: 'finance.hitl.set_recurring_payment', card_kind: 'change',
      lines: lines(
        text('finance.label.payment', c.payment_name),
        !!p.amount && tpl('finance.label.new_amount', v.resumed || early ? 'finance.tpl.new_amount_resumed' : c.asked_from || fromDue ? 'finance.tpl.new_amount_from_date' : 'finance.tpl.new_amount_from_today', {
          amount: { kind: 'money', value: p.amount, currency: c.currency }, date: { kind: 'date', value: fromDue ? v.first_due : p.valid_from } }),
        !!p.name && text('finance.label.new_name', p.name),
        !!p.status && (v.status_before !== v.status_after || !other) && change('core.label.status', status(v.status_before as string), status(v.status_after as string)),
        !!v.resumed && { label: 'finance.label.next_payment', kind: 'date', value: v.first_due },
        !!p.valid_to && { label: 'finance.label.valid_to', kind: 'date', value: p.valid_to },
        !!p.executed_by && { label: 'finance.label.executed_by', kind: 'enum', value: p.executed_by, enum: 'finance.enum.executed_by' },
        !!last_execution && { label: 'finance.label.last_transfer', kind: 'date', value: last_execution },
        !!day && tpl('finance.label.debit_day', domKey(day, null), { day }),
        fromDue && !p.amount && !v.resumed && { label: 'finance.label.effective_from', kind: 'date', value: v.first_due },
        !!p.notes && text('core.label.note', p.notes),
        // Ein Zeitraum besteht aus zwei Schritten: „wieder ab …“ ist hier noch nicht eingetragen.
        (!!p.valid_to || p.status === 'paused') && { kind: 'note', value: 'finance.note.no_auto_resume' },
        freeMoneyNotes(p, v, c.account_label, c.currency),
        dbLines(v),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({ handoff_diff: handoffDiff(r), recurring_payment_id: r.recurring_payment_id, split: r.split, cashflow_coverage: noteOf(r.cashflow_coverage), first_due: r.first_due ?? '' }),
});
