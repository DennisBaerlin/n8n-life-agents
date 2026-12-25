// Ohne Beitrag gibt es keine Abbuchung: Rhythmus, Konto und Tag fehlen dann auch auf der Karte.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, isSet, lines, opt, owner, rhythm, text, tpl } from '../lib/card_lines.ts';
import { findAccount, householdPerson, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Create a new insurance, with its premium as a recurring debit when the premium is known. PREMIUM AS THE USER STATES IT - never convert it: if the user names the amount per debit (e.g. 30 EUR monthly), pass premium_amount plus schedule_unit (required with premium_amount; quarterly = month with schedule_interval 3); if the user names the annual premium (Jahresbeitrag), pass annual_premium (schedule_unit defaults to yearly; with a monthly or quarterly debit the database derives the amount per debit). Pass both only if the user states both. The database derives the annual and monthly values for the overview. Premiums are kept in EUR, so the debit account must be a EUR account. POLICYHOLDER: optionally assign the single household member the policy belongs to (policyholder_person) - the policyholder, or the insured member when the user says it is for or insures someone ("für meine Tochter", "versichert ist Lisa"); there is no separate insured-person field - as the user names them (a first name is enough); leave empty for a joint/household policy. UNKNOWN PREMIUM: never invent an amount or use a placeholder (such as 1). If the user did not give the premium, ask for it once (together with any other missing value, and say it can also be recorded without one); if they do not know it, skip it or do not answer it, create the insurance WITHOUT a premium - leave premium_amount, annual_premium, schedule_unit, schedule_interval, schedule_day_of_month, first_payment_date and debit_account_name empty. It is then shown as premium still missing, the monthly check reminds the user, and tool_set_insurance adds it later. With a premium you MUST capture first_payment_date - the date of the FIRST actual debit (full date). For yearly/quarterly schedules this carries the month AND day (e.g. a premium paid yearly and first debited on 15 November -> 2026-11-15); do NOT just reuse valid_from. Ask the user if they only gave a contract start. Required: name. With a premium also required: premium_amount with schedule_unit or annual_premium, first_payment_date, debit_account_name; valid_from defaults to first_payment_date (without a premium and without a stated start it is today, and it cannot be moved earlier later - pass valid_from whenever the user names the contract start). Optional: policyholder_person, insurance_company, policy_number, notes, schedule_interval (default 1), schedule_day_of_month (only -1 for "last day of month" or -2 for "second-to-last day of month", else leave empty - the day comes from first_payment_date). OPTIONAL estate/emergency-register fields, capture ONLY if the user states them: insurance_type (see enum), beneficiary, coverage_amount (EUR), claim_deadline_hours (the AVB claim-notification deadline in hours).',
  fields: {
    name: { type: 'string', required: true, description: 'Insurance display name (e.g. "Haftpflicht DEVK")' },
    insurance_company: { type: 'string', description: 'Insurance company (optional)' },
    policy_number: { type: 'string', description: 'Policy number (optional)' },
    policyholder_person: { type: 'string', description: 'OPTIONAL: the single household member the policy belongs to - the policyholder, or the insured member if the user names one (as the user names them - a first name is enough; never ask for a surname). Leave EMPTY for a joint/household policy.' },
    premium_amount: { type: 'string', description: 'Premium PER DEBIT in EUR exactly as the user states it (e.g. 30 for 30 EUR monthly). Needs schedule_unit. Leave empty if the user named the annual premium or the premium is unknown (never a placeholder).' },
    annual_premium: { type: 'string', description: 'Annual premium (Jahresbeitrag) in EUR - only if the user states a yearly amount; leave empty otherwise.' },
    schedule_interval: { type: 'number', description: 'Schedule interval as integer (optional, default 1)' },
    schedule_unit: { type: 'string', description: 'How often the premium is debited: day, week, month or year (required with premium_amount; default year with annual_premium)' },
    valid_from: { type: 'string', description: `Contract/policy start date (${DATE_HINT}) (when the cover begins; distinct from the first debit). Optional, defaults to first_payment_date.` },
    first_payment_date: { type: 'string', description: `Date of the FIRST actual debit (${DATE_HINT}) - the recurrence anchor. For yearly/quarterly this carries month+day (e.g. yearly, first debit 15 Nov -> 2026-11-15). Ask the user if only a contract start was given. Leave empty when the premium is unknown.` },
    schedule_day_of_month: { type: 'string', description: 'ONLY set to -1 for "last day of month" or -2 for "second-to-last day of month", or to pin a monthly debit to a fixed day; otherwise leave empty (day comes from first_payment_date)' },
    debit_account_name: { type: 'string', description: 'Exact name of the debit account - needed with a premium; leave empty when the premium is unknown' },
    notes: { type: 'string', description: 'OPTIONAL free-text note the user states about the policy (e.g. tariff details); never a placeholder for a missing premium' },
    insurance_type: { type: 'string', description: 'OPTIONAL insurance class, exactly one of: life, accident, disability, health, care, liability, household, residential_building, legal, vehicle, other. Leave empty if not stated.' },
    beneficiary: { type: 'string', description: 'OPTIONAL named beneficiary (Bezugsberechtigter) entitled to the payout - a named beneficiary overrides the will.' },
    coverage_amount: { type: 'string', description: 'OPTIONAL coverage sum (Versicherungssumme) in EUR.' },
    claim_deadline_hours: { type: 'string', description: 'OPTIONAL claim-notification deadline in HOURS per the policy terms (AVB), e.g. 48 for accidental death. Only if the user states it.' },
  },
  action: 'the create_insurance action',
  write: { fn: 'finance.fn_create_insurance', role: 'finance_rw' },
  async params({ debit_account_name, policyholder_person, ...rest }, ctx) {
    const entry = { ...rest, schedule_interval: rest.schedule_interval ?? 1 };
    const db = ctx.db.as('finance_rw');
    if ((await db.one<{ n: number }>("SELECT COUNT(*)::int AS n FROM finance.insurances WHERE name = $1 AND status = 'active'", [entry.name]))!.n >= 1) {
      return refuse(`An active insurance named '${entry.name}' already exists. I will NOT create a duplicate. To change it use the appropriate update tool; or choose a different name.`);
    }
    const debit = debit_account_name ? await findAccount(ctx, debit_account_name) : null;
    if (debit && debit.hit_count !== 1) return refuse(`Debit account '${debit_account_name}' resolves to ${debit.hit_count} matches. Ask the user which exact account to use.`);
    const read = await db.fn<{ ok: boolean; reason: string; coverage_amount: number | null }>('finance.fn_insurance_fields', entry);
    if (!read.ok) return refuse(read.reason);
    const person = await householdPerson(ctx, policyholder_person, { what: 'policyholder', ask: 'Ask which household member, or leave empty for a joint/household policy.' });
    if ('ok' in person) return person;
    return withCard(
      // coverage_amount wie gelesen: „100.000“ stünde sonst als 100 Euro auf der Karte.
      { ...entry, coverage_amount: read.coverage_amount, policyholder_person_id: person.person_id, debit_account_id: debit?.id },
      { policyholder: person.full_name, debit: debit?.label });
  },
  card: (p, preview, c) => {
    const premium = isSet(preview.premium_amount);
    return {
      title: 'finance.hitl.create_insurance', card_kind: 'create',
      lines: lines(
        text('core.label.name', p.name),
        opt('finance.label.company', p.insurance_company),
        opt('finance.label.policy_number', p.policy_number),
        owner('finance.label.policyholder_person', c.policyholder),
        tpl('finance.label.rate_per_debit', premium ? 'finance.tpl.plain' : 'finance.value.premium_missing', { value: eur(preview.premium_amount) }),
        premium && rhythm('finance.label.payment_mode', p.schedule_interval, p.schedule_unit || 'year'),
        premium && { label: 'finance.label.annual_contribution', ...eur(preview.annual_premium) },
        premium && tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, 'finance.value.relative_to_start'), { day: p.schedule_day_of_month }),
        premium && text('finance.label.debit_account', c.debit),
        { label: 'finance.label.valid_from_contract', kind: 'date', value: p.valid_from },
        premium && { label: 'finance.label.first_debit', kind: 'date', value: p.first_payment_date },
        { label: 'finance.label.insurance_type', kind: 'enum', value: p.insurance_type, enum: 'finance.enum.insurance_type', omit_empty: true },
        { label: 'finance.label.coverage_amount', ...eur(p.coverage_amount), omit_empty: true },
        opt('finance.label.beneficiary', p.beneficiary),
        { ...tpl('finance.label.claim_deadline', p.claim_deadline_hours ? 'finance.tpl.hours' : null, { value: p.claim_deadline_hours }), omit_empty: true },
        opt('core.label.note', p.notes),
        !premium && { kind: 'note', value: 'finance.note.insurance_premium_missing' },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    insurance_id: r.insurance_id, recurring_payment_id: r.recurring_payment_id, monthly_equivalent: r.monthly_equivalent, annual_premium: r.annual_premium, premium_missing: r.premium_missing,
  }),
});
