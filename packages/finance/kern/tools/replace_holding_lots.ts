import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { dbLines } from '../lib/card_lines.ts';
import { parseJson } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Replace the taken-over holding of a depot position by the INDIVIDUAL purchases the user names - in ONE atomic step with ONE approval card. Use it whenever an already taken-over position (existing_position, a "Bestandsuebernahme", also an imported takeover) must be corrected: the user names the real purchases (date, units, price or total paid, fee) or the units/price of the takeover were wrong. NEVER void the old position first and then re-enter the purchases: the database checks the WHOLE list before anything changes, so a rejected list leaves the old holding untouched. Pass lots as a JSON array string, one object per purchase: date, shares and EITHER price_per_share OR cost_basis_total (the total paid for the shares WITHOUT the fee - the database computes the price per unit, never divide yourself), plus order_fee (optional). The units may differ from the old takeover (the card shows old -> new units). The settlement account never changes. Only purchases up to the day of the takeover can be listed; a purchase after that day is a new purchase (tool_book_stock_buy); later real buys and sells of the position stay as they are. Identify the position by depot_name + position (symbol or ISIN as the user names it) - the tool finds it itself; unknown/ambiguous -> ok:false with candidates. ok:false with a code (lot_after_takeover, not_takeover_only, no_takeover, oversell, invalid_lots, lot_invalid, invalid_date) and a reason: nothing was changed - relay it and do NOT retry unchanged; not_takeover_only/no_takeover mean the position consists of real bookings: void those (tool_void_transaction) and book the right ones. Call this tool directly - it shows ONE approve/decline summary (every purchase, units and cost basis old -> new, effect on the settlement account). Result: shares_before, total_shares, avg_before, avg_purchase_price, settlement_balance, settlement_change - computed by the database, quote them, never recompute.',
  fields: {
    depot_name: { type: 'string', required: true, description: 'Name of the depot holding the position (e.g. "Testbroker Depot")' },
    position: { type: 'string', required: true, description: 'The position as it is stored: its symbol or ISIN as the user names it (e.g. VWCE or IE00BK5BQT80)' },
    lots: { type: 'string', required: true, description: 'JSON array string of the individual purchases, each with date (YYYY-MM-DD or relative), shares, EITHER price_per_share OR cost_basis_total (total paid for the shares without the fee), and optionally order_fee' },
  },
  action: 'the replace_holding_lots action',
  write: { fn: 'finance.fn_replace_holding_lots', role: 'finance_rw' },
  params: ({ depot_name, position, lots }) => ({ depot_name, position, lots: parseJson(lots) }),
  // Je Kauf eine Zeile, Stücke und Einstand alt -> neu: Alles kommt von der fn.
  card: (_p, preview) => ({ title: 'finance.hitl.replace_holding_lots', card_kind: 'change', lines: dbLines(preview) }),
  result: (r) => ({
    holding_id: r.holding_id, group_id: r.group_id, shares_before: r.shares_before, total_shares: r.total_shares, avg_before: r.avg_before, avg_purchase_price: r.avg_purchase_price,
    settlement_balance: r.settlement_balance, settlement_change: r.settlement_change,
  }),
});
