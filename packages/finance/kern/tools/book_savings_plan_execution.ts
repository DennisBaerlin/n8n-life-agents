import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { priceStatusAfter } from '../lib/market_prices.ts';

interface Due { ok: true; symbol: string; security_name: string | null; plan_amount: number; currency: string; due_date: string }

export default defineWriteTool({
  description: 'Record the broker execution of a savings plan for the current due period (Sparplan ausführen). The due date is detected automatically from the open occurrence - do NOT ask the user for a date. The card shows due date, plan amount and actual cost. ok:false, already booked or not yet due: never offer a single purchase instead, it would count twice. code=occurrence_skipped (also for a paused plan): tell the user the skipped due dates and any purchases already entered from the reason, ask which execution is meant, and do only what the reason allows. settlement_change 0 = the confirmed balance already contained it. ORDER FEE: only if the user mentions one (empty = 0). The first execution often creates the position: price_status {status ok|stale|missing, price, price_currency, price_as_of, feed_symbol} tells whether its live price was found - say so in one short line; if missing, offer tool_verify_price_symbol.',
  fields: {
    savings_plan_name: { type: 'string', required: true, description: 'Exact name of the savings plan to execute' },
    shares: { type: 'number', required: true, description: 'Number of shares or units purchased (fractional OK, positive)' },
    price_per_share: { type: 'number', required: true, description: 'Execution price per share or unit in the depot currency' },
    order_fee: { type: 'string', description: 'Order fee in the same currency as price_per_share (with cost_basis_total: in the currency of the settlement account), only if the user mentions one (empty = 0; the card shows it)' },
    execution_date: { type: 'string', description: `Day the user says the broker bought (${DATE_HINT}), only if the user names one (empty otherwise)` },
  },
  action: 'the book_savings_plan_execution action',
  write: { fn: 'finance.fn_book_savings_plan_execution', role: 'finance_rw' },
  async params(entry, ctx) {
    const { savings_plan_name, execution_date } = entry;
    const due = await ctx.db.as('finance_rw').fn<Due | { ok: false; reason: string; code?: string | null }>('finance.fn_savings_plan_next_execution', { savings_plan_name, execution_date });
    return due.ok ? withCard({ ...entry }, due) : { ok: false, error: due.reason, code: due.code ?? '' };
  },
  card: (p, preview, { currency, ...due }) => ({
    title: 'finance.hitl.book_savings_plan_execution', card_kind: 'book',
    lines: lines(
      text('finance.label.plan', p.savings_plan_name),
      tpl('finance.label.security', due.security_name ? 'finance.tpl.symbol_name' : 'finance.tpl.plain', { symbol: due.symbol, name: due.security_name, value: due.symbol }),
      { label: 'finance.label.due_on', kind: 'date', value: due.due_date },
      { label: 'finance.label.target_sum', kind: 'money', value: due.plan_amount, currency },
      { label: 'finance.label.shares_pieces', kind: 'number', value: p.shares, digits: -1 },
      { label: 'finance.label.price', kind: 'money', value: p.price_per_share, currency, unit: true },
      { label: 'finance.label.order_fee', kind: 'money', value: p.order_fee || 0, currency },
      { label: 'finance.label.actual_cost', kind: 'money', value: preview.total_cost, currency },
      Number(preview.variance) > 5 && { kind: 'note', value: 'finance.note.deviation_target' },
      dbLines(preview),
    ),
  }),
  result: (r) => ({
    holding_id: r.holding_id, buy_tx_id: r.buy_tx_id, due_date: r.due_date, total_cost: r.total_cost, variance: r.variance, settlement_change: r.settlement_change,
  }),
  rejected: (r) => ({ reason: r.reason, code: r.code ?? '' }),
  // Die erste Ausführung legt die Position oft erst an, darum gleich ein Kurs.
  after: (_p, r, ctx) => priceStatusAfter(ctx, 'book_savings_plan_execution', r.holding_id),
});
