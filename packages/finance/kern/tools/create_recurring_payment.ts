import { DATE_HINT, DATE_HINT_FORWARD, DATE_HINT_PAYDAY } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, domKey, lines, opt, rhythm, text, tpl } from '../lib/card_lines.ts';
import { handoffCancel } from '../lib/handoff.ts';
import { oneAccount } from '../lib/resolve.ts';
import { handoffDiff, noteOf } from './create_recurring_transfer.ts';

export default defineWriteTool({
  description: 'Create a standalone recurring income or expense: salary, rent, subscription, pension payout, membership, utilities - also a regular payment INTO the account a savings plan debits by someone outside the household (e.g. grandparents paying for a child): direction income on that account, no source account. NOT for insurance premiums / loan rates / savings rates - those have their own create tools (create_insurance/create_loan/create_savings_goal) which book their own recurring payment. A Ratenkauf/financing with fixed rates (also 0 %) is a loan: tool_create_loan. This records the MONEY FLOW for the cash flow; the contract itself (what happens to it on death, cancellation) is an estate provider contract, recorded by the estate advisor. direction = income (money in) or expense (money out); amount is always positive and the tool applies the sign. schedule_unit day|week|month|year with schedule_interval (e.g. 3 + month = quarterly). For a LATER amount change (e.g. Gehalt -> Elterngeld -> Gehalt) add a NEW entry with a new valid_from and set valid_to on the previous one. The tool rejects a second running payment with the same name (ok:false with candidates - ask whether to change the existing one with tool_set_recurring_payment); a same-named payment that belongs to an insurance/loan only shows a hint on the card. Required: name, account_name, direction, amount, schedule_unit, first_payment_date. Optional: schedule_interval (default 1), schedule_day_of_month (1-28, -1 for last day or -2 for second-to-last day), valid_from (default first_payment_date), valid_to, notes, counterparty_iban (ONLY an IBAN the user gave for this payment: stored so the monthly check recognises the payment even when its amount changes; shown on the card; never guessed and never taken from a suggestion - suggestions are created by their own buttons).',
  fields: {
    handoff_task_id: { type: 'string', description: 'ONLY in handoff mode: the id of the agreed plan entry this booking fulfils (from the entry list of your task); the card then shows where it comes from and the entry is marked done with the booking. Empty otherwise.' },
    name: { type: 'string', required: true, description: 'Display name (e.g. Gehalt, Miete Wohnung, Netflix)' },
    account_name: { type: 'string', required: true, description: 'Exact name of the account the payment goes to (income) or from (expense)' },
    direction: { type: 'string', required: true, description: 'income (money in, e.g. salary) or expense (money out, e.g. rent)' },
    amount: { type: 'number', required: true, description: 'Amount per occurrence in the account currency, always positive (the tool applies the sign from direction)' },
    schedule_unit: { type: 'string', required: true, description: 'day, week, month or year' },
    first_payment_date: { type: 'string', required: true, description: `Date of the first payment (${DATE_HINT_PAYDAY})` },
    schedule_interval: { type: 'string', description: 'Every N units (e.g. 3 with unit month = quarterly). Default 1.' },
    schedule_day_of_month: { type: 'string', description: 'Day of month 1-28, -1 for last day or -2 for second-to-last day. Empty = relative to first payment.' },
    valid_from: { type: 'string', description: `Start of validity (${DATE_HINT}). Empty = first_payment_date.` },
    valid_to: { type: 'string', description: `Last day the payment is still valid (inclusive), (${DATE_HINT_FORWARD}). Empty = indefinite.` },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
    counterparty_iban: { type: 'string', description: 'ONLY an IBAN the user named for this payment, verbatim. Empty otherwise (never from a suggestion message).' },
  },
  action: 'the create_recurring_payment action',
  write: { fn: 'finance.fn_create_recurring_payment', role: 'finance_rw' },
  async params({ account_name, ...entry }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    return 'ok' in account ? account : withCard({ ...entry, chat_id: ctx.chatId, account_id: account.id }, account);
  },
  card: (p, preview, account) => ({
    title: 'finance.hitl.create_recurring_payment', card_kind: 'create',
    lines: lines(
      text('core.label.name', p.name),
      text('finance.label.account', account.label),
      { label: 'finance.label.direction', kind: 'enum', value: p.direction === 'expense' ? 'outflow' : 'inflow', enum: 'finance.enum.direction' },
      { label: 'core.label.amount', kind: 'money', value: p.amount, currency: account.currency ?? undefined },
      rhythm('finance.label.cycle', p.schedule_interval, p.schedule_unit),
      tpl(p.direction === 'expense' ? 'finance.label.debit_day' : 'finance.label.credit_day', domKey(p.schedule_day_of_month, 'finance.value.relative_to_start'), { day: p.schedule_day_of_month }),
      { label: 'finance.label.first_payment', kind: 'date', value: p.first_payment_date },
      { label: 'finance.label.valid_from', kind: 'date', value: p.valid_from || p.first_payment_date },
      tpl('finance.label.valid_to', p.valid_to ? 'finance.tpl.plain' : 'finance.value.unlimited', { value: { kind: 'date', value: p.valid_to } }),
      opt('core.label.note', p.notes),
      dbLines(preview),
    ),
  }),
  cancel: handoffCancel,
  result: (r) => ({
    handoff_diff: handoffDiff(r), recurring_payment_id: r.recurring_payment_id, monthly_equivalent: r.monthly_equivalent,
    cashflow_coverage: noteOf(r.cashflow_coverage), savings_funding: noteOf(r.savings_funding),
  }),
});
