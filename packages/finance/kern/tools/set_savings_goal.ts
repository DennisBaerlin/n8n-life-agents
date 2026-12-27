import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, text, tpl } from '../lib/card_lines.ts';
import { change } from '../lib/change_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { ambiguous, findAccount, householdPerson, refuse } from '../lib/resolve.ts';
import type { Account, Hit } from '../lib/resolve.ts';

const unresolved = (what: string, name: string, hit: Hit, ask: string) =>
  refuse(`The ${what} '${name}' could not be uniquely resolved (${hit.hit_count} match(es)). Candidates: ${JSON.stringify(hit.candidates)}. ${ask}`);
// Schreibweisen, die die fn als Ja liest.
const YES = ['true', 't', 'yes', 'y', 'on', '1'];

export default defineWriteTool({
  description: 'Update an EXISTING savings goal (also the emergency reserve: target_amount or target_months, monthly_savings_rate; kind=emergency_reserve turns an existing goal into it): change the target amount, target date, rename, or notes. To CLOSE a goal - mark it completed (the reserve was spent) or cancelled (abandoned) - use tool_close_savings_goal instead (it enforces the reserve check and frees the allocations); only use status=active here to RE-OPEN a previously closed goal. When you change the target amount or date, the monthly savings rate is recomputed over the REMAINING amount and REMAINING time (not total/total) and the linked recurring savings rate is updated; a goal that is already covered can still change its date or amount (covered=true, no rate change). If the goal has NO running rate and money is still missing, the result says code no_rate_running with required_monthly_rate - tell the user; if they want a rate, call again as rate_note says (account_name = debit account, paid into the reserve account); if a standing transfer from that account already pays into the reserve account the result is existing_transfer - do NOT delete it, ask whether it IS the goal rate and call again with replace_transfer=true (the goal continues it) or false (additional rate). Only passed fields change. You can also assign/retag the beneficiary (beneficiary_person, e.g. a child) as the user names them (a first name is enough); omit to leave unchanged. You can also set/change the reserve account (reserve_account_name): the monthly rate then becomes a transfer into that Topf and future rates land there - already tagged bookings stay assigned to the goal and keep counting (nothing is reset). You can also LINK or UNLINK a savings plan as a funding source of this goal (link_savings_plan_name / unlink_savings_plan_name): once a savings plan is linked, each of its automated stock/ETF/crypto buys feeds the depot share of this goal reserve (recorded in the goal reserve journal; money that already belonged to the goal on the settlement account is moved, new money counts as saved). A goal can have several linked savings plans. Use this when the user says e.g. "fund my Auto goal with my MSCI-World savings plan". Resolve by exact name (ambiguity -> candidates). You can also set the priority (a small integer, lower = more important) used to order goals when funds are tight. You can also STOP all contributions to this goal (stop_funders=true) when the goal is reached but NOT yet spent: this pauses the cash savings rate AND every linked savings plan, while the goal and its reserve stay untouched (reached is not spent). DEPOT MONEY OF A GOAL NEEDED WITHIN 5 YEARS: when the user says it should stay like this (das bleibt so), call with depot_risk_accepted=true - the card shows the risk with a Take the risk button and the decision is recorded; when the user wants the reminders back (erinnere mich wieder), call with depot_risk_accepted=false. The result field depot_risk_recorded=true means the decision is saved; false means nothing was saved (e.g. a missing exchange rate) - say so. Codes: no_depot_risk = nothing to accept, already_accepted = already decided, no_depot_risk_decision = nothing to revoke, depot_risk_alone = revoke in its own call, then the other change. Returns ok:false if the target is non-positive, the target date is not in the future, the reserve account equals the funding account, a new rate has no reserve account, or a savings plan to link/unlink is not found / not linked to this goal. Money that already lies on an account for the goal is earmarked with tool_book_savings_reservation, not here. MAINTENANCE RESERVE (a goal linked to a property, no target amount or date): target_amount, target_date and link_savings_plan_name are rejected; change its rate with monthly_savings_rate (with no rate running, pass account_name to start one - empty monthly_savings_rate = the II. BV recommendation computed by the tool).',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    goal_name: { type: 'string', required: true, description: 'Exact name of the savings goal to update' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    target_amount: { type: 'string', description: 'New target amount in EUR' },
    target_date: { type: 'string', description: `New target date (${DATE_HINT})` },
    status: { type: 'string', description: 'Set to active to RE-OPEN a previously closed goal. To complete (reserve spent) or cancel a goal, use tool_close_savings_goal instead - do not set those here.' },
    notes: { type: 'string', description: 'New free-text notes' },
    beneficiary_person: { type: 'string', description: 'Assign the household member this goal is FOR (the beneficiary, named as the user says it (a first name is enough)). Omit to leave unchanged.' },
    reserve_account_name: { type: 'string', description: 'OPTIONAL: name of the reserve account (Topf: a cash/Tagesgeld, fixed-deposit or P2P account) the monthly rate should transfer into. Must differ from the funding account. Omit to leave unchanged.' },
    priority: { type: 'string', description: 'OPTIONAL: rank for ordering goals when funds are tight - a small integer where LOWER = more important (1 = top priority). Omit to leave unchanged.' },
    link_savings_plan_name: { type: 'string', description: 'OPTIONAL: exact name of a savings plan to LINK as a funding source of this goal (its automated buys then feed the goal depot reserve). Omit if not linking.' },
    unlink_savings_plan_name: { type: 'string', description: 'OPTIONAL: exact name of a savings plan to UNLINK from this goal (it stops feeding the reserve; existing journal entries stay). Omit if not unlinking.' },
    stop_funders: { type: 'string', description: 'OPTIONAL: set to true to STOP all contributions to this goal (pauses the cash savings rate AND every linked savings plan; the goal and its reserve stay untouched). Use when the goal is reached but not yet spent. Omit to leave funding running.' },
    replace_transfer: { type: 'string', description: 'ONLY after the rejection existing_transfer, with the answer of the user: true = the existing standing transfer IS the savings rate of this goal (the goal continues it), false = an additional rate. Leave EMPTY otherwise.' },
    account_name: { type: 'string', description: 'OPTIONAL: debit account to START a monthly rate for a goal that has none (only after the user agreed to a rate). Omit otherwise.' },
    monthly_savings_rate: { type: 'string', description: 'ONLY for a maintenance reserve (a goal linked to a property) or the emergency reserve: the new monthly amount exactly as the user states it. Omit for other goals (their rate follows from amount and date).' },
    kind: { type: 'string', description: 'emergency_reserve ONLY to turn an existing savings goal (e.g. a former Notgroschen goal) into the household emergency reserve (its target date is dropped). Omit otherwise.' },
    target_months: { type: 'string', description: 'ONLY for the emergency reserve: new target as months of expenses (replaces a fixed target_amount). Omit otherwise.' },
    depot_risk_accepted: { type: 'string', description: 'OPTIONAL: true = the user keeps the depot money of this goal on purpose (das bleibt so), false = the user wants the reminders about it back (erinnere mich wieder). Omit otherwise.' },
  },
  action: 'the set_savings_goal action',
  write: { fn: 'finance.fn_set_savings_goal', role: 'finance_rw' },
  async params({ goal_name, new_name, beneficiary_person, reserve_account_name, account_name, ...entry }, ctx) {
    const db = ctx.db.as('finance_rw');
    // NULL = aktive zuerst, ohne aktiven Treffer alle: Auch ein geschlossenes Ziel lässt sich wieder öffnen.
    const goal = (await db.one<Hit>('SELECT id, hit_count, candidates FROM finance.fn_resolve_savings_goal($1, NULL)', [goal_name]))!;
    if (goal.hit_count !== 1) return ambiguous('Savings goal', goal_name, goal, 'Ask the user which exact goal.');
    const now = (await db.one<{ target_amount: string | null; target_date: string | null; status: string }>(
      'SELECT target_amount, target_date::text AS target_date, status::text AS status FROM finance.savings_goals WHERE id = $1', [goal.id]))!;
    const person = await householdPerson(ctx, beneficiary_person, { what: 'beneficiary', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    const reserve = (await db.one<Account>('SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account($1, finance.fn_goal_pot_account_types()::text[])', [reserve_account_name ?? null]))!;
    if (reserve_account_name && reserve.hit_count !== 1) return unresolved('reserve account', reserve_account_name, reserve, 'Ask which exact cash/Tagesgeld, fixed-deposit or P2P account.');
    const debit = await findAccount(ctx, account_name, ['cash', 'p2p']);
    if (account_name && debit.hit_count !== 1) return unresolved('debit account', account_name, debit, 'Ask which exact account.');
    return withCard(
      { ...entry, chat_id: ctx.chatId, goal_id: goal.id, name: new_name, beneficiary_person_id: person.person_id, reserve_account_id: reserve.id, account_id: debit.id },
      { goal: goal_name, now, person: person.full_name, reserve: reserve.label, debit: debit.label });
  },
  card: (p, preview, c) => {
    const rate = preview.new_monthly_rate;
    const status = (value: string) => ({ kind: 'enum', value, enum: 'finance.enum.status' });
    return {
      title: 'finance.hitl.set_savings_goal', card_kind: 'change', approve_key: preview.card_approve_key as string | undefined,
      lines: lines(
        text('finance.label.goal', c.goal),
        !!p.name && text('finance.label.new_name', p.name),
        !!c.person && text('finance.label.beneficiary_person', c.person),
        !!p.target_amount && change('finance.label.target_amount', eur(c.now.target_amount), eur(p.target_amount)),
        !!p.target_date && change('finance.label.target_date', { kind: 'date', value: c.now.target_date }, { kind: 'date', value: p.target_date }),
        !!p.status && change('core.label.status', status(c.now.status), status(p.status)),
        p.kind === 'emergency_reserve' && { label: 'finance.label.reserve_kind', kind: 'key', value: 'finance.value.emergency_reserve' },
        !!p.target_months && { label: 'finance.label.target_months', kind: 'number', value: p.target_months, digits: 1 },
        !!p.notes && text('core.label.note', p.notes),
        !!p.priority && tpl('finance.label.priority', 'finance.tpl.priority_hint', { value: p.priority }),
        !!p.link_savings_plan_name && tpl('finance.label.link_savings_plan', 'finance.tpl.link_savings_plan', { name: p.link_savings_plan_name }),
        !!p.unlink_savings_plan_name && text('finance.label.unlink_savings_plan', p.unlink_savings_plan_name),
        !!p.reserve_account_id && tpl('finance.label.reserve_pot', 'finance.tpl.reserve_pot_set', { name: c.reserve }),
        YES.includes((p.stop_funders ?? '').toLowerCase().trim()) && { label: 'finance.label.stop_funding', kind: 'key', value: 'finance.value.stop_funders' },
        !!rate && { label: 'finance.label.monthly_savings_rate', ...eur(rate) },
        !!rate && !!p.account_id && text('finance.label.debit_account', c.debit),
        !!preview.covered && { kind: 'note', value: 'finance.note.goal_covered' },
        !!rate && !!(p.target_amount || p.target_date) && { kind: 'note', value: 'finance.note.set_goal_recalc' },
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => {
    const risk = r.depot_risk as { reminder_month?: string | null } | undefined;
    return {
      handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '',
      depot_risk_recorded: !!risk, depot_risk_reminder_month: risk?.reminder_month || '', goal_id: r.goal_id, recurring_payment_id: r.recurring_payment_id, new_monthly_rate: r.new_monthly_rate,
      covered: r.covered ?? false, required_monthly_rate: r.required_monthly_rate, rate_note: r.note ?? '', linked_savings_plan_id: r.linked_savings_plan_id, paused_cash_rate: r.paused_cash_rate,
      paused_plan_count: r.paused_plan_count, replaced_transfer_id: r.replaced_transfer_id, savings_squeeze: (r.savings_squeeze as JsonObject | undefined)?.note ?? '',
    };
  },
});
