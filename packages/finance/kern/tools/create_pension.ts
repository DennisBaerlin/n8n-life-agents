import { DATE_HINT, DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, isSet, lines, opt, owner, rhythm, text, tpl } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { householdPerson, oneAccount, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Record a retirement provision (Altersvorsorge) as a net-worth asset. pension_type one of: statutory (gesetzliche Rente), occupational (bAV), riester, ruerup, private (private Rentenversicherung). current_value = current accumulated value (Rückkaufswert/Deckungskapital). FIGURES FROM A STATEMENT of ANY pension type (Renteninformation, bAV/VBL/Riester/Ruerup Standmitteilung or Versorgungskonto, also pasted as text: a claim earned so far as of a reference date = Anwartschaft/erreichter Anspruch, Hochrechnung, Erwerbsminderungsrente) are a DATED pension statement, never fields of this tool: PDF/photo -> tool_extract_finance_document; pasted text -> tool_import_stage_rows with a pension row (only if the provision does not exist yet) plus a pension_statement row (pension = its name, statement_date = the printed reference date, reached_claim/projection/em_monthly as printed, other printed details such as Versorgungspunkte in notes). guaranteed_monthly_pension is ONLY a payout the contract guarantees at retirement (e.g. the garantierte Rente of a private Rentenversicherung), never an Anwartschaft earned so far. STATUTORY (gesetzliche Rente): leave current_value and guaranteed_monthly_pension empty, and a person has at most one active statutory pension (a second one -> ok:false naming the existing one). Optionally record a contribution (Beitrag) as the user states it: the amount per debit (contribution_amount, positive), how often it is debited (schedule_unit/schedule_interval, default monthly - never convert it to a monthly value) AND debit_account_name (the cash account it is paid from) - it is booked as a recurring expense in the cashflow. If contribution_amount is given without a debit account the tool returns ok:false and asks for the account - relay that and ask. OWNER: optionally assign the single household member this provision belongs to (owner_person) as the user names them (a first name is enough); leave empty for joint/household.',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    name: { type: 'string', required: true, description: 'Display name (e.g. Eichenversicherung Ruerup, DRV gesetzlich)' },
    pension_type: { type: 'string', required: true, description: 'One of: statutory, occupational, riester, ruerup, private' },
    provider: { type: 'string', description: 'Provider/insurer (Anbieter/Versorgungsträger)' },
    contract_number: { type: 'string', description: 'Contract or policy number' },
    owner_person: { type: 'string', description: 'OPTIONAL: the single household member this provision belongs to (as the user names them - a first name is enough; never ask for a surname). Leave EMPTY for a joint/household provision.' },
    current_value: { type: 'string', description: 'Current accumulated value in EUR (Rückkaufswert/Deckungskapital). Empty if unknown.' },
    value_updated_at: { type: 'string', description: `Date the value is as of, only if the user names one (${DATE_HINT}); empty = today` },
    guaranteed_monthly_pension: { type: 'string', description: 'Monthly payout in EUR the contract GUARANTEES at retirement (optional). Never an Anwartschaft or claim earned so far - that is a pension_statement via the import' },
    retirement_start_date: { type: 'string', description: `Expected start of payout (${DATE_HINT}) (optional)` },
    contribution_amount: { type: 'string', description: 'Contribution PER DEBIT in EUR as the user states it, positive. If set, debit_account_name is required.' },
    schedule_unit: { type: 'string', description: 'How often the contribution is debited: month (default), or year; quarterly = month with schedule_interval 3' },
    schedule_interval: { type: 'string', description: 'Every N units (optional, default 1)' },
    debit_account_name: { type: 'string', description: 'Cash account the contribution is paid from (required if contribution_amount set)' },
    schedule_day_of_month: { type: 'string', description: 'Contribution debit day 1-28, -1 for last day or -2 for second-to-last day (optional)' },
    first_payment_date: { type: 'string', description: `First contribution debit date (${DATE_HINT_FORWARD}) (required for a contribution that is not debited every month, otherwise optional)` },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
  },
  action: 'the create_pension action',
  write: { fn: 'finance.fn_create_pension', role: 'finance_rw' },
  async params({ debit_account_name, owner_person, ...entry }, ctx) {
    const known = (await ctx.db.as('finance_rw').one<{ n: number }>("SELECT COUNT(*)::int AS n FROM finance.pension WHERE name = $1 AND status = 'active'", [entry.name]))!;
    if (known.n >= 1) return refuse(`An active pension named '${entry.name}' already exists. I will NOT create a duplicate. Choose a different name or update the existing one.`);
    const debit = debit_account_name ? await oneAccount(ctx, debit_account_name,
      { what: 'Debit account', ask: 'Ask the user the exact cash account for the contribution (or omit the contribution).' }, ['cash']) : null;
    if (debit && 'ok' in debit) return debit;
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask which household member, or leave empty for a joint/household provision.' });
    if ('ok' in person) return person;
    return withCard({ ...entry, chat_id: ctx.chatId, debit_account_id: debit?.id, owner_person_id: person.person_id }, { owner: person.full_name, debit: debit?.label });
  },
  card: (p, preview, c) => {
    const contribution = isSet(p.contribution_amount);
    return {
      title: 'finance.hitl.create_pension', card_kind: 'create',
      lines: lines(
        text('core.label.name', p.name),
        { label: 'finance.label.kind', kind: 'enum', value: p.pension_type, enum: 'finance.enum.pension_type' },
        opt('finance.label.provider', p.provider),
        opt('finance.label.contract_number', p.contract_number),
        owner('finance.label.owner_person', c.owner),
        tpl('finance.label.current_value', p.current_value ? 'finance.tpl.plain' : 'finance.value.unknown', { value: eur(p.current_value) }),
        { label: 'finance.label.valuation_date', kind: 'date', value: p.value_updated_at, omit_empty: true },
        { label: 'finance.label.guaranteed_monthly_pension', ...eur(p.guaranteed_monthly_pension), omit_empty: true },
        { label: 'finance.label.retirement_start', kind: 'date', value: p.retirement_start_date, omit_empty: true },
        tpl('finance.label.rate_per_debit', contribution ? 'finance.tpl.plain' : 'finance.value.none_parens', { value: eur(p.contribution_amount) }),
        contribution && rhythm('finance.label.payment_mode', p.schedule_interval, p.schedule_unit || 'month'),
        contribution && text('finance.label.debit_account', c.debit),
        contribution && { label: 'finance.label.first_debit', kind: 'date', value: p.first_payment_date },
        contribution && tpl('finance.label.debit_day', domKey(p.schedule_day_of_month, 'finance.value.relative_to_start'), { day: p.schedule_day_of_month }),
        opt('finance.label.notes', p.notes),
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({
    handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '', pension_id: r.pension_id, recurring_payment_id: r.recurring_payment_id,
  }),
});
