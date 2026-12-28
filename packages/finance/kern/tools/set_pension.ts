// Altersvorsorge ändern: Wert, Beitrag, Status und Stammdaten. Zwilling von packages/finance/build/workflows/tools/set_pension.ps1.
import { DATE_HINT, DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard, type CardValue } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, text } from '../lib/card_lines.ts';
import { change, changePlanned, nextDue } from '../lib/change_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { ambiguous, findAccount, householdPerson, refuse, type Hit } from '../lib/resolve.ts';
import { newRhythm, type Rhythm } from './set_insurance.ts';

const status = (value: CardValue) => ({ kind: 'enum', value, enum: 'finance.enum.status' });

interface Stored extends Hit, Rhythm { current_value: number | null; status: string | null }

export default defineWriteTool({
  description: 'Update an EXISTING retirement provision (Altersvorsorge): update its value (current_value = Rückkaufswert/Deckungskapital; date auto-stamped today if omitted), guaranteed monthly pension, retirement start date, provider/contract, assign/retag the owner (owner_person), rename, set status (active/paused/paid_out), or notes. Status paused/paid_out also pauses the linked contribution so it leaves the cashflow; active runs it again (next_due, else first_due = next debit). Change the CONTRIBUTION as the user states it: contribution_amount per debit, never convert it; it takes effect from effective_from (only if the user names a date) or else from the next due debit, the old contribution stays in the history, and the result names first_due and the monthly value - state those, never calculate. To correct or take back a planned change, pass the amount that should apply instead, without a date. Code planned_change: ask which one, then effective_from = its date, one call per change. Say from which day it applies (first_due) and what earlier_planned (still before it) and later_planned bring. Change the rhythm (schedule_unit/schedule_interval) only together with the new amount per debit. Contributions stop (Beitragsfreistellung, the user no longer pays in) -> status paused, never contribution_amount 0. A provision recorded WITHOUT a contribution: pass contribution_amount plus effective_from (date of its first debit) and debit_account_name - ask for whatever is missing. A NEW STATEMENT of ANY pension type (Renteninformation, bAV/VBL Standmitteilung, also pasted as text: Anwartschaft/erreichter Anspruch as of a reference date, Hochrechnung, Erwerbsminderungsrente) is never an update here - it is kept with its date: PDF/photo -> tool_extract_finance_document; pasted text -> tool_import_stage_rows with one pension_statement row (pension = the existing name, statement_date = the printed reference date). guaranteed_monthly_pension is ONLY a payout the contract guarantees at retirement, never an Anwartschaft earned so far. STATUTORY pension: no current_value and no guaranteed_monthly_pension (ok:false). Only passed fields change (you cannot clear the owner back to household here). Resolve by exact name (ambiguity -> candidates). Returns ok:false if current_value is negative or the contribution is not positive.',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    pension_name: { type: 'string', required: true, description: 'Exact name of the provision to update' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    current_value: { type: 'string', description: 'New accumulated value in EUR (Rückkaufswert/Deckungskapital)' },
    value_updated_at: { type: 'string', description: `Valuation date (${DATE_HINT}) (optional; defaults to today when current_value changes)` },
    guaranteed_monthly_pension: { type: 'string', description: 'Monthly payout in EUR the contract GUARANTEES at retirement. Never an Anwartschaft or claim earned so far - that is a pension_statement via the import' },
    retirement_start_date: { type: 'string', description: `Expected start of payout (${DATE_HINT})` },
    provider: { type: 'string', description: 'Provider/insurer (Anbieter/Versorgungsträger)' },
    contract_number: { type: 'string', description: 'Contract or policy number' },
    owner_person: { type: 'string', description: 'Assign the single household member this provision belongs to (as the user names them - a first name is enough; never ask for a surname). Omit to leave unchanged.' },
    status: { type: 'string', description: 'active, paused or paid_out' },
    notes: { type: 'string', description: 'New free-text notes' },
    contribution_amount: { type: 'string', description: 'New contribution PER DEBIT in EUR exactly as the user states it (positive; never 0)' },
    effective_from: { type: 'string', description: `First debit with the new contribution (${DATE_HINT_FORWARD}) - only if the user names it (empty = planned change, else next due debit; several planned: leave it empty too, never pick one yourself); new rhythm: the 1st = that month, usual debit day; for a provision without a contribution yet: the date of its first debit (required then)` },
    schedule_interval: { type: 'string', description: 'Every N units (only together with contribution_amount; empty with a unit = every 1 unit, e.g. monthly)' },
    schedule_unit: { type: 'string', description: 'day, week, month or year (only together with contribution_amount)' },
    debit_account_name: { type: 'string', description: 'Exact name of the debit account - ONLY when adding the first contribution to a provision that has none yet' },
  },
  action: 'the set_pension action',
  write: { fn: 'finance.fn_set_pension', role: 'finance_rw' },
  async params({ pension_name, new_name, owner_person, debit_account_name, ...facts }, ctx) {
    const cur = (await ctx.db.as('finance_rw').one<Stored>(
      `SELECT r.id, r.hit_count, r.candidates, p.current_value, p.status::text AS status, rc.schedule_interval, rc.schedule_unit::text AS schedule_unit
         FROM finance.fn_resolve_pension($1, NULL) r LEFT JOIN finance.pension p ON p.id = r.id
         LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(p.recurring_payment_id, current_date)`, [pension_name]))!;
    if (cur.hit_count !== 1) return ambiguous('Pension', pension_name, cur, 'Ask the user which exact provision.');
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    const debit = debit_account_name ? await findAccount(ctx, debit_account_name) : null;
    if (debit && debit.hit_count !== 1) return refuse(`Debit account '${debit_account_name}' resolves to ${debit.hit_count} matches. Ask the user which exact account to use.`);
    return withCard({ ...facts, chat_id: ctx.chatId, pension_id: cur.id, name: new_name, owner_person_id: person.person_id, debit_account_id: debit?.id },
      { pension: pension_name, cur, owner: person.full_name, debit: debit?.label });
  },
  card(p, preview, c) {
    // Nur aus dem Probelauf: Bleibt der Beitrag gleich, nennt er keinen, und die Zeilen entfallen.
    const { contribution_amount: amount, previous_contribution_amount: before, monthly_contribution: monthly } = preview;
    return {
      title: 'finance.hitl.set_pension', card_kind: 'change',
      lines: lines(
        text('finance.label.provision', c.pension),
        !!p.name && text('finance.label.new_name', p.name),
        !!amount && (before ? changePlanned('finance.label.rate_per_debit', eur(before), eur(amount), preview.previous_planned) : { label: 'finance.label.rate_per_debit', ...eur(amount) }),
        newRhythm(p, c.cur, preview),
        !!monthly && monthly !== amount && { label: 'finance.label.monthly_equivalent', ...eur(monthly) },
        !!amount && { label: 'finance.label.effective_from', kind: 'date', value: preview.first_due, omit_empty: true },
        !!c.debit && text('finance.label.debit_account', c.debit),
        // Nach dem Probelauf eine Zahl: Auch die 0 wird gespeichert, also steht sie auf der Karte.
        p.current_value !== undefined && change('finance.label.value', eur(c.cur.current_value), eur(p.current_value)),
        !!p.value_updated_at && { label: 'finance.label.valuation_date', kind: 'date', value: p.value_updated_at },
        p.guaranteed_monthly_pension !== undefined && { label: 'finance.label.guaranteed_monthly_pension', ...eur(p.guaranteed_monthly_pension) },
        !!p.retirement_start_date && { label: 'finance.label.retirement_start', kind: 'date', value: p.retirement_start_date },
        !!p.provider && text('finance.label.provider', p.provider),
        !!p.contract_number && text('finance.label.contract_number', p.contract_number),
        !!c.owner && text('finance.label.owner_person', c.owner),
        !!p.status && change('core.label.status', status(c.cur.status), status(p.status)),
        nextDue('finance.label.next_payment', preview.next_due, preview.next_due_amount),
        !!p.notes && text('core.label.note', p.notes),
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({
    handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '', pension_id: r.pension_id, recurring_payment_id: r.recurring_payment_id,
    contribution_amount: r.contribution_amount, monthly_contribution: r.monthly_contribution, first_due: r.first_due, next_due: r.next_due, next_due_amount: r.next_due_amount,
    earlier_planned: r.earlier_planned, later_planned: r.later_planned,
  }),
});
