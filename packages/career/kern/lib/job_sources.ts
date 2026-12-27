// Holt neue Stellen aus drei Quellen und bringt sie in eine Form. Fällt eine Quelle aus, zählen die anderen. An die Börsen gehen nur Rolle,
// Ort und Arbeitszeit, nie Angaben zur Person. Links bleiben, wie die Quelle sie liefert (Nutzungsbedingungen der Sammel-Dienste).
import { setTimeout as sleep } from 'node:timers/promises';
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CronContext, HttpRequest, JsonObject } from '../../../../provisioning/kern/src/types.ts';

export type Source = 'bundesagentur' | 'adzuna' | 'jsearch';
export interface Search {
  planning: { target_roles?: { title?: string }[]; target_locations?: string[]; search_radius_km?: number | string } | null;
  employment_filter: { ba_arbeitszeit?: string; adzuna_param?: string; jsearch_employment_types?: string } | null;
  sources_enabled: Record<Source, boolean>;
  // Kennungen gelten nur innerhalb ihrer Quelle.
  known: Partial<Record<Source, string[]>>;
}
export interface Posting {
  source: Source; board: string | null; external_id: string; title: string;
  employer: string | null; location: string | null; url: string | null; raw: JsonObject;
}
export interface SourceKeys { adzunaId?: string; adzunaKey?: string; jsearchKey?: string }

// Fremde Antwort ohne Zusage über ihre Form.
type Raw = Record<string, any>;
const RETRY_MS = 3_000;
// Darüber lehnt die Bundesagentur die ganze Anfrage ab.
const BA_RADIUS_KM = 200;
const text = (v: unknown): string | null => (v ? String(v) : null);
const query = (values: (readonly [string, string] | null)[]): string =>
  values.filter((v) => v !== null).map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&');

function requests(s: Search, keys: SourceKeys): Partial<Record<Source, HttpRequest>> {
  const role = String(s.planning?.target_roles?.[0]?.title ?? '').trim();
  const place = String(s.planning?.target_locations?.[0] ?? '').trim();
  const wish = Number(s.planning?.search_radius_km);
  const radius = String(wish > 0 ? Math.round(wish) : 50);
  const f = s.employment_filter ?? {};
  const out: Partial<Record<Source, HttpRequest>> = {
    bundesagentur: {
      url: `https://rest.arbeitsagentur.de/jobboerse/jobsuche-service/pc/v6/jobs?size=50&page=1&sort=veroeffdatum&${query([
        role ? ['was', role] : null, place ? ['wo', place] : null, place ? ['umkreis', String(Math.min(Number(radius), BA_RADIUS_KM))] : null, f.ba_arbeitszeit ? ['arbeitszeit', f.ba_arbeitszeit] : null])}`,
      headers: { 'X-API-Key': 'jobboerse-jobsuche' },
    },
  };
  if (keys.adzunaId && keys.adzunaKey) {
    out.adzuna = { url: `https://api.adzuna.com/v1/api/jobs/de/search/1?results_per_page=50&max_days_old=14&sort_by=date&content-type=application/json&${query([
      role ? ['what', role] : null, place ? ['where', place] : null, place ? ['distance', radius] : null,
      f.adzuna_param ? [f.adzuna_param, '1'] : null, ['app_id', keys.adzunaId], ['app_key', keys.adzunaKey]])}` };
  }
  if (keys.jsearchKey) {
    out.jsearch = {
      url: `https://jsearch.p.rapidapi.com/search-v2?${query([['query', `${role || 'Job'}${place ? ` in ${place}` : ''}, Germany`], ['country', 'de'], ['language', 'de'],
        ['num_pages', '1'], ['date_posted', 'week'], f.jsearch_employment_types ? ['employment_types', f.jsearch_employment_types] : null])}`,
      headers: { 'x-rapidapi-key': keys.jsearchKey, 'x-rapidapi-host': 'jsearch.p.rapidapi.com' },
    };
  }
  return out;
}

type Details = Omit<Posting, 'source' | 'external_id'>;
const SOURCES: Record<Source, { list(reply: Raw): unknown; id: string; timeoutMs?: number; read(j: Raw, id: string): Details }> = {
  bundesagentur: { list: (r) => r.ergebnisliste, id: 'referenznummer', read: (j, id) => {
    const place = j.stellenlokationen?.[0]?.adresse;
    return {
      board: null, title: String(j.stellenangebotsTitel || j.hauptberuf || 'Stelle'), employer: text(j.firma),
      location: [place?.ort, place?.plz].filter(Boolean).join(' ') || null,
      // Die Seite nimmt einen Schrägstrich in der Nummer nur doppelt verschlüsselt.
      url: `https://www.arbeitsagentur.de/jobsuche/jobdetail/${encodeURIComponent(id.replaceAll('/', '%2F'))}`,
      raw: { entry: j.eintrittszeitraum?.von || null, published: j.veroeffentlichungszeitraum?.von || null, beruf: j.hauptberuf || null },
    };
  } },
  // Adzuna nennt die ursprüngliche Börse nicht.
  adzuna: { list: (r) => r.results, id: 'id', read: (j) => ({
    board: null, title: String(j.title ?? 'Stelle'), employer: text(j.company?.display_name), location: text(j.location?.display_name), url: text(j.redirect_url),
    raw: { created: j.created || null, salary_min: j.salary_min ?? null, salary_max: j.salary_max ?? null, category: j.category?.label || null } }) },
  // Der Anbieter nennt bis zu 15 Sekunden als üblich und rät zu 60.
  jsearch: { list: (r) => r.data?.jobs, id: 'job_id', timeoutMs: 60_000, read: (j) => ({
    board: text(j.job_publisher), title: String(j.job_title ?? 'Stelle'), employer: text(j.employer_name),
    location: [j.job_city, j.job_country].filter(Boolean).join(', ') || null, url: text(j.job_apply_link),
    raw: { posted: j.job_posted_at || null, remote: j.job_is_remote ?? null, etype: j.job_employment_type || null } }) },
};

// rebuilt meldet eine Börse, deren Antwort nicht mehr so aussieht wie hier gelesen: Sonst sähe das aus wie „keine Stellen“.
type Reach = Pick<CronContext, 'http' | 'signal'> & { rebuilt?: (source: Source) => void };

// null = gerade nicht erreichbar oder Kontingent verbraucht; refused = so nimmt die Börse die Anfrage nicht (mehr) an.
async function load({ http, signal }: Reach, request: HttpRequest): Promise<Raw | 'refused' | null> {
  for (let attempt = 1; ; attempt++) {
    try {
      const reply = await http.request({ timeoutMs: 15_000, ...request, signal });
      if (reply.status >= 200 && reply.status < 300) return reply.json<Raw | null>() ?? 'refused';
      if (reply.status >= 400 && reply.status < 500 && ![408, 429].includes(reply.status)) return 'refused';
    } catch (err) {
      signal.throwIfAborted();
      // Eine Seite statt JSON: auf Dauer umgebaut, sonst sähe es für immer aus wie „keine Stellen“.
      if (attempt === 2 && err instanceof KernError && err.code === 'http_invalid_json') return 'refused';
    }
    if (attempt === 2) return null;
    await sleep(RETRY_MS, undefined, { signal });
  }
}

export async function fetchPostings(ctx: Reach, search: Search, keys: SourceKeys): Promise<Posting[]> {
  const wanted = requests(search, keys);
  const lists = await Promise.all((Object.keys(SOURCES) as Source[]).map(async (source) => {
    const request = wanted[source];
    if (!request || search.sources_enabled[source] === false) return [];
    const { list, id, read, timeoutMs } = SOURCES[source];
    const reply = await load(ctx, timeoutMs ? { ...request, timeoutMs } : request);
    const found = reply && reply !== 'refused' ? list(reply) : null;
    // Ohne Treffer lässt die Bundesagentur die Liste weg.
    if (reply === 'refused' || reply && (Array.isArray(found) ? found.length && found.every((job) => job?.[id] == null) : reply.maxErgebnisse !== 0)) ctx.rebuilt?.(source);
    const seen = new Set((search.known[source] ?? []).map(String));
    const out: Posting[] = [];
    for (const job of Array.isArray(found) ? found as (Raw | null)[] : []) {
      const external = job?.[id] == null ? '' : String(job[id]);
      if (!job || !external || seen.has(external)) continue;
      seen.add(external);
      try {
        const { board, ...rest } = read(job, external);
        out.push({ source, board, external_id: external, ...rest });
      } catch { /* ein unlesbarer Eintrag kostet nur sich */ }
    }
    return out;
  }));
  return lists.flat();
}
