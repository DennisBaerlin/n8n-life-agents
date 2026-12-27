// Wöchentliche Zahl offener Stellen je Zielrolle und Ort (öffentliche Jobsuche, kein Schlüssel, kein Modell).
// Zwilling von packages/career/build/workflows/cron.refresh_market_signals.ps1.
import { defineCron, KernError, type JsonObject } from '../../../../provisioning/kern/src/types.ts';

const URL_BASE = 'https://rest.arbeitsagentur.de/jobboerse/jobsuche-service/pc/v6/jobs';

export default defineCron({
  scheduleKey: 'refresh_market_signals',
  enableKey: 'refresh_market_signals',
  timeoutS: 300,
  async run(ctx) {
    const pairs = await ctx.db.as('host').many<{ role: string; loc: string }>(
      `SELECT DISTINCT btrim(c.metadata->'facts'->'target_roles'->0->>'title') AS role,
              COALESCE(btrim(c.metadata->'facts'->'target_locations'->>0), '') AS loc
         FROM agent.fn_context_persons('career_planning') p
         JOIN agent.core_contexts c ON c.name = 'career_planning__' || p.person_id
        WHERE COALESCE(btrim(c.metadata->'facts'->'target_roles'->0->>'title'), '') <> ''`);
    const signals: JsonObject[] = [];
    for (const { role, loc } of pairs) {
      const query = new URLSearchParams({ size: '1', page: '1', was: role, ...(loc ? { wo: loc } : {}) });
      try {
        const reply = await ctx.http.request({ url: `${URL_BASE}?${query}`, headers: { 'X-API-Key': 'jobboerse-jobsuche' }, timeoutMs: 15_000 });
        const { maxErgebnisse, woOutput } = reply.json<{ maxErgebnisse?: number; woOutput?: { suchmodus?: string } }>();
        const count = Number(maxErgebnisse ?? NaN);
        // Einen Ort, den die Bundesagentur nicht kennt („Remote“), beantwortet sie mit null Treffern.
        if (reply.status === 200 && woOutput?.suchmodus !== 'UNGUELTIG' && Number.isInteger(count) && count >= 0) {
          signals.push({ kind: 'postings', primary: role, secondary: loc, postings_count: count, raw: { maxErgebnisse: count } });
        }
      } catch { /* ein Paar ohne Antwort fehlt diese Woche; die anderen zählen */ }
    }
    if (!signals.length) return { pairs: pairs.length, upserted: 0 };
    const r = await ctx.write({ fn: 'career.fn_upsert_market_signals', role: 'host' }, { signals });
    if (r.ok === false) throw new KernError('run', 'write_rejected');
    return { pairs: pairs.length, upserted: Number(r.upserted) };
  },
});
