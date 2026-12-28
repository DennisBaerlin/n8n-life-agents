import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines } from '../lib/card_lines.ts';
import { findAccount, refuse } from '../lib/resolve.ts';

interface Occurrence { value_date: string; period_end: string; account_label: string; currency: string; computed: string }

export default defineWriteTool({
  description: 'Book a due interest credit (Zinsgutschrift) on an interest-bearing cash or fixed-deposit account. The covered period and credit date are detected automatically from the open interest occurrence - do NOT ask for a date. The system proposes the DB-computed interest (balance x rate x day-count fraction of the period); the user may provide the actual credited amount to override it. Use when the user states an interest credit (e.g. I received 42 EUR interest on the Tagesgeld) or asks to book the due interest. Returns ok:false if the account is not found, has no open interest occurrence (already credited or not yet due), or the amount is non-positive. Inputs: account_name, actual_amount (OPTIONAL - leave empty to book the computed interest).',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the interest-bearing account to credit' },
    actual_amount: { type: 'string', description: 'Actual interest amount in the account currency. OPTIONAL - leave empty to book the DB-computed interest.' },
  },
  action: 'the book_interest action',
  write: { fn: 'finance.fn_book_interest_occurrence', role: 'finance_rw' },
  async params({ account_name, actual_amount }, ctx) {
    const account = await findAccount(ctx, account_name);
    if (account.hit_count !== 1) {
      return refuse(`Account '${account_name}' resolves to ${account.hit_count} active matches. Candidates: ${JSON.stringify(account.candidates)}. Ask the user which exact account.`);
    }
    // Dieselbe Auswahl wie der Zeitplan, der nach dem Zins fragt: Sonst bucht die Antwort eine andere Periode.
    const open = await ctx.db.as('finance_rw').one<Occurrence>(
      `SELECT q.value_date::text AS value_date, q.period_end::text AS period_end, q.account_label, q.currency, q.amount AS computed
         FROM finance.fn_interest_to_ask(CURRENT_DATE, $1::int) q`, [account.id]);
    if (!open) {
      return refuse(`No open interest occurrence for '${account_name}'. Either already credited for this period, already contained in the last reconciled balance, or not yet due (90-day window).`);
    }
    return withCard({ account_id: account.id, value_date: open.value_date, period_end: open.period_end, amount: actual_amount },
      { account: open.account_label, currency: open.currency, computed: open.computed });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.book_interest', title_params: { account: c.account }, card_kind: 'book',
    lines: lines(
      { label: 'finance.label.credit_date', kind: 'date', value: p.value_date },
      { label: 'finance.label.period_end', kind: 'date', value: p.period_end },
      { label: 'finance.label.suggested_computed', kind: 'money', value: c.computed, currency: c.currency },
      { label: 'finance.label.book_amount', kind: 'money', value: p.amount ? preview.amount : c.computed, currency: c.currency },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ transaction_id: r.transaction_id, amount: r.amount, account_balance: r.account_balance }),
});
