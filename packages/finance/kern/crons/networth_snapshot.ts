// Vermögensstand des Tages. Läuft stündlich und ersetzt den Stand von heute: Der letzte Lauf des Tages bleibt, nachgeholt wird nie.
// Zwilling von packages/finance/build/workflows/cron.networth_snapshot.ps1.
import { defineCron } from '../../../../provisioning/kern/src/types.ts';

export default defineCron({
  scheduleKey: 'networth_snapshot',
  enableKey: 'networth_snapshot',
  timeoutS: 60,
  async run(ctx) {
    const { r } = (await ctx.db.as('finance_rw').one<{ r: { has_fx_gap: boolean } }>('SELECT finance.fn_record_networth_snapshot() AS r'))!;
    // Den Betrag nicht: Das Ergebnis steht im Lauf-Protokoll.
    return { has_fx_gap: r.has_fx_gap };
  },
});
