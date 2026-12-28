// Nimmt den jüngsten Abgleich eines Kontos zurück, egal ob Kontoauszug oder im Chat bestätigter Stand; welcher es war, sagt der Probelauf.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Latest { account_id: number; account_label: string; account_name: string; hit_count: number; has_reconciliation: boolean; period_start: string | null; period_end: string | null; bookings: number }
const SQL = `SELECT a.id AS account_id, r.label AS account_label, a.name AS account_name, r.hit_count, (rc.id IS NOT NULL OR b.id IS NOT NULL) AS has_reconciliation,
       b.period_start::text AS period_start, b.period_end::text AS period_end, (SELECT count(*) FROM finance.transactions t WHERE t.bank_statement_id = b.id)::int AS bookings
  FROM finance.fn_resolve_account($1, NULL, TRUE) r LEFT JOIN finance.accounts a ON a.id = r.id
  LEFT JOIN LATERAL (SELECT x.id, x.bank_statement_id FROM finance.reconciliations x WHERE x.account_id = r.id ORDER BY x.id DESC LIMIT 1) rc ON true
  LEFT JOIN LATERAL (SELECT * FROM finance.bank_statements s WHERE s.account_id = r.id AND (rc.id IS NULL OR s.id = rc.bank_statement_id) ORDER BY s.period_end DESC LIMIT 1) b ON true`;

export default defineWriteTool({
  description: 'Take back the LATEST balance confirmation of an account - an imported bank statement or a chat reconciliation: removes its bookings, re-opens the payments it skipped, lets purchases/sales covered only by it count again and restores the previous confirmed balance. The only way to remove a correction booking. Plan changes and a learned IBAN stay. not_undoable: offer a new reconciliation; stale_card: ask about the newest one.',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account' },
  },
  action: 'taking back the last reconciliation (nothing changed)',
  write: { fn: 'finance.fn_void_bank_statement', role: 'finance_rw' },
  async params({ account_name }, ctx) {
    const latest = await ctx.db.as('finance_rw').one<Latest>(SQL, [account_name]);
    if (latest?.hit_count !== 1) return refuse('No unique active account with this name - ask which account is meant.');
    if (!latest.has_reconciliation) return refuse('This account has no reconciliation and no imported statement to take back.');
    const { account_id, account_label, account_name: name } = latest;
    // report liest nur result; die Funktion übergeht den Schlüssel.
    return withCard({ account_id, report: { account_label, account_name: name } }, latest);
  },
  card: (_, preview, latest) => {
    const statement = preview.kind === 'statement';
    return {
      title: statement ? 'finance.hitl.void_bank_statement' : 'finance.hitl.void_reconciliation', card_kind: 'delete',
      lines: lines(
        text('finance.label.account', latest.account_label),
        statement && tpl('finance.label.statement_period', 'finance.tpl.statement_period', { from: { kind: 'date', value: latest.period_start }, to: { kind: 'date', value: latest.period_end } }),
        statement && { label: 'finance.label.statement_bookings_removed', kind: 'number', value: latest.bookings },
        statement && { kind: 'note', value: 'finance.note.statement_void' },
        dbLines(preview),
      ),
    };
  },
  result: (r, { report }) => ({
    kind: r.kind, ...report, confirmed_at: r.confirmed_at, confirmed_until_after: r.confirmed_until_after || '', period_start: r.period_start || '', period_end: r.period_end || '',
    removed_bookings: r.voided_tx_count, reverted_loans: r.reverted_loans,
  }),
});
