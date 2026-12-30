import { DATE_HINT, DATE_HINT_FORWARD } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardValue, JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, lines, text, tpl } from '../lib/card_lines.ts';
import { change, nextDue } from '../lib/change_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { householdPerson, refuse } from '../lib/resolve.ts';

interface Now { symbol: string | null; current_amount: string; currency: string | null; plan_status: string }

export default defineWriteTool({
  description: 'Update an EXISTING savings plan: change the monthly amount and/or the cadence (schedule_unit/schedule_interval, e.g. switch a "50 EUR weekly" plan to monthly) — both trigger a validity-split on the linked recurring payment (old entry ends at valid_from, new one starts from it; fields you do not pass are carried over, so a pure cadence change keeps the amount), pause/resume execution, or update notes. An amount or cadence change applies from valid_from (default today). To correct or take back a PLANNED amount change pass the amount that should apply instead, without valid_from; code planned_change: ask which one, then valid_from = its date. Before changing anything, read the plan in finance.savings_plan_overview: when the user only states how the plan already runs (e.g. "it is 50 per week" and rhythm already says weekly), there is nothing to change - just correct your understanding; an unchanged rhythm/amount returns code no_change (tell the user so). RHYTHM: pass the new cadence exactly as the user names it (weekly = week/1, every two weeks or twice a month = week/2, monthly = month/1) and never work out execution days yourself - the database derives them from the depot bank calendar; for a bank with fixed execution days valid_from must be such a day (a rejection names the next possible date - ask the user). needs_calendar or a wrong bank calendar: pass depot_execution_days (the raw answer of the user, days of the month or "none") together with the cadence. DAY ("on the 15th instead of the 1st"): only schedule_day_of_month; each month keeps one execution, first_due is the first on the new day (off_calendar: offer next_possible_date). Pausing always starts today (from a later day: code pause_period, offer the way in the reason); resuming restarts it from today or from valid_from (next one: first_due; runs again on: resumes_on; missed ones not requested); code restart_pending: offer only what the reason names. You can also retag the beneficiary (beneficiary_person). Resolve by exact name including paused plans (ambiguity -> candidates). PLANNED END ("the plan ends after March", "last execution in March"): pass ONLY valid_to (the last day the plan still runs as the user says it, or, when the user names only a month, its number 1-12 (e.g. "after March" = 3; the database picks the coming March and its last day; with a year named: YYYY-MM)) - never together with new_amount, cadence or status (code end_separately). When the user wants both, e.g. a new amount and an end, make two calls one after the other: first the change, after its card the end with valid_to; never ask the user to repeat or type anything for the second card. The database works out the real last execution from the plan calendar and returns it as last_execution - quote that date, never compute it. To stop a plan now use tool_close_savings_plan (code end_not_future); no_execution_before_end means no execution is left before that end - say the earliest possible end from the reason and ask; plan_ended means the plan already ended - offer to resume it first. The end is only recorded here; the card tells the user what to do at the broker, and a reminder follows after the last execution.',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    savings_plan_name: { type: 'string', required: true, description: 'Exact name of the savings plan to update' },
    new_amount: { type: 'string', description: 'New plan amount per interval in the settlement account currency (positive; applies from valid_from on). Leave empty for pause/resume/notes/cadence-only change.' },
    schedule_unit: { type: 'string', description: 'New cadence unit: day, week, month or year (triggers a validity-split; the amount is kept if you do not also pass new_amount). Leave empty to keep the cadence.' },
    schedule_interval: { type: 'string', description: 'New cadence interval, a positive integer (e.g. 2 with unit week = every two weeks). Leave empty to keep it.' },
    schedule_day_of_month: { type: 'string', description: 'New execution day of a monthly plan: 1-28, -1 for last day or -2 for second-to-last day. Leave empty to keep it.' },
    depot_execution_days: { type: 'string', description: 'ONLY after needs_calendar or when the user corrects the bank execution days: the raw answer of the user which days of the month the bank executes savings plans (e.g. "2,9,16,23"), or "none" if it runs every 7 days. Requires schedule_unit. Leave EMPTY otherwise.' },
    status: { type: 'string', description: 'active (resume) or paused (pause execution)' },
    valid_from: { type: 'string', description: `Effective date of amount/cadence/day change, or with status active the day it runs again (${DATE_HINT_FORWARD}) (default today; empty = planned change).` },
    notes: { type: 'string', description: 'New free-text notes' },
    beneficiary_person: { type: 'string', description: 'Assign the household member this plan is FOR (the beneficiary, named as the user says it (a first name is enough)). Omit to leave unchanged.' },
    asset_class: { type: 'string', description: 'Allocation block key for rebalancing (lowercase letters/digits/underscore, e.g. sp500). Match a target_allocation block key from the financial plan. Omit to leave unchanged.' },
    valid_to: { type: 'string', description: `ONLY for a planned end of the plan: the last day the plan still runs, inclusive, or only the month number 1-12 when the user names a month without a year, or YYYY-MM with a year (${DATE_HINT}), alone or with notes. Leave EMPTY otherwise.` },
  },
  action: 'the set_savings_plan action',
  write: { fn: 'finance.fn_set_savings_plan', role: 'finance_rw' },
  async params({ beneficiary_person, ...entry }, ctx) {
    const now = await ctx.db.as('finance_rw').one<Now>(
      `SELECT sp.symbol, ABS(rp.amount) AS current_amount, (SELECT a.currency FROM finance.accounts a WHERE a.id = rp.account_id) AS currency, sp.status::text AS plan_status
         FROM finance.savings_plans sp JOIN finance.recurring_payments rp ON rp.id = sp.recurring_payment_id WHERE sp.name ILIKE $1 LIMIT 1`, [entry.savings_plan_name]);
    if (!now) return refuse(`No savings plan named '${entry.savings_plan_name}' exists. List them via postgres_select on finance.savings_plans and ask the user which one is meant.`);
    const person = await householdPerson(ctx, beneficiary_person, { what: 'beneficiary', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    // Der Probelauf setzt valid_from auch, wenn niemand einen Tag nennt; dann steht auf der Karte „heute“.
    return withCard({ ...entry, chat_id: ctx.chatId, beneficiary_person_id: person.person_id }, { now, person: person.full_name, dated: !!entry.valid_from });
  },
  card: (p, preview, { now, person, dated }) => {
    const currency = now.currency ?? undefined;
    const money = (value: CardValue) => ({ kind: 'money' as const, value, currency });
    const day = p.schedule_day_of_month;
    // Ein neuer Tag beginnt mit seiner ersten Ausführung, nicht am genannten Stichtag.
    const date = day && preview.first_due ? { kind: 'date', value: preview.first_due } : dated ? { kind: 'date', value: p.valid_from } : { kind: 'key', value: 'finance.value.today' };
    const status = (value: string) => ({ kind: 'enum', value, enum: 'finance.enum.status' });
    const cycle = !!(p.schedule_unit || p.schedule_interval);
    return {
      title: 'finance.hitl.set_savings_plan', card_kind: 'change',
      lines: lines(
        tpl('finance.label.plan', 'finance.tpl.name_symbol', { name: p.savings_plan_name, symbol: now.symbol }),
        !!person && text('finance.label.beneficiary_person', person),
        // planned_from: Der Betrag meint eine schon geplante Änderung, also ihren Betrag und ihren Tag.
        !!p.new_amount && (preview.planned_from ? tpl('core.label.amount', 'finance.tpl.change_planned', { from: money(preview.previous_amount), to: money(p.new_amount) })
          : tpl('core.label.amount', 'finance.tpl.amount_change_split', { from: money(now.current_amount), to: money(p.new_amount), date })),
        !!p.new_amount && !day && { label: 'finance.label.effective_from', kind: 'date', value: preview.planned_from, omit_empty: true },
        cycle && tpl('finance.label.rhythm', preview.schedule_days ? 'finance.tpl.cycle_days_split' : 'finance.tpl.cycle_split', {
          days: preview.schedule_days, interval: preview.schedule_interval, unit: { kind: 'enum', value: preview.schedule_unit ?? null, enum: 'finance.enum.schedule_unit' }, date }),
        !!day && tpl('finance.label.execution_day', domKey(day, null), { day }),
        !!day && { label: 'finance.label.effective_from', kind: 'date', value: preview.first_due ?? preview.planned_from ?? (preview.effective as JsonObject | undefined)?.valid_from ?? null, omit_empty: true },
        !!preview.monthly_amount && { label: 'finance.label.monthly_equivalent', ...money(preview.monthly_amount) },
        !!p.status && !(preview.resumes_on && now.plan_status === p.status) && change('core.label.status', status(now.plan_status), status(p.status)),
        // Zeitlich geordnet: nächste, letzte vor der Pause, dann der Neustart.
        !day && nextDue('finance.label.next_execution', preview.first_due, preview.first_due_amount, { currency: now.currency, notOn: preview.resumes_on }),
        !p.valid_to && !!preview.last_execution && { label: preview.resumes_on ? 'finance.label.last_before_pause' : 'finance.label.last_execution', kind: 'date', value: preview.last_execution },
        !!preview.resumes_on && { label: 'finance.label.resumes_on', kind: 'date', value: preview.resumes_on },
        !!p.asset_class && tpl('finance.label.asset_class', 'finance.tpl.asset_class_from_next', { value: p.asset_class }),
        !!p.valid_to && { label: 'finance.label.last_execution', kind: 'date', value: preview.last_execution },
        !!p.notes && text('finance.label.new_note', p.notes),
        !!(p.new_amount || cycle) && !!preview.split && { kind: 'note', value: 'finance.note.set_plan_split' },
        !!day && !cycle && !!preview.split && { kind: 'note', value: 'finance.note.plan_day_moved' },
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({
    handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '', savings_plan_id: r.savings_plan_id, recurring_payment_id: r.recurring_payment_id, split: r.split,
    savings_squeeze: (r.savings_squeeze as JsonObject | undefined)?.note ?? '', savings_funding: (r.savings_funding as JsonObject | undefined)?.note ?? '',
    last_execution: r.last_execution || '', first_due: r.first_due || '', resumes_on: r.resumes_on || '', first_due_amount: r.first_due_amount, later_planned: r.later_planned || '',
  }),
});
