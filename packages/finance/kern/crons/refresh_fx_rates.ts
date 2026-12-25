// Täglicher Abruf der Wechselkurse und Edelmetall-Preise, dazu das Aufräumen alter Import-Stapel. Zwilling von
// packages/finance/build/workflows/cron.refresh_fx_rates.ps1, ohne das Nachholen. Einen Ausfall der Quellen meldet remind_missing_prices, nie dieser Lauf.
import { setTimeout as sleep } from 'node:timers/promises';
import { defineCron, KernError, type CronResult, type Json, type JsonObject } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'refresh_fx_rates',
  enableKey: 'refresh_fx_rates',
  timeoutS: 300,
  async run(ctx): Promise<CronResult> {
    const db = ctx.db.as('finance_rw');
    async function load(url: string, timeoutMs: number): Promise<Json> {
      try {
        const reply = await ctx.http.request({ url, timeoutMs, signal: ctx.signal });
        return reply.status === 200 ? reply.json() : null;
      } catch { ctx.signal.throwIfAborted(); return null; }
    }
    const save = async (params: JsonObject): Promise<number> => Number((await ctx.write({ fn: 'finance.fn_upsert_fx_rates', role: 'finance_rw' }, params)).upserted);
    // Kurse vergangener Tage; eine Antwort, die keine Liste ist, zählt als keine.
    async function rows(url: string): Promise<number> {
      const list = await load(url, 60_000);
      return Array.isArray(list) && list.length ? save({ rows: list }) : 0;
    }
    // Nebenschritte halten einander nicht auf.
    async function aside(where: string, work: () => Promise<number>): Promise<number> {
      try { return await work(); } catch (err) {
        if (ctx.signal.aborted || (err instanceof KernError && err.code === 'write_unknown')) throw err;
        ctx.log('db_error', { where, run_id: ctx.runId, code: err instanceof KernError ? err.code : 'internal_error' });
        return 0;
      }
    }

    const swept = await aside('import_sweep', async () => (await db.one<{ n: number }>('SELECT finance.fn_import_sweep() AS n'))!.n);
    const { due } = (await db.one<{ due: boolean }>("SELECT finance.fn_feed_refresh_due('fx') AS due"))!;
    if (!due) return { swept, due };

    let feed: Json = null;
    for (let attempt = 1; !feed && attempt <= 3; attempt++) {
      if (attempt > 1) await sleep(2_000, undefined, { signal: ctx.signal });
      feed = await load('https://open.er-api.com/v6/latest/EUR', 15_000);
    }
    const { rates, time_last_update_unix: updated } = (feed ?? {}) as JsonObject;
    // Tag der Quelle, nicht heute: Sonst sähe ein stehengebliebener Stand frisch aus. '' = die Datenbank nimmt heute.
    const as_of = Number(updated) > 0 ? new Date(Number(updated) * 1000).toISOString().slice(0, 10) : '';
    const daily = rates ? await save({ rates, as_of }) : 0;

    const history = await aside('fx_history', async () => {
      const { h } = (await db.one<{ h: { due: boolean; from: string; to: string } }>('SELECT finance.fn_fx_history_due() AS h'))!;
      return h.due ? rows(`https://api.frankfurter.dev/v2/rates?from=${h.from}&to=${h.to}&base=EUR&providers=ecb`) : 0;
    });
    const metals = await aside('fx_metals', async () => {
      const wanted = await db.many<{ metal: string; from_date: string; to_date: string }>('SELECT m.metal, m.from_date::text, m.to_date::text FROM finance.fn_fx_metal_due() m');
      let stored = 0;
      for (const { metal, from_date, to_date } of wanted) stored += await aside('fx_metals', () => rows(`https://api.frankfurter.dev/v2/rates?base=${metal}&quotes=EUR&from=${from_date}&to=${to_date}`));
      return stored;
    });
    return { swept, due, daily, history, metals };
  },
});
