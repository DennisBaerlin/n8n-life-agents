import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';
import { dbLines } from '../lib/card_lines.ts';
import { parseJson } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Assign the ASSET CLASS (allocation block key) of one or SEVERAL depot positions with ONE approval card - the way to tag positions for the target allocation. Changes nothing else (no shares, price or bookings). Use it when positions have no asset class (positions_without_asset_class from an import, a data-quality hint) AND a financial plan with a target allocation exists: propose the matching block key per position from the plan facts (each block shows its key in brackets, e.g. [sp500]) and send ALL open positions in ONE call. Reserved key outside_plan = deliberately outside the household plan (e.g. a child depot): such positions stay visible in net worth but are never reported as unmapped - propose it for positions in a depot whose other positions already carry outside_plan, otherwise ask. Without a published plan do not tag. Identify each position by depot_name + position (its symbol or ISIN as stored). The tool checks every row before the card (unknown/ambiguous position, invalid key, duplicate) - one bad row -> ok:false with reason and candidates, NO card, nothing written; fix and call again. Pass assignments as a JSON array string, e.g. [{"depot_name":"Testbroker Depot","position":"IE00B5BMR087","asset_class":"sp500"},{"depot_name":"Depot Lisa","position":"BTC","asset_class":"outside_plan"}].',
  fields: {
    assignments: { type: 'string', required: true, description: 'JSON array string, each {depot_name, position (symbol or ISIN as stored), asset_class (lowercase block key from the plan, or outside_plan)}' },
  },
  action: 'the set_asset_classes action',
  write: { fn: 'finance.fn_set_asset_classes', role: 'finance_rw' },
  params: (i) => ({ assignments: parseJson(i.assignments) }),
  card: (_p, v) => ({ title: 'finance.hitl.set_asset_classes', card_kind: 'change', lines: dbLines(v) }),
  result: (r) => { const updated = (r.updated ?? []) as Json[]; return { count: updated.length, updated }; },
});
