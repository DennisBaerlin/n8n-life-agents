// Versicherung ändern, samt Beitrag, Kündigung und Wieder-Aufnahme. Zwilling von packages/finance/build/workflows/tools/set_insurance.ps1.
import { DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard, type CardLine, type CardValue, type JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, lines, rhythm, text, tpl } from '../lib/card_lines.ts';
import { change, changePlanned, nextDue } from '../lib/change_lines.ts';
import { ambiguous, findAccount, householdPerson, refuse, type Hit } from '../lib/resolve.ts';

const status = (value: CardValue) => ({ kind: 'enum', value, enum: 'finance.enum.insurance_status' });

export interface Rhythm { schedule_interval?: string | number | null; schedule_unit?: string | null }
// Zahlweise nach der Änderung, aus dem Probelauf: wenn sie genannt ist oder von der heutigen abweicht, denn eine geplante Änderung kann eine
// andere haben.
export function newRhythm(named: Rhythm, today: Rhythm, preview: JsonObject): CardLine | false {
  const { schedule_interval: every, schedule_unit: unit } = preview;
  const differs = !!today.schedule_unit && (unit !== today.schedule_unit || Number(every) !== Number(today.schedule_interval));
  return !!unit && (!!named.schedule_unit || !!named.schedule_interval || differs) && rhythm('finance.label.payment_mode', every, unit);
}

interface Stored extends Hit, Rhythm { status: string | null }

export default defineWriteTool({
  description: 'Update an EXISTING insurance: change the premium AS THE USER STATES IT - premium_amount (per debit) or annual_premium (if they name the yearly amount), never convert it; the new premium takes effect from effective_from (if the user names a date) or else from the next due debit, and the old premium stays in the history. To correct or take back a planned change, pass the amount that should apply instead, without a date. Code planned_change: ask which one, then effective_from = its date, one call per change. Say from which day it applies (effective_from) and what earlier_planned (still before it) and later_planned bring. A policy recorded WITHOUT a premium (premium still missing in active_insurances): pass the premium plus effective_from (the date of its first debit) and debit_account_name; ask for whatever of these is missing. Change the payment rhythm (schedule_unit/schedule_interval) only together with the new amount per debit - ask for it if missing. Cancel it (status=cancelled or expired plus valid_to as the last contract day -> the premium leaves the cashflow from that day), take it back or restart it (status=active: the premium runs again, first_due = next debit, nothing in between is charged; an end still ahead is lifted unless you pass a new valid_to), edit policy details, assign/retag the policyholder (policyholder_person), or rename (the premium debit is renamed too). Only passed fields change; a field cannot be cleared here. Resolve by exact name (ambiguity -> candidates). Estate/emergency-register fields (insurance_type, beneficiary, coverage_amount, claim_deadline_hours) ONLY if the user states them. Returns ok:false if the premium is non-positive or inconsistent, or a new rhythm comes without an amount.',
  fields: {
    insurance_name: { type: 'string', required: true, description: 'Exact name of the insurance to update' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    premium_amount: { type: 'string', description: 'New premium PER DEBIT in EUR exactly as the user states it (positive)' },
    annual_premium: { type: 'string', description: 'New annual premium in EUR - only if the user names a yearly amount' },
    schedule_interval: { type: 'string', description: 'Every N units (empty with a unit = every 1 unit, e.g. monthly)' },
    schedule_unit: { type: 'string', description: 'day, week, month or year (only together with the new amount per debit)' },
    schedule_day_of_month: { type: 'string', description: 'Debit day 1-28, -1 for last day or -2 for second-to-last day' },
    effective_from: { type: 'string', description: `First debit with the new premium (${DATE_HINT_FORWARD}) - only if the user names it (empty = planned change, else next due debit; several planned: leave it empty too, never pick one yourself); new rhythm: the 1st = that month, usual debit day; for a policy without a premium yet: the date of its first debit (required then)` },
    debit_account_name: { type: 'string', description: 'Exact name of the debit account - ONLY when adding the premium to a policy that has none yet' },
    valid_to: { type: 'string', description: `Last day the contract is still valid (inclusive), (${DATE_HINT_FORWARD}) (set when cancelling)` },
    status: { type: 'string', description: 'active, cancelled or expired' },
    insurance_company: { type: 'string', description: 'New insurance company' },
    policy_number: { type: 'string', description: 'New policy number' },
    policyholder_person: { type: 'string', description: 'Assign the single household member the policy belongs to - the policyholder or the insured member (as the user names them - a first name is enough; never ask for a surname). Omit to leave unchanged.' },
    notes: { type: 'string', description: 'New free-text notes' },
    insurance_type: { type: 'string', description: 'OPTIONAL insurance class, exactly one of: life, accident, disability, health, care, liability, household, residential_building, legal, vehicle, other. Leave empty to leave unchanged.' },
    beneficiary: { type: 'string', description: 'OPTIONAL named beneficiary (Bezugsberechtigter) entitled to the payout - a named beneficiary overrides the will.' },
    coverage_amount: { type: 'string', description: 'OPTIONAL coverage sum (Versicherungssumme) in EUR.' },
    claim_deadline_hours: { type: 'string', description: 'OPTIONAL claim-notification deadline in HOURS per the policy terms (AVB), e.g. 48 for accidental death.' },
  },
  action: 'the set_insurance action',
  write: { fn: 'finance.fn_set_insurance', role: 'finance_rw' },
  async params({ insurance_name, new_name, policyholder_person, debit_account_name, ...facts }, ctx) {
    const db = ctx.db.as('finance_rw');
    const cur = (await db.one<Stored>(
      `SELECT r.id, r.hit_count, r.candidates, i.status::text AS status, rc.schedule_interval, rc.schedule_unit::text AS schedule_unit
         FROM finance.fn_resolve_insurance($1, NULL) r LEFT JOIN finance.insurances i ON i.id = r.id
         LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(i.recurring_payment_id, current_date)`, [insurance_name]))!;
    if (cur.hit_count !== 1) return ambiguous('Insurance', insurance_name, cur, 'Ask the user which exact policy.');
    // Den Beitrag prüft erst der Probelauf: Nur er weiß, ob der heutige oder ein geplanter Rhythmus gilt.
    const { coverage_amount, claim_deadline_hours, insurance_type } = facts;
    const read = (await db.one<{ reason: string | null; coverage: number | null }>(
      `SELECT COALESCE(r, CASE WHEN (f->>'ok')::boolean THEN NULL ELSE f->>'reason' END) AS reason, (f->>'coverage_amount')::numeric AS coverage
         FROM finance.fn_insurance_fields($1::jsonb) AS f, finance.fn_enum_reason('finance.insurance_status'::regtype, $2, 'status') AS r`,
      [JSON.stringify({ coverage_amount, claim_deadline_hours, insurance_type }), facts.status ?? null]))!;
    if (read.reason !== null) return refuse(read.reason);
    const person = await householdPerson(ctx, policyholder_person, { what: 'policyholder', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    const debit = debit_account_name ? await findAccount(ctx, debit_account_name) : null;
    if (debit && debit.hit_count !== 1) return refuse(`Debit account '${debit_account_name}' resolves to ${debit.hit_count} matches. Ask the user which exact account to use.`);
    return withCard({ ...facts, insurance_id: cur.id, name: new_name, policyholder_person_id: person.person_id, debit_account_id: debit?.id },
      { insurance: insurance_name, cur, coverage: read.coverage, policyholder: person.full_name, debit: debit?.label });
  },
  card(p, preview, c) {
    const changed = (label: string, from: CardValue, to: CardValue) => !!preview.premium_amount && changePlanned(label, eur(from), eur(to), preview.previous_planned);
    return {
      title: 'finance.hitl.set_insurance', card_kind: 'change',
      lines: lines(
        text('finance.label.insurance', c.insurance),
        !!p.name && text('finance.label.new_name', p.name),
        changed('finance.label.rate_per_debit', preview.previous_premium_amount, preview.premium_amount),
        newRhythm(p, c.cur, preview),
        changed('finance.label.annual_contribution', preview.previous_annual_premium, preview.annual_premium),
        !!p.schedule_day_of_month && tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, null), { day: p.schedule_day_of_month }),
        !!(p.premium_amount || p.annual_premium || p.schedule_day_of_month) && { label: 'finance.label.effective_from', kind: 'date', value: preview.effective_from, omit_empty: true },
        !!c.debit && text('finance.label.debit_account', c.debit),
        !!c.policyholder && text('finance.label.policyholder_person', c.policyholder),
        !!p.insurance_company && text('finance.label.company', p.insurance_company),
        !!p.policy_number && text('finance.label.policy_number', p.policy_number),
        !!p.insurance_type && { label: 'finance.label.insurance_type', kind: 'enum', value: p.insurance_type, enum: 'finance.enum.insurance_type' },
        !!p.coverage_amount && { label: 'finance.label.coverage_amount', ...eur(c.coverage) },
        !!p.beneficiary && text('finance.label.beneficiary', p.beneficiary),
        !!p.claim_deadline_hours && tpl('finance.label.claim_deadline', 'finance.tpl.hours', { value: p.claim_deadline_hours }),
        !!p.status && change('core.label.status', status(c.cur.status), status(p.status)),
        nextDue('finance.label.next_payment', preview.first_due, preview.first_due_amount, { notOn: preview.effective_from }),
        !!p.valid_to && { label: 'finance.label.valid_to', kind: 'date', value: p.valid_to },
        !!p.notes && text('core.label.note', p.notes),
        (p.status === 'cancelled' || p.status === 'expired') && { kind: 'note', value: 'finance.note.set_insurance_pause' },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    insurance_id: r.insurance_id, recurring_payment_id: r.recurring_payment_id, effective_from: r.effective_from, first_due: r.first_due, first_due_amount: r.first_due_amount,
    earlier_planned: r.earlier_planned, later_planned: r.later_planned,
  }),
});
