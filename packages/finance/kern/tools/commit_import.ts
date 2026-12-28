import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { COMMIT_ACTION, commitAfter, commitCard, commitWrite, failure, prepareCommit } from '../lib/import_commit.ts';

export default defineWriteTool({
  description: 'BULK IMPORT step 3/3 — commit a staged batch ATOMICALLY after ONE user approval (the tool builds the summary and shows approve/decline buttons — do not ask for text confirmation first). A photo/PDF import whose rows were all valid already ran this inside tool_extract_finance_document (approval_card_sent=true) — call it only after corrections or for chat-staged batches. Requires ALL rows valid (otherwise it returns ok:false and names the invalid count — fix via tool_update_staging_row first). Before the card it runs a dry run of the write: if that fails, NO card is sent and it returns ok:false, card_sent:false, errors (row_no) + error_summary — relay them in plain words, fix via tool_update_staging_row, then call this tool again. All-or-nothing: on any failure NOTHING is written, the staging stays intact, the tool returns the failing rows — relay them, let the user correct, then call this tool again (one button re-approval). Success returns committed count + created ids/balances, plus positions_without_price (depot positions without a current price after the immediate fetch, status missing or stale - tell the user and follow up with tool_verify_price_symbol and let the user choose the listing) and positions_without_asset_class (only if a financial plan with a target allocation exists: propose a block key per position and assign them all with ONE tool_set_asset_classes call; without a plan stay silent about it).',
  confidential: true,
  fields: {
    batch_id: { type: 'string', required: true, description: 'Batch UUID to commit' },
  },
  action: COMMIT_ACTION,
  write: commitWrite,
  async params({ batch_id }, ctx) {
    const batch = await prepareCommit(ctx, batch_id);
    return batch.ok ? withCard({ batch_id }, batch.rows) : batch;
  },
  card: (_, __, rows) => commitCard(rows),
  rejected: (r) => ({ ok: false, error: failure(r) }),
  result: (r) => ({ approved_via_card: true, committed: r.committed, created: r.created }),
  after: (_, r, ctx) => commitAfter(r, ctx),
});
