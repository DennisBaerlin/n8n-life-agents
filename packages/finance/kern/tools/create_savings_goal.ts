import { DATE_HINT, DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, eur, lines, opt, owner, text, tpl } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { householdPerson, oneAccount, refuse } from '../lib/resolve.ts';
import type { Account } from '../lib/resolve.ts';

// Felder, die nur manche Ziele haben: Rücklage einer Immobilie, Notreserve, fortgeführter Dauerauftrag.
interface Effective { reserve_currency?: string; first_payment_defaulted?: boolean; account_label?: string }

export default defineWriteTool({
  description: 'Create a savings goal atomically. The household EMERGENCY RESERVE (Notreserve) is a special goal: kind=emergency_reserve, target as target_amount OR target_months (months of expenses; the database derives the amount from fixed payments plus everyday spending), no target date, no savings plan, reserve_account_name a cash/Tagesgeld account; at most one exists (code reserve_exists -> change it with tool_set_savings_goal), money on further cash accounts is earmarked with tool_book_savings_reservation. What matters is WHERE the money for the goal is (Mittelverwendung): reserve_account_name = the account that holds or receives the money of the goal (cash/Tagesgeld, fixed-deposit, P2P - or a depot when a savings plan funds the goal). If money for the goal ALREADY lies on that account, pass it as already_saved (the absolute amount the user names) - it is earmarked without any transfer. A monthly rate is only needed for what is still missing: RATE/DATE ARE COMPUTED BY THE TOOL - DO NOT CALCULATE EITHER YOURSELF: pass target_amount plus EXACTLY ONE of {target_date, monthly_savings_rate} (with savings plans neither is needed); the tool derives the missing one on the REMAINDER (target - already_saved) and shows it on the card. If already_saved covers the target, the rate is 0, NO recurring payment is created and NO account_name is needed - only the target date (ask for it if missing; a month is enough, e.g. "Januar 2027" = 2027-01-31). If the user says the goal needs no rate, do NOT ask for a debit account. When a rate is needed, account_name = the account it is debited from (it must differ from reserve_account_name); the rate is a TRANSFER into the reserve account. SAVINGS PLANS INTO A DEPOT (e.g. "money goes from my current account to my child\'s cash account and from there by savings plan into the depot"): reserve_account_name = the DEPOT, savings_plan_name = the plan(s) (several comma-separated, all are linked), no account_name, no own rate; the standing transfer to the cash account STAYS as it is (it is not a goal rate - never delete it); when the user says the money of the goal lies in that depot, pass today\'s market value of the depot as already_saved in this same call (read finance.depot_reserve_status.market_value, or one position\'s market_value_eur in finance.depot_holdings_overview if only that position belongs to the goal; do not ask first) - ask only when it is unclear whether the money already in the depot belongs to the goal; without target_date and monthly_savings_rate the tool derives the date from the plans\' monthly amount. After creating it, explain in 2-3 short sentences how it works: each plan purchase adds the amount paid in (booked via the monthly statement check or when the user reports it), the market value is only checked as coverage (the advisor speaks up if the depot falls below the money paid in), and 5 years before the target date the advisor suggests shifting depot money to an account step by step; if the goal is already that close and has more depot money than advised, the card shows the risk with a Take the risk button. If the user gives BOTH date and rate, pass both (the target_date wins). EXISTING STANDING TRANSFER: rejection existing_transfer = a standing transfer already pays into the savings account - do NOT delete it, ask the user whether it IS this goal\'s savings rate: yes -> call again with replace_transfer=true (the goal continues it with its amount and day, it ends then), no -> replace_transfer=false (an additional rate). Pass first_payment_date only if the user names it - empty = the next debit day from today. target_amount must be positive. BENEFICIARY: leave EMPTY normally - the goal then belongs to the owner of the reserve account (household for a joint account); only name a household member (beneficiary_person, a first name is enough) if the goal is FOR someone else, e.g. a child. Without a reserve account the progress cannot be measured, so the tool rejects the goal: ask which account it is or offer to create one with tool_create_account first. Rejections tell the next step: insufficient_free_balance = less money on the account is free than already_saved (tell the user the free amount); a remainder without account_name = ask from which account the rate is debited, or whether more existing money belongs to the goal. MAINTENANCE RESERVE for a property (Instandhaltungsruecklage): pass real_estate_name (the property as stored), target_amount 0 and leave target_date and savings_plan_name EMPTY - it is an ongoing reserve without end; goal_name may stay empty (the tool names it). Its monthly rate is the amount the user names, otherwise the II. BV recommendation from living area and year built (computed by the tool, a lower bound - never calculate it yourself; rejection maintenance_data_missing = ask for area and year built, or for an amount). It needs the reserve account and the debit account like any rate; a repair paid from it later = tool_book_savings_goal_transfer withdrawal. Required: goal_name, target_amount, reserve_account_name and ONE of target_date / monthly_savings_rate (both may be empty when savings_plan_name is given) - for a maintenance reserve only real_estate_name and reserve_account_name. Optional: already_saved, account_name, savings_plan_name, replace_transfer, schedule_day_of_month (-1 = last day of month, -2 = second-to-last day), first_payment_date, goal_type, notes, beneficiary_person, priority (lower = more important, for bottleneck ordering).',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    goal_name: { type: 'string', description: 'Savings goal display name (e.g. "Urlaub 2027"); may stay empty only for a maintenance reserve (the tool names it)' },
    goal_type: { type: 'string', description: 'Goal type in one word of the user language, e.g. Urlaub (optional)' },
    target_amount: { type: 'number', default: 0, description: 'Target savings amount in EUR (positive); leave 0 for a maintenance reserve' },
    target_date: { type: 'string', description: `Target date to reach the goal in (${DATE_HINT}). Give this OR monthly_savings_rate - the tool derives the other. Leave empty if the user stated a monthly amount instead.` },
    monthly_savings_rate: { type: 'string', description: 'Monthly savings amount in EUR (positive) exactly as the user states it. Give this OR target_date - the tool derives the other. Leave empty if the user stated a target date instead.' },
    account_name: { type: 'string', description: 'Exact name of the account the monthly savings rate is debited from - ONLY when a rate is needed (leave EMPTY when already_saved covers the goal or a savings plan funds it)' },
    schedule_day_of_month: { type: 'string', description: 'Day of month 1-28, -1 for last day or -2 for second-to-last day (when the savings rate is debited); leave empty to use the day of first_payment_date' },
    first_payment_date: { type: 'string', description: `Date of the FIRST savings debit (${DATE_HINT_FORWARD}) - only if the user names it; empty = the next debit day from today (do not ask).` },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
    beneficiary_person: { type: 'string', description: 'OPTIONAL: only if the goal is FOR someone other than the owner of the savings account (e.g. a child), named as the user says it (a first name is enough). Leave EMPTY - the goal then belongs to the savings account owner.' },
    reserve_account_name: { type: 'string', required: true, description: 'REQUIRED: exact name of the account that holds or receives the money of the goal (a cash/Tagesgeld, fixed-deposit or P2P account; a depot only together with already_saved or savings_plan_name). A monthly rate becomes a transfer into this account. Must differ from account_name.' },
    priority: { type: 'string', description: 'OPTIONAL: rank for ordering goals when funds are tight - a small integer where LOWER = more important (1 = top priority). Leave EMPTY if the user did not state a priority.' },
    already_saved: { type: 'string', description: 'OPTIONAL: money that ALREADY lies on reserve_account_name for this goal, as the absolute amount the user names (account currency; EUR for a depot). It is earmarked without a transfer. Leave EMPTY if nothing is there yet.' },
    savings_plan_name: { type: 'string', description: 'OPTIONAL: exact name(s) of the existing savings plan(s) that fund this goal, several comma-separated (their buys count toward the goal; then no own monthly rate; without target_date and monthly_savings_rate the date follows from their monthly amount). Leave EMPTY otherwise.' },
    replace_transfer: { type: 'string', description: 'ONLY after the rejection existing_transfer, with the answer of the user: true = the existing standing transfer IS the savings rate of this goal (the goal continues it), false = the goal rate comes on top. Leave EMPTY otherwise.' },
    real_estate_name: { type: 'string', description: 'ONLY for a maintenance reserve (Instandhaltungsruecklage): exact name of the property as stored. Then leave target_amount, target_date and savings_plan_name EMPTY. Leave EMPTY for every other goal.' },
    kind: { type: 'string', description: 'emergency_reserve ONLY for the household emergency reserve (Notreserve / Notgroschen): no target date, no savings plan, money only on cash/Tagesgeld accounts; give target_amount OR target_months. Leave EMPTY for every other goal.' },
    target_months: { type: 'string', description: 'ONLY with kind emergency_reserve: the target as months of expenses as the user states it (e.g. 3); then leave target_amount 0. The amount is derived by the database.' },
  },
  action: 'the create_savings_goal action',
  write: { fn: 'finance.fn_create_savings_goal', role: 'finance_rw' },
  async params({ goal_name, account_name, beneficiary_person, reserve_account_name, savings_plan_name, ...entry }, ctx) {
    const db = ctx.db.as('finance_rw');
    const known = (await db.one<{ hit_count: number }>('SELECT hit_count FROM finance.fn_resolve_savings_goal($1)', [goal_name ?? null]))!;
    if (known.hit_count >= 1) return refuse(`An active savings goal named '${goal_name}' already exists (${known.hit_count} match). I will NOT create a duplicate. To change its target or date, use tool_set_savings_goal; or choose a different name.`);
    const debit = account_name ? await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' }, ['cash', 'p2p']) : null;
    if (debit && 'ok' in debit) return debit;
    const person = await householdPerson(ctx, beneficiary_person, { what: 'beneficiary', ask: 'Ask which household member, or leave empty so the goal belongs to the owner of the savings account.' });
    if ('ok' in person) return person;
    if (!reserve_account_name) return refuse('A savings goal needs a savings account (reserve) where the money is kept - otherwise the progress cannot be measured. Ask the user which account holds or receives the money (cash/Tagesgeld, fixed deposit, P2P, or a depot with a savings plan), or offer to create one with tool_create_account first.');
    const reserve = (await db.one<Account>('SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account($1, finance.fn_goal_earmark_account_types()::text[])', [reserve_account_name]))!;
    if (reserve.hit_count !== 1) return refuse(`The savings account ${reserve_account_name} could not be uniquely resolved (${reserve.hit_count} match(es)). Candidates: ${JSON.stringify(reserve.candidates)}. Ask which exact cash/Tagesgeld, fixed-deposit, P2P or depot account.`);
    return withCard(
      { ...entry, chat_id: ctx.chatId, name: goal_name, account_id: debit?.id, beneficiary_person_id: person.person_id, reserve_account_id: reserve.id, savings_plan: savings_plan_name },
      { debit: debit?.label, reserve: reserve.label });
  },
  card: (p, preview, c) => {
    const effective = preview.effective as Effective;
    const rate = eur(preview.monthly_rate);
    const hasRate = Number(preview.monthly_rate) > 0 && !p.savings_plan;
    const maintenance = !!p.real_estate_name;
    const emergency = p.kind === 'emergency_reserve';
    const continued = String(p.replace_transfer);
    const debitDay = domKey(p.schedule_day_of_month, 'finance.value.relative_to_start');
    return {
      title: 'finance.hitl.create_savings_goal', card_kind: 'create', approve_key: preview.card_approve_key as string | undefined,
      lines: lines(
        text('core.label.name', p.name),
        emergency && { label: 'finance.label.reserve_kind', kind: 'key', value: 'finance.value.emergency_reserve' },
        opt('finance.label.goal_type', p.goal_type),
        maintenance && text('finance.label.real_estate', p.real_estate_name),
        !maintenance && !(emergency && !Number(p.target_amount)) && { label: 'finance.label.target_amount', ...eur(p.target_amount) },
        emergency && !!p.target_months && { label: 'finance.label.target_months', kind: 'number', value: p.target_months, digits: 1 },
        !maintenance && !emergency && { label: 'finance.label.target_date', kind: 'date', value: preview.target_date },
        { label: 'finance.label.already_saved', kind: 'money', value: p.already_saved || null, currency: effective.reserve_currency || 'EUR', omit_empty: true },
        hasRate && (maintenance || emergency ? { label: 'finance.label.monthly_savings_rate', ...rate }
          : tpl('finance.label.monthly_savings_rate', 'finance.tpl.rate_computed', { value: rate, months: preview.months })),
        !hasRate && !p.savings_plan && { label: 'finance.label.monthly_savings_rate', ...eur(0) },
        opt('finance.label.link_savings_plan', p.savings_plan),
        { label: 'finance.label.standing_transfer', kind: 'key', omit_empty: true,
          value: continued === 'true' ? 'finance.value.transfer_continued' : continued === 'false' ? 'finance.value.transfer_additional' : null },
        // Ein fortgeführter Dauerauftrag bringt sein eigenes Konto mit.
        hasRate && text('finance.label.debit_account', effective.account_label || c.debit),
        hasRate ? tpl('finance.label.reserve_pot', 'finance.tpl.reserve_pot', { name: c.reserve }) : text('finance.label.reserve_pot', c.reserve),
        hasRate && tpl('finance.label.debit_day', debitDay === 'finance.tpl.day_of_month' ? 'finance.tpl.day_ordinal' : debitDay, { day: p.schedule_day_of_month }),
        hasRate && { label: 'finance.label.first_booking', kind: 'date', value: p.first_payment_date, is_default: effective.first_payment_defaulted === true || !p.first_payment_date },
        owner('finance.label.beneficiary_person', preview.beneficiary_name),
        { ...tpl('finance.label.priority', p.priority ? 'finance.tpl.priority_hint' : null, { value: p.priority }), omit_empty: true },
        opt('core.label.note', p.notes),
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => {
    const risk = r.depot_risk as { reminder_month?: string | null } | undefined;
    return {
      handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '',
      depot_risk_recorded: !!risk, depot_risk_reminder_month: risk?.reminder_month || '', goal_id: r.goal_id, recurring_payment_id: r.recurring_payment_id, monthly_rate: r.monthly_rate,
      target_date: r.target_date, current_amount: r.current_amount, savings_plan_id: r.savings_plan_id, required_monthly_rate: r.required_monthly_rate, plan_monthly_amount: r.plan_monthly_amount,
      replaced_transfer_id: r.replaced_transfer_id, savings_squeeze: (r.savings_squeeze as JsonObject | undefined)?.note ?? '', recommended_monthly: r.recommended_monthly,
    };
  },
});
