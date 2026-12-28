import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text, tpl } from '../lib/card_lines.ts';
import { findHolding, refuse } from '../lib/resolve.ts';

interface Position { symbol: string; name: string; shares: string; depot: string; trades: number }

export default defineWriteTool({
  description: 'Delete a depot position (holding) that was created BY MISTAKE or left empty (shares=0) after voiding all its trades. Hard-DELETE only when it has NO trade transactions; if trades reference it the tool returns ok:false (only voiding those trades with tool_void_transaction would empty it; that also undoes their money movement) - relay that and do NOT retry. Identify it by depot_name + position (its symbol or ISIN as the user names it) - the tool finds it itself; unknown/ambiguous -> ok:false with candidates. Call this tool directly - it shows an approve/decline summary first. Input: depot_name, position.',
  fields: {
    depot_name: { type: 'string', required: true, description: 'Name of the depot holding the position' },
    position: { type: 'string', required: true, description: 'Symbol or ISIN of the position as the user names it' },
  },
  action: 'the delete_holding action',
  write: { fn: 'finance.fn_delete_holding', role: 'finance_rw' },
  async params(i, ctx) {
    const hit = await findHolding(ctx, i.depot_name, i.position);
    if ('ok' in hit) return hit;
    const position = await ctx.db.as('finance_rw').one<Position>(
      `SELECT h.symbol, h.name, h.shares, finance.fn_account_label(a.emoji, a.account_type, a.name) AS depot,
              (SELECT COUNT(*)::int FROM finance.transactions t WHERE t.holding_id = h.id) AS trades
         FROM finance.depot_holdings h JOIN finance.accounts a ON a.id = h.account_id WHERE h.id = $1`, [hit.holding_id]);
    return position ? withCard({ holding_id: hit.holding_id }, position) : refuse('The position could not be read (it may have just been removed). Call the tool again.');
  },
  card: (_p, v, position) => ({
    title: 'finance.hitl.delete_holding', card_kind: 'delete',
    lines: lines(
      tpl('finance.label.security', position.name ? 'finance.tpl.symbol_name' : 'finance.tpl.plain', { symbol: position.symbol, name: position.name, value: position.symbol }),
      text('finance.label.depot', position.depot),
      { label: 'finance.label.shares', kind: 'number', value: position.shares, digits: -1 },
      text('finance.label.booked_trades', position.trades),
      // Mit Buchungen lehnt der Probelauf ab: Dann gibt es keine Karte und nie den Hinweis dazu.
      { kind: 'note', value: 'finance.note.delete_holding_hard' },
      dbLines(v)),
  }),
  result: (r) => ({ action: r.action, holding_id: r.holding_id }),
});
