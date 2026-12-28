import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';
import type { Hit } from '../lib/resolve.ts';

// Über die ganze Kette: Nach einem Betragswechsel gehört der offene Termin oft noch dem alten Glied, und dessen Kennung wird gebucht.
// Mehrere offen oder der genannte nicht: nur candidates. Immer eine Zeile; paused_due = jüngster Termin, den eine Pause übersprungen hat.
const OCCURRENCE = `SELECT o.recurring_payment_id, o.due_date::text AS due_date, o.candidates, rp.amount AS plan_amount, rp.name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label, a.currency,
    (SELECT max(k.due_date)::text FROM finance.recurring_payment_skips k WHERE k.paused AND k.due_date BETWEEN CURRENT_DATE - 90 AND CURRENT_DATE
        AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage($1::int))) AS paused_due
  FROM (VALUES (1)) one LEFT JOIN finance.fn_recurring_open_occurrence($1::int, CURRENT_DATE, $2) o ON true
    LEFT JOIN finance.recurring_payments rp ON rp.id = o.recurring_payment_id LEFT JOIN finance.accounts a ON a.id = rp.account_id`;
interface Occurrence { recurring_payment_id: number | null; due_date: string | null; candidates: Json; plan_amount: string; name: string; account_label: string; currency: string; paused_due: string | null }

export default defineWriteTool({
  description: 'Book a due recurring payment occurrence (standing order, salary, insurance, loan rate) with an ADJUSTED amount for the current period. One open due date is taken automatically - do NOT ask for a date. With several open it books nothing and returns candidates (due date and amount each): ask which one is meant unless the user named its day, or a month with only one of them, never guess. Shows planned vs. actual amount (variance warning if >5%) for confirmation. Use this when the user states the real amount of a recurring item this period (e.g. the electricity standing order was 95 instead of 80). Returns ok:false if the payment is not found, has no open occurrence (already booked or not yet due), or the amount is non-positive. Name the returned due_date in your answer. Inputs: recurring_payment_name, actual_amount (positive magnitude in EUR; the income/expense direction is kept from the plan), due_date (optional). A rejection whose reason says the date lies in the starting balance of an account: nothing was booked; tell the user the account, its date and the next step the reason names, and never retry with another date on your own.',
  fields: {
    recurring_payment_name: { type: 'string', required: true, description: 'Exact name of the recurring payment whose due occurrence to book' },
    actual_amount: { type: 'number', required: true, description: 'The actual amount for this period in the account currency (positive magnitude; direction kept from the plan)' },
    due_date: { type: 'string', description: `Due date meant, only if the user names the day, or one of the candidates once it is clear (${DATE_HINT}); empty otherwise` },
  },
  action: 'the book_recurring_occurrence action',
  write: { fn: 'finance.fn_book_recurring_occurrence', role: 'finance_rw' },
  async params({ recurring_payment_name: name, actual_amount, due_date }, ctx) {
    const db = ctx.db.as('finance_rw');
    const hit = (await db.one<Hit>('SELECT id, hit_count, candidates FROM finance.fn_resolve_recurring_payment($1, TRUE)', [name]))!;
    if (hit.hit_count !== 1) return refuse(`Recurring payment '${name}' resolves to ${hit.hit_count} active matches. Candidates: ${JSON.stringify(hit.candidates)}. Ask the user which exact payment.`);
    const o = (await db.one<Occurrence>(OCCURRENCE, [hit.id, due_date ?? null]))!;
    if (o.due_date) return withCard({ recurring_payment_id: o.recurring_payment_id, due_date: o.due_date, amount: actual_amount }, o);
    if (o.candidates) return refuse(`Nothing was booked: it is not clear which due date of '${name}' is meant. Open due dates with their planned amounts (candidates): ${JSON.stringify(o.candidates)}. If the user already named one of these dates or a month in which only one of them lies, call again with that due_date; otherwise name them all and ask which one is meant.`);
    return refuse(`No open due occurrence for '${name}'. Either already booked for this period or not yet due (90-day window).${o.paused_due ? ` The due date ${o.paused_due} fell into a pause and was skipped: tell the user so.` : ''}`);
  },
  card: (p, preview, o) => {
    // Der Plan trägt ein Vorzeichen, der genannte Betrag nicht.
    const [planned, actual] = [Math.abs(Number(o.plan_amount)), Math.abs(Number(p.amount))];
    return {
      title: 'finance.hitl.book_recurring_occurrence', card_kind: 'book',
      lines: lines(
        text('finance.label.item', o.name),
        text('finance.label.account', o.account_label),
        { label: 'finance.label.due_on', kind: 'date', value: p.due_date },
        { label: 'finance.label.planned', kind: 'money', value: planned, currency: o.currency },
        { label: 'finance.label.actual_book', kind: 'money', value: actual, currency: o.currency },
        Math.abs(actual - planned) / planned > 0.05 && { kind: 'note', value: 'finance.note.deviation_planned' },
        dbLines(preview),
      ),
    };
  },
  result: (r, p) => ({ due_date: p.due_date, transaction_id: r.transaction_id, amount: r.amount, plan_amount: r.plan_amount }),
});
