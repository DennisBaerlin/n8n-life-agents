// Kontostand bestätigen, zum Stichtag. Karte und Buchung lesen dieselben Funktionen; gerechnet wird nur dort.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, Json } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { oneAccount, refuse } from '../lib/resolve.ts';

interface Balance { db_balance: string; currency: string; reconciliation_date: string; blocker: string | null; diff: string; skip_count: number; skip_until: string | null; skip_names: Json; confirmed_value: CardLine }
const SQL = `WITH s AS (SELECT a.id, a.currency, c.minor_unit, core.fn_resolve_date(NULLIF(($1::jsonb)->>'reconciliation_date', '')) AS sd
               FROM finance.accounts a JOIN finance.currencies c ON c.code = a.currency WHERE a.id = (($1::jsonb)->>'account_id')::int),
     o AS (SELECT s.*, finance.fn_stated_or_offered($1::jsonb, finance.fn_parse_numeric_or_null($1::jsonb, 'confirmed_balance', true), s.sd, jsonb_build_object('account_id', s.id, 'currency', s.currency)) AS org FROM s),
     x AS (SELECT o.*, COALESCE((o.org->>'balance_date')::date, o.sd, core.fn_today()) AS d,
                  ROUND(finance.fn_parse_numeric_or_null($1::jsonb, 'confirmed_balance', true), o.minor_unit) AS confirmed FROM o)
SELECT finance.fn_get_balance_as_of(x.id, x.d) AS db_balance, x.currency, x.d::text AS reconciliation_date, finance.fn_reconcile_blocker(x.id, x.d) AS blocker,
       x.confirmed - finance.fn_get_balance_as_of(x.id, x.d) AS diff, od.n AS skip_count, od.until AS skip_until, finance.fn_reconcile_open_due_names(x.id, x.d) AS skip_names,
       finance.fn_ui_value_origin(core.fn_ui_money(x.confirmed, x.currency), x.org->>'value_origin', x.d) AS confirmed_value
  FROM x CROSS JOIN LATERAL (SELECT count(*)::int AS n, to_char(max(COALESCE(o.due_date, o.interest_period_end)), 'YYYY-MM-DD') AS until
                               FROM finance.fn_reconcile_open_due(x.id, x.d) o) od`;

export default defineWriteTool({
  description: 'Reconcile a SINGLE account by confirming the real-world balance (Saldo-Abgleich). Updates last_reconciled_balance and last_reconciled_at on the account. If the confirmed_balance differs from the DB balance a reconciliation correction transaction is booked automatically. The confirmed_balance is in the account own currency (EUR, USD, ...), not forced to EUR. Use this when the user gives ONE account balance. For SEVERAL balances at once (e.g. answering the monthly reconcile reminder), use tool_reconcile_accounts_batch instead. Inputs: account_name, confirmed_balance (signed - positive for credit, negative for an overdraft), reconciliation_date (see its parameter), notes (optional). Only for an EXISTING account: the balance of a NEW account belongs into tool_create_account (opening_balance), never create + reconcile.',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account to reconcile' },
    confirmed_balance: { type: 'number', required: true, description: 'Balance as written in the CURRENT message or the balance of a balances[] entry a tool read from a file (signed, account own currency); never reuse one from an earlier message (the tool asks)' },
    reconciliation_date: { type: 'string', description: 'Date of the confirmed balance (YYYY-MM-DD or relative to today exactly as: today, yesterday, tomorrow, in 2 weeks, -3 days, 2 months ago, next friday, last monday (counts as digits: in 1 week, not in a week) - never compute a date yourself), only if the user names a date or it is the balance_date of that balances[] entry (empty = today)' },
    notes: { type: 'string', description: 'Optional reason for any drift (e.g. "bank fees pending")' },
  },
  action: 'the reconcile_account action',
  write: { fn: 'finance.fn_reconcile_account', role: 'finance_rw' },
  async params({ account_name, ...entry }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    const params = { ...entry, account_id: account.id, user_message: ctx.task, chat_id: ctx.chatId };
    const balance = await ctx.db.as('finance_rw').one<Balance>(SQL, [JSON.stringify(params)]);
    if (!balance) return refuse('The account could not be read (it may have just been removed). Call the tool again.');
    if (balance.blocker) return refuse(balance.blocker);
    return withCard(params, { label: account.label, balance });
  },
  card: (p, preview, { label, balance: b }) => {
    const money = (value: string | number) => ({ kind: 'money' as const, value, currency: b.currency });
    const diff = Number(b.diff);
    return {
      title: 'finance.hitl.reconcile_account', card_kind: 'book',
      lines: lines(
        text('finance.label.account', label),
        { label: 'finance.label.db_balance', ...money(b.db_balance) },
        // Fertiger Wert der Datenbank, mit Herkunft auch schon mit seinem Tag.
        { ...b.confirmed_value, label: 'finance.label.confirmed_balance' },
        tpl('finance.label.difference', diff !== 0 ? 'finance.tpl.diff_correction' : 'finance.tpl.diff_none', { value: money(diff) }),
        b.confirmed_value.kind !== 'tpl' && { label: 'core.label.date', kind: 'date', value: b.reconciliation_date },
        text('core.label.note', p.notes),
        b.skip_count > 0 && { kind: 'note', value: 'finance.note.reconcile_closes_due', params: { names: b.skip_names, date: { kind: 'date', value: b.skip_until } } },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    db_balance_before: r.db_balance_before, confirmed_balance: r.confirmed_balance, difference: r.difference, reconciliation_tx_id: r.reconciliation_tx_id, currency: r.currency,
    balance_after: r.balance_after,
  }),
});
