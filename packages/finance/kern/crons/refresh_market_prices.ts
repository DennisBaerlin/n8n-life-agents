// Täglicher Kurs-Abruf aller Positionen. Zwilling von packages/finance/build/workflows/cron.refresh_market_prices.ps1, ohne das Nachholen.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';
import { refreshMarketPrices } from '../lib/market_prices.ts';

export default defineCron({
  scheduleKey: 'refresh_market_prices',
  enableKey: 'refresh_market_prices',
  timeoutS: 600,
  async run(ctx) {
    const { due } = (await ctx.db.as('finance_rw').one<{ due: boolean }>("SELECT finance.fn_feed_refresh_due('prices') AS due"))!;
    return due ? { due, ...await refreshMarketPrices(ctx) } : { due };
  },
});
