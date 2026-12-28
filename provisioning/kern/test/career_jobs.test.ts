// Stellen-Suche: Quellen, Auswahl und der ganze Zeitplan. Die Sollwerte stammen aus dem letzten n8n-Ablauf, nicht aus dem Kern: Weicht der
// Kern ab, ist der Kern falsch. Börsen, Modell und Telegram sind Attrappen. Gesendet wird nichts: Die vorgemerkten Stellen zeigt die
// Morgen-Nachricht.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import refreshSignals from '../../../packages/career/kern/crons/refresh_market_signals.ts';
import scoreJobs, { choose } from '../../../packages/career/kern/crons/score_jobs.ts';
import { fetchPostings } from '../../../packages/career/kern/lib/job_sources.ts';
import type { Search, Source } from '../../../packages/career/kern/lib/job_sources.ts';
import { textAccess } from '../src/card_text.ts';
import { makeHttp } from '../src/http.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, Db, HttpClient, HttpRequest, JsonObject, ModelRequest, Queryable } from '../src/types.ts';
import { cronBench } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { collectLog, freshDb, household, mocks, ownModel } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { BOARDS, startJobBoards, startRecorder } from './recorder.ts';
import type { JobBoards, Recorder } from './recorder.ts';

const CRON = 'career.score_jobs';
const KEYS = { ADZUNA_APP_ID: 'test-fake-adzuna-id', ADZUNA_APP_KEY: 'test-fake-adzuna-key', JSEARCH_API_KEY: 'test-fake-jsearch-key' };
const LIB_KEYS = { adzunaId: KEYS.ADZUNA_APP_ID, adzunaKey: KEYS.ADZUNA_APP_KEY, jsearchKey: KEYS.JSEARCH_API_KEY };

// ---- Börsen -------------------------------------------------------------------------------------------------------
type Replies = Record<Source, JsonObject>;
const REPLIES: Replies = { bundesagentur: BOARDS.bundesagentur.reply, adzuna: BOARDS.adzuna.reply, jsearch: BOARDS.jsearch.reply };
let calls: HttpRequest[] = [];
// Antwort oder Fehler eines Falls; undefined = die Attrappe antwortet mit ihren Stellen.
// Text = eine Seite statt JSON.
let answer: (source: Source, nth: number) => JsonObject | string | number | null | undefined;
const sourceOf = (req: HttpRequest): Source => (Object.keys(BOARDS) as Source[]).find((s) => BOARDS[s].host === new URL(req.url).host) ?? assert.fail(`fremde Adresse ${req.url}`);
const called = () => calls.map(sourceOf);
const board: HttpClient = { async request(req) {
  calls.push(req);
  const reply = answer(sourceOf(req), called().filter((s) => s === sourceOf(req)).length);
  if (reply === undefined) return boards.http.request(req);
  if (reply === 0) throw new KernError('http', 'http_timeout');
  return { status: typeof reply === 'number' ? reply : 200, contentType: 'application/json', body: Buffer.alloc(0), json: <T>() => {
    if (typeof reply === 'string') throw new KernError('http', 'http_invalid_json');
    return (typeof reply === 'number' ? {} : reply) as T;
  } };
} };

// ---- Sollwerte ----------------------------------------------------------------------------------------------------
// Alle lesbaren Stellen der drei Attrappen, in der Reihenfolge der Anfrage ans Modell (auch die der Schlüssel).
const PAGE = 'https://www.arbeitsagentur.de/jobsuche/jobdetail/';
const POSTINGS = [
  { source: 'bundesagentur', board: null, external_id: 'kern-1', title: 'Töpferin (m/w/d)', employer: 'Beispiel GmbH', location: 'Musterstadt 00000', url: `${PAGE}kern-1`,
    raw: { entry: '2027-02-01', published: '2026-12-01', beruf: 'Töpfer/in' } },
  // Die Seite nimmt einen Schrägstrich nur doppelt verschlüsselt.
  { source: 'bundesagentur', board: null, external_id: 'kern/2 ü', title: 'Glaser/in', employer: null, location: '00000', url: `${PAGE}kern%252F2%20%C3%BC`, raw: { entry: null, published: null, beruf: 'Glaser/in' } },
  { source: 'bundesagentur', board: null, external_id: 'bekannt', title: 'Schon da', employer: null, location: null, url: `${PAGE}bekannt`, raw: { entry: null, published: null, beruf: null } },
  { source: 'bundesagentur', board: null, external_id: '3', title: 'Stelle', employer: null, location: null, url: `${PAGE}3`, raw: { entry: null, published: null, beruf: null } },
  { source: 'adzuna', board: null, external_id: 'kern-1', title: 'Keramik *Studio* [Teilzeit]', employer: 'Muster & Co', location: 'Musterstadt, Beispielland', url: 'https://example.org/a?x=1&y=2',
    raw: { created: '2026-12-02T08:00:00Z', salary_min: 0, salary_max: 41000.5, category: 'Handwerk' } },
  { source: 'adzuna', board: null, external_id: 'bekannt', title: 'In dieser Quelle neu', employer: null, location: null, url: null, raw: { created: null, salary_min: null, salary_max: null, category: null } },
  { source: 'adzuna', board: null, external_id: '5', title: ' ', employer: null, location: null, url: null, raw: { created: null, salary_min: null, salary_max: null, category: null } },
  { source: 'adzuna', board: null, external_id: '6', title: 'Stelle', employer: null, location: null, url: null, raw: { created: null, salary_min: null, salary_max: null, category: null } },
  { source: 'jsearch', board: 'Beispiel-Börse', external_id: 'kern_j1', title: 'Ton_Meisterin', employer: 'Muster AG', location: 'Musterstadt, DE', url: 'https://example.org/j_1',
    raw: { posted: '2026-12-03', remote: false, etype: 'FULLTIME' } },
  { source: 'jsearch', board: null, external_id: 'kern_j2', title: 'Stelle', employer: null, location: null, url: null, raw: { posted: null, remote: null, etype: null } },
];
const SYSTEM = 'You rate how well each job posting fits a candidate, for a job-change copilot. For EACH posting output an integer score from 1 to 4 (1 = poor fit, 2 = weak, 3 = good, 4 = excellent) and ONE short reasoning sentence, written in the language named in the user message (the candidate language). Weigh: the candidate current role, skills and experience (profile); the target roles, industries and locations (planning); and the learned likes/dislikes (preferences) - a disliked aspect or industry lowers the score, a preferred aspect raises it. Return one entry per posting in scores, using the exact integer index i of each posting.';
const SCORES_SCHEMA = { type: 'object', properties: { scores: { type: 'array', items: { type: 'object', properties: { i: { type: 'integer' }, score: { type: 'integer' }, reasoning: { type: 'string' } },
  required: ['i', 'score', 'reasoning'], additionalProperties: false } } }, required: ['scores'], additionalProperties: false };
// ---- Aufbau -------------------------------------------------------------------------------------------------------
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
let bare: CronBench;
let full: CronBench;
let model: string;
let boards: JobBoards;
// Ganze Anfragen ans Modell: Die Attrappe schreibt nur einen Teil mit.
let recorder: Recorder;

before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  await admin.many("INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('score_jobs', 'career', 'person', false)");
  model = await ownModel(admin, 'job_scorer');
  m = await mocks();
  boards = await startJobBoards();
  recorder = await startRecorder(m.modelUrl);
  const seen = { ...m, modelUrl: recorder.url };
  bare = cronBench({ db, admin }, seen, { http: board });
  full = cronBench({ db, admin }, seen, { http: board, secrets: KEYS });
});
after(async () => { await recorder?.stop(); boards?.stop(); await m?.stop(); await drop?.(); });
beforeEach(async () => {
  calls = [];
  recorder.calls.length = 0;
  answer = () => undefined;
  await admin.many('DELETE FROM career.job_matches');
  await admin.many('DELETE FROM agent.reminder_prefs');
  await admin.many("DELETE FROM agent.core_contexts WHERE name LIKE 'career\\_%\\_\\_kern\\_%'");
  await bare.reset();
});

const context = (name: string, facts: JsonObject) => admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata)
  VALUES ($1, 't', NULL, 'lazy', 'x', 'agent', $2::jsonb)`, [name, JSON.stringify({ facts })]);
const optIn = (person: string) => admin.many("INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ($1, 'score_jobs', true)", [person]);
async function seeker(person: string, planning: JsonObject = { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'] }): Promise<void> {
  await context(`career_planning__${person}`, planning);
  await optIn(person);
}
const TWO = ['kern_erika', 'kern_lena'];
const scores = (...list: number[]): string => JSON.stringify({ scores: list.map((score, i) => ({ i, score, reasoning: `Grund ${i}` })) });
const rated = (final: string, more: JsonObject = {}) => m.scenarios([{ match: 'Score each posting now.', final, ...more }]);
const matches = () => admin.many<JsonObject>('SELECT source, external_id, score, to_offer FROM career.job_matches ORDER BY id');

// ---- Quellen ------------------------------------------------------------------------------------------------------
const signal = new AbortController().signal;
const ON = { bundesagentur: true, adzuna: true, jsearch: true };

test('Quellen: Adressen, Kopfzeilen, Wartezeit und Stellen; bekannt gilt nur je Quelle', async () => {
  // Je Suche: der Teil der Adresse, der von ihr abhängt (Bundesagentur, Adzuna, JSearch), und die Stellen, die sie schon kennt.
  const searches: [Search, string, string, string, number[]][] = [
    [{ planning: { target_roles: [{ title: ' Töpfer/in & Glas ' }, { title: 'zweite' }], target_locations: ['Bad Musterstadt', 'zweiter'], search_radius_km: 30.4 },
      employment_filter: { ba_arbeitszeit: 'vz;tz', adzuna_param: 'full_time', jsearch_employment_types: 'FULLTIME,PARTTIME' }, sources_enabled: ON, known: { bundesagentur: ['bekannt', '3'], jsearch: ['kern-1'] } },
    '&was=T%C3%B6pfer%2Fin%20%26%20Glas&wo=Bad%20Musterstadt&umkreis=30&arbeitszeit=vz%3Btz', '&what=T%C3%B6pfer%2Fin%20%26%20Glas&where=Bad%20Musterstadt&distance=30&full_time=1',
    'T%C3%B6pfer%2Fin%20%26%20Glas%20in%20Bad%20Musterstadt%2C%20Germany&country=de&language=de&num_pages=1&date_posted=week&employment_types=FULLTIME%2CPARTTIME', [2, 3]],
    [{ planning: { target_roles: [{ title: 'Töpfer/in' }], search_radius_km: '12' }, employment_filter: {}, sources_enabled: ON, known: {} },
      '&was=T%C3%B6pfer%2Fin', '&what=T%C3%B6pfer%2Fin', 'T%C3%B6pfer%2Fin%2C%20Germany&country=de&language=de&num_pages=1&date_posted=week', []],
    [{ planning: { target_roles: [{}], target_locations: ['Musterstadt'], search_radius_km: 0 }, employment_filter: null, sources_enabled: ON, known: {} },
      '&wo=Musterstadt&umkreis=50', '&where=Musterstadt&distance=50', 'Job%20in%20Musterstadt%2C%20Germany&country=de&language=de&num_pages=1&date_posted=week', []],
    // Über 200 km lehnt die Bundesagentur die Anfrage ab.
    [{ planning: { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'], search_radius_km: 300 }, employment_filter: {}, sources_enabled: ON, known: {} },
      '&was=T%C3%B6pfer%2Fin&wo=Musterstadt&umkreis=200', '&what=T%C3%B6pfer%2Fin&where=Musterstadt&distance=300',
      'T%C3%B6pfer%2Fin%20in%20Musterstadt%2C%20Germany&country=de&language=de&num_pages=1&date_posted=week', []],
  ];
  for (const [search, agency, adzuna, jsearch, known] of searches) {
    calls = [];
    assert.deepEqual(await fetchPostings({ http: board, signal }, search, LIB_KEYS), POSTINGS.filter((_, i) => !known.includes(i)));
    // Ohne Reihenfolge nach Datum kämen jeden Tag dieselben Stellen.
    assert.deepEqual(calls.map((c) => [c.url, c.headers, c.timeoutMs]), [
      [`https://rest.arbeitsagentur.de/jobboerse/jobsuche-service/pc/v6/jobs?size=50&page=1&sort=veroeffdatum${agency}`, { 'X-API-Key': 'jobboerse-jobsuche' }, 15_000],
      [`https://api.adzuna.com/v1/api/jobs/de/search/1?results_per_page=50&max_days_old=14&sort_by=date&content-type=application/json${adzuna}&app_id=test-fake-adzuna-id&app_key=test-fake-adzuna-key`, undefined, 15_000],
      [`https://jsearch.p.rapidapi.com/search-v2?query=${jsearch}`, { 'x-rapidapi-host': 'jsearch.p.rapidapi.com', 'x-rapidapi-key': 'test-fake-jsearch-key' }, 60_000]]);
  }
});

test('Quellen: Ausfall, fehlender Schlüssel und Schalter kosten nur die eine Quelle, ein unlesbarer oder doppelter Eintrag nur sich', async () => {
  const search: Search = { planning: { target_roles: [{ title: 'Töpfer/in' }] }, employment_filter: {}, sources_enabled: ON, known: {} };
  const run = async (change: Partial<Search>, keys = LIB_KEYS as Partial<typeof LIB_KEYS>, at = signal) => {
    calls = [];
    return (await fetchPostings({ http: board, signal: at }, { ...search, ...change }, keys)).map((p) => `${p.source}:${p.external_id}`);
  };
  answer = (source, nth) => (source === 'bundesagentur' ? 500 : source === 'adzuna' && nth === 1 ? 0 : REPLIES[source]);
  assert.deepEqual(await run({}), ['adzuna:kern-1', 'adzuna:bekannt', 'adzuna:5', 'adzuna:6', 'jsearch:kern_j1', 'jsearch:kern_j2']);
  assert.deepEqual(called().sort(), ['adzuna', 'adzuna', 'bundesagentur', 'bundesagentur', 'jsearch'], 'je Quelle höchstens zwei Versuche');

  // Ein halbes Ersatzzeichen lässt sich nicht in eine Adresse schreiben.
  answer = () => ({ ergebnisliste: [{ referenznummer: 'a' }, { referenznummer: '\ud800' }, { referenznummer: 'a', stellenangebotsTitel: 'noch einmal' }, { referenznummer: 'b' }] });
  assert.deepEqual(await run({}, { adzunaId: 'nur die Kennung' }), ['bundesagentur:a', 'bundesagentur:b']);
  assert.deepEqual(called(), ['bundesagentur']);
  assert.deepEqual(await run({ sources_enabled: { bundesagentur: false, adzuna: false, jsearch: false } }), []);
  assert.deepEqual(called(), []);

  const stop = new AbortController();
  answer = () => { setTimeout(() => stop.abort(new KernError('run', 'stopped')), 20); return 500; };
  await assert.rejects(run({}, {}, stop.signal));
  assert.equal(calls.length, 1, 'nach dem Abbruch kein zweiter Versuch');
});

// ---- Auswahl ------------------------------------------------------------------------------------------------------
test('Auswahl: die besten bis zur Höchstzahl, bei Gleichstand die erste, dazu genau eine darunter; ohne Bewertung keine', () => {
  for (const [list, threshold, max, want, below] of [
    [[1, 3, 4, 2, 3, 2], 3, 2, [1, 2, 3], 3], [[3, 3, 3], 3, 2, [0, 1], null], [[2, 1, 2], 3, 7, [0], 0], [[1, 4], 1, 7, [0, 1], null], [[null, null, null], 3, 7, [], null], [[2, null, 3], 4, 0, [2], 2],
  ] as const) {
    const { offered, stretch } = choose(list.map((score, i) => ({ i, score })), threshold, max);
    assert.deepEqual([[...offered].sort(), stretch], [want, below], String(list));
  }
});

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
test('Zwei Personen: ganze Anfrage, gespeicherte und vorgemerkte Stellen, jede in ihrer Sprache; der zweite Lauf fragt das Modell nicht', async () => {
  await seeker('kern_erika', { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'], employment_types: ['Teilzeit'] });
  await seeker('kern_lena');
  // Ohne eigenes Ja keine Suche.
  await context('career_planning__kern_kim', { target_roles: [{ title: 'Nie gesucht' }] });
  await context('career_profile__kern_erika', { skills: [{ name: 'Glasur', level: 'gut', since: '2015' }] });
  await context('career_preferences__kern_erika', { preferred_aspects: ['ruhig, hell', 'Garten'] });
  await full.setLang(1, 'en');
  // Eine gewählte Stelle ohne Titel (Adzuna 5) lehnt die Datenbank ab: keine Zeile.
  const final = { kern_erika: scores(3, 1, 4, 2, 4, 2, 4, 1, 3, 2), kern_lena: scores(1, 1, 1, 1, 1, 2, 1, 1, 1, 1) };
  await m.scenarios([{ match: 'reasoning sentences: de', final: final.kern_erika }, { match: 'reasoning sentences: en', final: final.kern_lena }]);

  const { sent, rows, ran } = await full.run(CRON);
  assert.equal(ran, true);
  assert.equal(calls.length, 6);
  for (const { url, headers } of calls) {
    const { host, searchParams: q } = new URL(url);
    assert.deepEqual([q.get('app_id'), q.get('app_key'), headers?.['x-rapidapi-key']], host === 'api.adzuna.com' ? [KEYS.ADZUNA_APP_ID, KEYS.ADZUNA_APP_KEY, undefined]
      : host === 'jsearch.p.rapidapi.com' ? [null, null, KEYS.JSEARCH_API_KEY] : [null, null, undefined], host);
  }

  const listed = JSON.stringify(POSTINGS.map((posting, i) => ({ i, ...posting })));
  // below = die eine Stelle unter der Schwelle.
  const wanted = [
    { person: 'kern_erika', given: [3, 1, 4, 2, 4, 2, 4, 1, 3, 2], offered: [0, 2, 3, 4, 8], below: 3, content: `Candidate profile:
- Kompetenzen: Glasur (gut, seit 2015)
All skills (name, level, since): [{"name":"Glasur","level":"gut","since":"2015"}]
Target roles, industries and locations (planning): {"target_roles":[{"title":"Töpfer/in"}],"employment_types":["Teilzeit"],"target_locations":["Musterstadt"]}
Learned preferences (likes/dislikes from feedback):
- Wichtig: ruhig, hell; Garten
Job postings to score (each has an index i): ${listed}
Candidate language for the reasoning sentences: de (Deutsch)
Score each posting now.` },
    { person: 'kern_lena', given: [1, 1, 1, 1, 1, 2, 1, 1, 1, 1], offered: [5], below: 5, content: `Candidate profile:
not captured
All skills (name, level, since): []
Target roles, industries and locations (planning): {"target_roles":[{"title":"Töpfer/in"}],"target_locations":["Musterstadt"]}
Learned preferences (likes/dislikes from feedback):
none
Job postings to score (each has an index i): ${listed}
Candidate language for the reasoning sentences: en (English)
Score each posting now.` },
  ];
  // Welche Person zuerst dran ist, legt niemand fest.
  const asked = recorder.calls.map(({ body: { stream: _stream, system, ...body } }) => ({ ...body, system: (system as { text: string }[]).map((s) => s.text).join('') }) as JsonObject);
  const byContent = (list: JsonObject[]) => list.sort((x, y) => (JSON.stringify(x.messages) < JSON.stringify(y.messages) ? -1 : 1));
  assert.deepEqual(byContent(asked), byContent(wanted.map(({ content }) => ({ model, max_tokens: 16_000, system: SYSTEM, messages: [{ role: 'user', content }],
    output_config: { effort: 'low', format: { type: 'json_schema', schema: SCORES_SCHEMA } } }))));
  const stored = await admin.many<JsonObject>(`SELECT source, board, person_id, external_id, title, employer, location, url, score, score_reasoning, is_serendipity, to_offer, raw
    FROM career.job_matches ORDER BY person_id, id`);
  assert.deepEqual(stored, wanted.flatMap(({ person, given, offered, below }) => POSTINGS.map((posting, i) => (
    { ...posting, person_id: person, score: given[i]!, score_reasoning: `Grund ${i}`, is_serendipity: i === below, to_offer: offered.includes(i) })).filter((s) => s.title !== ' ')));
  assert.deepEqual(sent, []);
  assert.ok(JSON.stringify(recorder.calls).includes('Wichtig: ruhig, hell; Garten'), 'Vorlieben einzeln erkennbar');
  assert.deepEqual(rows.filter((r) => r.event === 'model_call').map((r) => r.fields.wf), ['agent.career.cron_score_jobs', 'agent.career.cron_score_jobs']);

  recorder.calls.length = 0;
  const count = (await matches()).length;
  // Adzuna 5 wurde nie gespeichert und bleibt deshalb neu.
  answer = (source) => (source === 'adzuna' ? { results: (REPLIES.adzuna.results as JsonObject[]).filter((j) => j.id !== 5) } : REPLIES[source]);
  const again = await full.run(CRON);
  assert.deepEqual([again.sent, recorder.calls.length, again.ran, (await matches()).length], [[], 0, true, count]);
});

test('Ohne brauchbare Bewertung ist alles gespeichert und nichts vorgemerkt; der nächste Lauf bewertet eine Woche lang nach', async (t) => {
  // Ein Modell, das nicht rechtzeitig antwortet: dieselbe Grenze, nur kürzer.
  const real = AbortSignal.timeout.bind(AbortSignal);
  t.mock.method(AbortSignal, 'timeout', (ms: number) => real(ms === 120_000 ? 1_000 : ms));
  await seeker('kern_lena');
  answer = () => ({ ergebnisliste: [{ referenznummer: 'neu', stellenangebotsTitel: 'Töpferin' }, { referenznummer: 'alt', stellenangebotsTitel: 'Glaserin' }] });
  for (const [final, more] of [['x', { http_status: 400 }], [scores(4, 4), { stop_reason: 'max_tokens' }], [scores(4, 4), { delay_ms: 5_000 }], [JSON.stringify({ andere: [] }), {}]] as const) {
    await rated(final, more);
    const { sent, ran, prompts } = await bare.run(CRON);
    assert.deepEqual([sent, ran, prompts.length], [[], true, 1], JSON.stringify([final, more]));
    assert.deepEqual(await matches(), [{ source: 'bundesagentur', external_id: 'neu', score: null, to_offer: false }, { source: 'bundesagentur', external_id: 'alt', score: null, to_offer: false }]);
  }
  // Ohne Zugangsdaten fragt der Zeitplan nur die offene Quelle, und niemand bekommt einen Alarm.
  assert.deepEqual([...new Set(called())], ['bundesagentur']);

  await admin.many("UPDATE career.job_matches SET created_at = now() - interval '8 days' WHERE external_id = 'alt'");
  await rated(scores(4, 4));
  await bare.run(CRON);
  assert.deepEqual((await matches()).map((r) => [r.score, r.to_offer]), [[4, true], [null, false]]);
});

test('Ein Urteil außerhalb von 1 bis 4 ist keines: gespeichert ohne Bewertung und nicht vorgemerkt; die übrigen gelten', async () => {
  await seeker('kern_lena');
  answer = () => ({ ergebnisliste: ['a', 'b', 'c', 'd'].map((referenznummer) => ({ referenznummer, stellenangebotsTitel: 'Töpferin' })) });
  await rated(scores(9, 3, 0, 2));
  await bare.run(CRON);
  assert.deepEqual((await matches()).map((r) => [r.external_id, r.score, r.to_offer]), [['a', null, false], ['b', 3, true], ['c', null, false], ['d', 2, true]]);
});

test('Ohne Zielrolle, ohne eigenes Ja und mit Notschalter aus fragt niemand eine Börse; ohne Modell-Einstellung bricht der Lauf vorher ab', async () => {
  await seeker('kern_erika', { target_roles: [], target_locations: ['Musterstadt'] });
  await context('career_planning__kern_lena', { target_roles: [{ title: 'Töpfer/in' }] });
  assert.equal((await bare.run(CRON)).ran, true);
  assert.deepEqual([calls.length, recorder.calls.length], [0, 0]);

  await optIn('kern_lena');
  const rename = (from: string, to: string) => admin.many("UPDATE core.config SET key = $2 WHERE category = 'model' AND key = $1", [from, to]);
  await rename('job_scorer', 'job_scorer_weg');
  const unset = await bare.run(CRON);
  await rename('job_scorer_weg', 'job_scorer');
  assert.deepEqual([unset.ran, unset.sent, unset.alarms.length, calls.length], [false, [], 1, 0]);

  await bare.setConfig('cron_enable', 'score_jobs', 'false');
  const off = await bare.run(CRON);
  await bare.setConfig('cron_enable', 'score_jobs', 'true');
  assert.deepEqual([off.ran, off.sent, calls.length, off.rows.find((r) => r.event === 'schedule_skipped')?.fields.reason], [false, [], 0, 'switched_off']);
});

test('Hat eine Börse ihre Antwort umgebaut, erfährt es der Owner einmal; keine Treffer und ein Ausfall sind kein Alarm', async () => {
  await seeker('kern_lena');
  await rated(scores(1, 1));
  for (const [reply, wanted] of [
    [{ maxErgebnisse: 3, stellenangebote: [{ refnr: 'a' }] }, 'job_answer_bundesagentur'], [{ ergebnisliste: [{ nummer: 'a' }, null] }, 'job_answer_bundesagentur'],
    [{ maxErgebnisse: 0, page: 1 }, null], [{ ergebnisliste: [] }, null], [500, null], [429, null], [400, 'job_answer_bundesagentur'], ['<html>', 'job_answer_bundesagentur'], [null, 'job_answer_bundesagentur']] as const) {
    answer = () => reply as never;
    const { sent, alarms, code } = await bare.run(CRON);
    assert.deepEqual([code ?? null, sent, alarms], [wanted, [], wanted ? [`cron ${CRON} ${wanted}`] : []], JSON.stringify(reply));
  }
});

test('Eine abgelehnte Börse kostet weder die übrigen Börsen noch eine Person etwas; ein echter Fehler geht in der Meldung vor', async () => {
  for (const person of TWO) await seeker(person);
  answer = (source) => ({ adzuna: 401, jsearch: { data: [] }, bundesagentur: { ergebnisliste: [{ referenznummer: 'a', stellenangebotsTitel: 'Töpferin' }] } })[source];
  await rated(scores(4));
  const first = await full.run(CRON);
  assert.equal(first.code, 'job_answer_adzuna');
  assert.deepEqual((await matches()).map((r) => r.to_offer), [true, true], 'für beide Personen vorgemerkt');
  assert.deepEqual([...new Set(first.rows.filter((r) => r.event === 'tool_error').map((r) => r.fields.code))].sort(), ['job_answer_adzuna', 'job_answer_jsearch']);

  await admin.many('DELETE FROM career.job_matches');
  await rated(scores(4));
  // Der Fehler einer Person hält die andere nicht auf.
  await admin.many(`CREATE FUNCTION career.zz_refuse() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN IF NEW.person_id = 'kern_erika' THEN RAISE EXCEPTION 'nein'; END IF; RETURN NEW; END $f$`);
  await admin.many('CREATE TRIGGER zz_refuse BEFORE INSERT ON career.job_matches FOR EACH ROW EXECUTE FUNCTION career.zz_refuse()');
  try { assert.equal((await full.run(CRON)).code, 'write_failed'); } finally { await admin.many('DROP FUNCTION career.zz_refuse() CASCADE'); }
  assert.equal((await matches()).length, 1);
});

test('Ist unklar, ob ein Treffer gespeichert ist, oder endet der Lauf beim Bewerten: nichts wird mehr geschrieben, auch nicht für die zweite Person', async () => {
  for (const person of TWO) await seeker(person);
  let writes = 0;
  const ctx = { ...textAccess(admin), db, http: board, signal, secret: () => undefined, model: { create: async () => { throw new KernError('model', 'overloaded'); } },
    write: async () => { writes++; throw new KernError('run', 'write_unknown'); } } as unknown as CronContext;
  await assert.rejects(scoreJobs.run(ctx), { code: 'write_unknown' });
  assert.equal(writes, 1);

  const run = new AbortController();
  let reason: unknown;
  const create = async (req: ModelRequest) => { run.abort(new KernError('run', 'stopped')); reason = req.signal!.reason; throw reason; };
  await assert.rejects(scoreJobs.run({ ...ctx, signal: run.signal, model: { ...ctx.model, create } }), { code: 'stopped' });
  assert.deepEqual([writes, reason], [1, run.signal.reason], 'auch die Anfrage ans Modell endet');
});

test('Die Schlüssel der Börsen stehen in keinem Protokoll und in keinem Lauf-Schritt', async () => {
  await seeker('kern_lena');
  await rated(scores(4));
  const { log, rows } = collectLog();
  // Der echte Zugang lehnt die Adresse vor dem Verbinden ab; nur die offene Quelle antwortet.
  const real = makeHttp({ allow: [] }, { log, resolve: async () => [{ address: '127.0.0.1', family: 4 }] });
  const http: HttpClient = { request: (req) => (sourceOf(req) === 'bundesagentur' ? board.request(req) : real.request(req)) };
  const run = await cronBench({ db, admin }, m, { http, secrets: KEYS }).run(CRON);
  assert.ok((await matches()).length > 0);
  assert.deepEqual([...new Set(rows.map((r) => r.fields.host))].sort(), ['api.adzuna.com', 'jsearch.p.rapidapi.com']);
  const stored = await admin.many('SELECT to_jsonb(r) AS run, (SELECT jsonb_agg(to_jsonb(s)) FROM agent.run_steps s WHERE s.run_id = r.run_id) AS steps FROM agent.runs r');
  const kept = JSON.stringify([rows, run.rows, stored]);
  assert.ok(kept.includes('write_finished'), 'das Protokoll ist nicht leer');
  for (const key of Object.values(KEYS)) assert.ok(!kept.includes(key), key);
});

// ---- Markt-Zahlen -------------------------------------------------------------------------------------------------
test('Markt-Zahlen: Such-Paare, Adressen und Zahlen; ein Ausfall kostet nur sein Paar', async () => {
  await context('career_planning__kern_erika', { target_roles: [{ title: ' Töpfer/in & Glas ' }, { title: 'zweite' }], target_locations: ['Bad Musterstadt', 'zweiter'] });
  await context('career_planning__kern_lena', { target_roles: [{ title: 'Glaserin' }] });
  await context('career_planning__kern_max', { target_roles: [{ title: 'Glaserin' }], target_locations: ['Remote'] });
  await context('career_planning__kern_kim', { target_roles: [{ title: 'Weberin' }], target_locations: ['Musterstadt'] });
  const asked: HttpRequest[] = [];
  const reply = (req: HttpRequest): JsonObject => {
    asked.push(req);
    if (new URL(req.url).searchParams.get('was') === 'Weberin') throw new KernError('http', 'http_timeout');
    // Kennt die Bundesagentur den Ort nicht, ist die Null keine Zahl.
    return new URL(req.url).searchParams.get('wo') === 'Remote' ? { maxErgebnisse: 0, woOutput: { suchmodus: 'UNGUELTIG' } } : { maxErgebnisse: 42, woOutput: { suchmodus: 'UMKREISSUCHE' } };
  };

  let written: JsonObject = {};
  const http = { request: async (req: HttpRequest) => { const body = reply(req); return { status: 200, json: () => body }; } };
  const ran = await refreshSignals.run({ db, http, write: async (_to: unknown, p: JsonObject) => { written = p; return { ok: true, upserted: 2 }; } } as unknown as CronContext);

  // Die Reihenfolge der Paare legt die Datenbank fest.
  const sorted = (list: unknown[]) => list.map((v) => JSON.stringify(v)).sort();
  const read = asked.map(({ url, headers, timeoutMs }) => { const { origin, pathname, searchParams } = new URL(url); return [origin + pathname, [...searchParams].sort(), headers, timeoutMs]; });
  assert.deepEqual(sorted(read), sorted([['Töpfer/in & Glas', 'Bad Musterstadt'], ['Glaserin'], ['Glaserin', 'Remote'], ['Weberin', 'Musterstadt']].map(([was, wo]) => [
    'https://rest.arbeitsagentur.de/jobboerse/jobsuche-service/pc/v6/jobs', [['page', '1'], ['size', '1'], ['was', was], ...(wo ? [['wo', wo]] : [])], { 'X-API-Key': 'jobboerse-jobsuche' }, 15_000])));
  assert.deepEqual(sorted(written.signals as JsonObject[]), sorted([['Töpfer/in & Glas', 'Bad Musterstadt'], ['Glaserin', '']].map(([primary, secondary]) => (
    { kind: 'postings', primary, secondary, postings_count: 42, raw: { maxErgebnisse: 42 } }))));
  assert.deepEqual(ran, { pairs: 4, upserted: 2 });
  // Das Leerzeichen als Pluszeichen, nicht als %20 wie bei der Stellen-Suche.
  assert.deepEqual(asked.flatMap(({ url }) => /Bad.*Musterstadt/.exec(url) ?? []), ['Bad+Musterstadt']);
});
