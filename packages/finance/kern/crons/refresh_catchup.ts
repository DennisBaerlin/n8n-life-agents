// Stündliches Nachholen eines ausgefallenen Kurs-Abrufs, je nur bei dessen Schalter. In n8n steckt es in beiden Abläufen selbst
// (packages/finance/build/workflows/cron.refresh_*.ps1); aufgeräumt wird auch dort nur im Tagesplan.
import { defineCron, type CronDef, type CronResult } from '../../../../provisioning/kern/src/types.ts';
import fx from './refresh_fx_rates.ts';
import prices from './refresh_market_prices.ts';

export default defineCron({
  scheduleKey: 'refresh_catchup',
  enableKey: null,
  timeoutS: fx.timeoutS + prices.timeoutS,
  async run(ctx) {
    const result: CronResult = {};
    let failure: unknown = null;
    for (const [name, def] of [['fx', fx], ['prices', prices]] as [string, CronDef][]) {
      try {
        const { due } = (await ctx.db.as('finance_rw').one<{ due: boolean }>(
          "SELECT COALESCE(core.fn_config_get('finance', 'cron_enable', $1) = 'true', false) AND finance.fn_feed_refresh_due($2) AS due", [def.enableKey, name]))!;
        result[name] = due;
        if (due) await def.run(ctx);
      } catch (err) {
        ctx.signal.throwIfAborted();
        failure ??= err;
      }
    }
    if (failure) throw failure;
    return result;
  },
});
