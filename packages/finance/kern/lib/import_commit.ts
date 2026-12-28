// Die eine Karte für eine Import-Mappe und ihr Schreiben, geteilt von commit_import und extract_finance_document. Zwilling von
// packages/finance/build/workflows/tools/commit_import.ps1.
import type { AfterContext, CardSummary, JsonObject, ReadContext, ToolRefusal, WriteCall } from '../../../../provisioning/kern/src/types.ts';
import { text } from './card_lines.ts';
import { importLines } from './import_lines.ts';
import type { ImportRow } from './import_lines.ts';
import { refreshAfter } from './market_prices.ts';
import { resolveYahooSymbol } from './yahoo.ts';

export const COMMIT_ACTION = 'the commit_import action (the staged import stays; it can be corrected and committed again)';
export const commitWrite: WriteCall = { fn: 'finance.fn_import_bundle', role: 'finance_rw' };

// Kurs-Symbol je Position, die noch keins hat: So steht es auf der Karte und wird mit ihr bestätigt. Mehrere Käufe einer Position: nur der erste.
async function storeSymbols(ctx: ReadContext, batchId: string): Promise<void> {
  const db = ctx.db.as('finance_rw');
  const positions = await db.many<{ row_no: number; isin: string; symbol: string | null; price: string | null; ccy: string | null }>(
    `SELECT s.row_no, s.payload->>'isin' AS isin, s.payload->>'symbol' AS symbol, s.payload->>'price_per_share' AS price,
            COALESCE(NULLIF(s.payload->>'quote_currency',''), finance.fn_import_depot_currency(s.batch_id, s.payload->>'depot')) AS ccy
       FROM finance.import_staging s
      WHERE s.batch_id = $1::uuid AND s.entity_type = 'stock_buy' AND s.status <> 'committed' AND NULLIF(s.payload->>'isin','') IS NOT NULL AND NULLIF(s.payload->>'provider_symbol','') IS NULL
        AND NOT EXISTS (SELECT 1 FROM finance.import_staging e WHERE e.batch_id = s.batch_id AND e.entity_type = 'stock_buy' AND e.row_no < s.row_no
                           AND e.payload->>'depot' = s.payload->>'depot' AND e.payload->>'isin' = s.payload->>'isin')
      ORDER BY s.row_no`, [batchId]);
  for (const { row_no, isin, symbol, price, ccy } of positions) {
    const found = await resolveYahooSymbol(ctx, { isin, raw_symbol: symbol ?? '', price_currency: ccy, price_per_share: price ?? '' });
    if (!found.adoptable) continue;
    await db.fn('finance.fn_import_update_row', { batch_id: batchId, row_no, payload_merge: { provider_symbol: found.provider_symbol, provider_currency: found.foreign_listing ? found.currency : null } });
  }
}

type NotReady = ToolRefusal & { card_sent: false; errors?: JsonObject[]; error_summary?: string };
export async function prepareCommit(ctx: ReadContext, batchId: string): Promise<{ ok: true; rows: ImportRow[] } | NotReady> {
  await storeSymbols(ctx, batchId);
  const db = ctx.db.as('finance_rw');
  const batch = (await db.one<{ invalid: number; valid: number; committed: number; rows: ImportRow[] }>(
    `SELECT count(*) FILTER (WHERE status = 'invalid')::int AS invalid, count(*) FILTER (WHERE status = 'valid')::int AS valid, count(*) FILTER (WHERE status = 'committed')::int AS committed,
            finance.fn_import_card_rows($1::uuid) AS rows FROM finance.import_staging WHERE batch_id = $1::uuid`, [batchId]))!;
  if (batch.committed > 0 || batch.valid === 0 || batch.invalid > 0) {
    return { ok: false, card_sent: false, error: batch.committed > 0 ? 'This batch is already committed.' : batch.valid === 0 ? 'Nothing to commit — stage rows first.'
      : `${batch.invalid} row(s) are still invalid — fix them with tool_update_staging_row first (the user corrects in chat, e.g. row 7: balance 5230).` };
  }
  // Eigener Probelauf: Der des Kerns gäbe die Fehler je Zeile nicht weiter.
  const trial = await db.fn('finance.fn_import_bundle', { batch_id: batchId, dry_run: 'true' });
  if (trial.ok !== true) return { ok: false, card_sent: false, error: failure(trial), errors: (trial.errors ?? []) as JsonObject[], error_summary: String(trial.error_summary ?? '') };
  return { ok: true, rows: batch.rows };
}
export const failure = (r: JsonObject): string => [r.reason, r.error_summary].filter(Boolean).join(' — ');

export const commitCard = (rows: ImportRow[]): CardSummary => ({
  title: 'finance.hitl.commit_import', card_kind: 'book',
  lines: [text('finance.label.entries', rows.length), { kind: 'note', value: 'finance.note.import_all_or_nothing' }, ...importLines(rows)],
});

// Kurse holen und melden, welcher Position Kurs oder Anlageklasse noch fehlt.
export async function commitAfter(r: JsonObject, ctx: AfterContext): Promise<JsonObject> {
  const ids = ((r.positions ?? []) as JsonObject[]).map((p) => p.holding_id);
  if (!ids.length) return { positions_without_price: [], positions_without_asset_class: [] };
  await refreshAfter(ctx, 'commit_import');
  return (await ctx.db.as('finance_rw').one<JsonObject>(
    `SELECT COALESCE((SELECT jsonb_agg(jsonb_build_object('holding_id', ps.holding_id, 'name', ps.name, 'isin', ps.isin, 'symbol', ps.symbol, 'feed_symbol', ps.feed_symbol, 'status', ps.status))
                        FROM finance.fn_holding_price_status($1::int[]) ps WHERE ps.status <> 'ok'), '[]'::jsonb) AS positions_without_price,
            COALESCE((SELECT jsonb_agg(jsonb_build_object('holding_id', h.id, 'name', h.name)) FROM finance.depot_holdings h WHERE h.id = ANY($1::int[]) AND h.asset_class IS NULL), '[]'::jsonb) AS positions_without_asset_class`, [ids]))!;
}
