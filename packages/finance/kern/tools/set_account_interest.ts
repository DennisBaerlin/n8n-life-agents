import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, interestSchedule, lines, text, tpl } from '../lib/card_lines.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Set or change the interest rate of an EXISTING account. The create flow only captures the FIRST rate; use this to add a rate later or change it. It inserts a new validity row and automatically ENDS the currently open rate at the new valid_from (no overlap). Use for savings/cash/fixed-deposit accounts whose rate changes. Resolve the account by exact name (ambiguity -> candidates). Required: account_name, annual_rate (percent per year, e.g. 2.0). Optional: schedule_interval, schedule_unit (day/week/month/year), schedule_day_of_month (1-28 or -1 for last day), posting_day_of_month (arrears - credited in the following month), day_count_convention and auto_post - leave ALL of these EMPTY for a plain rate change (the current crediting schedule is kept); fill them only if the user changes how often or when interest is credited. A FIRST rate (no rate yet) or a changed schedule needs the crediting rhythm (schedule_unit; for monthly also schedule_day_of_month) - never assume it: if the user did not state it, look the conditions up with web_search first, report them and call this tool only after the user answers yes; ask for a value the source does not give (e.g. the crediting day). valid_from defaults to today. Returns ok:false if the rate is negative, the rhythm or day is missing (code=missing_required), valid_from is not after the current rate start date or lies before interest already credited - relay and ask the user.',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account' },
    annual_rate: { type: 'string', required: true, description: 'Annual interest rate in percent (e.g. 2.0)' },
    schedule_interval: { type: 'string', description: 'Every N units, ONLY if the user changes the crediting schedule (leave empty to keep the current one)' },
    schedule_unit: { type: 'string', description: 'How often interest is credited: day/week/month/year. REQUIRED for a first rate (from the user or the published conditions via web_search, never guessed); for a later change ONLY if the user changes it (leave empty to keep the current schedule)' },
    schedule_day_of_month: { type: 'string', description: 'Crediting day. month: -1 = at the end of the month or quarter or half-year (calendar), or a fixed day 1-28. year: -1 = on 31 December, empty = on the anniversary. day/week: empty. Leave empty to keep the current day' },
    posting_day_of_month: { type: 'string', description: 'Arrears: if interest is credited in the month AFTER the period ends, the day of that following month (1-28). Leave empty = credited at period end (optional)' },
    day_count_convention: { type: 'string', description: 'Day-count method, ONLY if the user explicitly overrides: 30E/360, ACT/365 or ACT/360. Leave EMPTY normally - it carries the previous rate method, else is proposed from the account type, and is shown in the confirmation.' },
    auto_post: { type: 'string', description: 'Whether the scheduler books interest automatically without confirmation (true/false). Leave EMPTY normally - proposed from cadence and shown in the confirmation.' },
    valid_from: { type: 'string', description: `Date the new rate is valid from (${DATE_HINT}) (optional, default today). Must be after the current rate start.` },
  },
  action: 'the set_account_interest action',
  write: { fn: 'finance.fn_set_account_interest', role: 'finance_rw' },
  async params({ account_name, ...terms }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    const params = { account_id: account.id, ...terms };
    // Die wirksamen Werte (geerbter Rhythmus, Zinsmethode, erste Gutschrift) stehen nur in der Vorschau, die auch die Schreib-Funktion benutzt.
    const d = await ctx.db.as('finance_rw').fn<JsonObject>('finance.fn_interest_rate_preview', params);
    if (d.ok !== true) return refuse(String(d.reason));
    return withCard(params, { account: account.label, valid_from_given: !!terms.valid_from, d });
  },
  card: (p, preview, { account, valid_from_given, d }) => ({
    title: 'finance.hitl.set_account_interest', card_kind: 'change',
    lines: lines(
      text('finance.label.account', account),
      tpl('finance.label.interest_rate', 'finance.tpl.percent_pa', { value: p.annual_rate }),
      tpl('finance.label.valid_from', valid_from_given ? 'finance.tpl.plain' : 'finance.value.today', { value: { kind: 'date', value: p.valid_from } }),
      interestSchedule({ unit: d.schedule_unit, interval: d.schedule_interval, dom: d.schedule_day_of_month, pdom: d.posting_day_of_month,
        firstCredit: d.first_credit_date, conv: d.day_count_convention, convReason: d.conv_reason }),
      { label: 'finance.label.auto_post', kind: 'key', value: d.auto_post ? 'finance.value.auto_post_yes' : 'finance.value.auto_post_no' },
      { kind: 'note', value: 'finance.note.set_interest_closes_open' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ interest_rate_id: r.interest_rate_id, closed_previous: r.closed_previous }),
});
