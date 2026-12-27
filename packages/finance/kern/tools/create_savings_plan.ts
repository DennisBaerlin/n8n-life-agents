import { DATE_HINT_PAYDAY } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, owner, text, tpl } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { householdPerson } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Create a new savings plan (Sparplan): links a depot to a recurring cash debit on the depot settlement account. Each broker execution is later recorded via tool_book_savings_plan_execution. DEPOT TYPE: stocks_depot requires an isin; crypto_depot has no isin (leave empty and use symbol only). FIRST EXECUTION: only when the user names neither a date nor a day of the month, ask for that date in one short question and do not call the tool yet. RHYTHM: pass the rhythm exactly as the user names it - weekly = week/1, every two weeks or twice a month = week/2, monthly = month/1, quarterly = month/3 - and NEVER work out execution days yourself: the database knows the bank execution calendar of the depot (e.g. a bank that runs weekly plans on 4 fixed days of the month) and derives the stored schedule and the monthly amount; the approval card shows the result. Always create ONE plan and, once the date is known, call this tool directly, also when the user describes the bank pattern (e.g. weekly on 4 fixed days a month): never split it into several plans per day and never ask beforehand whether every 7 days or fixed days are meant. If the tool answers needs_calendar, ask the user ONCE which next execution dates their bank app shows and call again with depot_execution_days (the days of the month, or "none" if the plan really runs every 7 days); it is remembered for the depot. If it rejects the first date and names the next possible date, ask the user. BENEFICIARY: leave EMPTY normally - the plan then belongs to the depot owner (household for a joint depot), shown on the card; only name a household member (beneficiary_person, a first name is enough) if the plan is FOR someone else, e.g. a child. Required: plan_name, depot_name, symbol, security_name, amount (per execution, positive), first_payment_date. Optional for stocks/ETFs: isin. Optional: schedule_interval (default 1), schedule_unit (default month), schedule_day_of_month (1-28, -1 for last day or -2 for second-to-last day), depot_execution_days, notes, beneficiary_person, asset_class (allocation block key; every execution tags the position with it).',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    plan_name: { type: 'string', required: true, description: 'Unique display name for the savings plan (e.g. "VWCE Monatsplan")' },
    depot_name: { type: 'string', required: true, description: 'Exact name of the depot account (stocks_depot or crypto_depot)' },
    isin: { type: 'string', description: 'ISIN of the security (required for stocks/ETFs; leave empty for crypto)' },
    symbol: { type: 'string', description: 'Ticker or crypto symbol (e.g. VWCE, BTC). Crypto: always provide. Stock/ETF: leave empty if no ticker is known (the ISIN identifies the position) - never guess one.' },
    security_name: { type: 'string', required: true, description: 'Display name of the security (e.g. "Vanguard FTSE All-World")' },
    amount: { type: 'number', required: true, description: 'Plan amount per execution in the settlement account currency (positive; debited from the depot settlement account)' },
    schedule_interval: { type: 'string', description: 'Every N units (optional, default 1)' },
    schedule_unit: { type: 'string', description: 'Recurrence unit: day/week/month/year (optional, default month)' },
    schedule_day_of_month: { type: 'string', description: 'Fixed debit day 1-28, -1 for last day or -2 for second-to-last day (optional; leave empty to anchor to first_payment_date)' },
    first_payment_date: { type: 'string', required: true, description: `Date of the FIRST broker execution (${DATE_HINT_PAYDAY})` },
    depot_execution_days: { type: 'string', description: 'ONLY after a needs_calendar answer: the raw answer of the user which days of the month the bank executes savings plans (e.g. "2,9,16,23"), or "none" if it runs every 7 days. Leave EMPTY otherwise.' },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
    beneficiary_person: { type: 'string', description: 'OPTIONAL: only if the plan is FOR someone other than the depot owner (e.g. a child), named as the user says it (a first name is enough). Leave EMPTY - the plan then belongs to the depot owner.' },
    asset_class: { type: 'string', description: 'Optional allocation block key for rebalancing (lowercase letters/digits/underscore, e.g. sp500). Match a target_allocation block key from the financial plan; leave empty if unsure.' },
  },
  action: 'the create_savings_plan action',
  write: { fn: 'finance.fn_create_savings_plan', role: 'finance_rw' },
  async params({ plan_name, beneficiary_person, ...entry }, ctx) {
    const person = await householdPerson(ctx, beneficiary_person, { what: 'beneficiary', ask: 'Ask which household member, or leave empty so the plan belongs to the depot owner.' });
    if ('ok' in person) return person;
    // Nur für die Karte; ein unbekanntes Depot lehnt der Probelauf ab.
    const depot = (await ctx.db.as('finance_rw').one<{ label: string | null; currency: string | null; settlement: string | null }>(
      `SELECT r.label, r.currency, (SELECT finance.fn_account_label(s.emoji, s.account_type, s.name) FROM finance.accounts d JOIN finance.accounts s ON s.id = d.settlement_account_id WHERE d.id = r.id) AS settlement
         FROM finance.fn_resolve_account($1, ARRAY['stocks_depot','crypto_depot']) r`, [entry.depot_name]))!;
    return withCard({ ...entry, chat_id: ctx.chatId, name: plan_name, beneficiary_person_id: person.person_id }, depot);
  },
  // Rhythmus, Monatswert und Person leitet die Datenbank ab, auch aus dem Kalender der Bank.
  card: (p, preview, depot) => {
    const currency = depot.currency ?? undefined;
    const day = preview.schedule_day_of_month as number | null;
    const symbol = p.symbol || p.isin;
    return {
      title: 'finance.hitl.create_savings_plan', card_kind: 'create',
      lines: lines(
        text('core.label.name', p.name),
        text('finance.label.depot', depot.label),
        text('finance.label.settlement_account', depot.settlement),
        tpl('finance.label.isin', p.isin ? 'finance.tpl.plain' : 'finance.value.crypto_no_isin', { value: p.isin }),
        tpl('finance.label.symbol_security', p.security_name ? 'finance.tpl.symbol_name' : 'finance.tpl.plain', { symbol, name: p.security_name, value: symbol }),
        { label: 'core.label.amount', kind: 'money', value: p.amount, currency },
        tpl('finance.label.cycle', preview.schedule_days ? 'finance.tpl.plan_days_of_month' : Number(day) < 0 ? 'finance.tpl.plan_interval_month_end' : day ? 'finance.tpl.plan_interval_day' : 'finance.tpl.plan_interval_same_day', {
          days: preview.schedule_days, interval: preview.schedule_interval, unit: { kind: 'enum', value: preview.schedule_unit ?? null, enum: 'finance.enum.schedule_unit' }, day,
          end: { kind: 'key', value: day === -2 ? 'finance.value.second_to_last_day_of_month' : 'finance.value.last_day_of_month' },
        }),
        { label: 'finance.label.monthly_equivalent', kind: 'money', value: preview.monthly_amount, currency },
        !!preview.calendar_learned && text('finance.label.bank_calendar', preview.calendar_learned),
        { label: 'finance.label.first_execution', kind: 'date', value: p.first_payment_date },
        owner('finance.label.beneficiary_person', preview.beneficiary_name),
        !!p.asset_class && tpl('finance.label.asset_class', 'finance.tpl.asset_class_inherited', { value: p.asset_class }),
        text('core.label.note', p.notes),
        dbLines(preview),
      ),
    };
  },
  cancel: handoffCancel,
  result: (r) => ({
    handoff_diff: Array.isArray(r.handoff_diff) && r.handoff_diff.length ? JSON.stringify(r.handoff_diff) : '', savings_plan_id: r.savings_plan_id, recurring_payment_id: r.recurring_payment_id,
    savings_squeeze: (r.savings_squeeze as JsonObject | undefined)?.note ?? '', savings_funding: (r.savings_funding as JsonObject | undefined)?.note ?? '',
  }),
});
