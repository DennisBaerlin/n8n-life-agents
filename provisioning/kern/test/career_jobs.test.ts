// Stellen-Suche: Quellen, Auswahl, Karte und der ganze Zeitplan. Maßstab sind die Knoten des gebauten n8n-Ablaufs; Börsen, Modell und
// Telegram sind Attrappen.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import refreshSignals from '../../../packages/career/kern/crons/refresh_market_signals.ts';
import scoreJobs, { choose } from '../../../packages/career/kern/crons/score_jobs.ts';
import { JOB_CARD_KEYS, jobCard } from '../../../packages/career/kern/lib/job_card.ts';
import { fetchPostings } from '../../../packages/career/kern/lib/job_sources.ts';
import type { Search, Source } from '../../../packages/career/kern/lib/job_sources.ts';
import { textAccess } from '../src/card_text.ts';
import { makeHttp } from '../src/http.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, Db, HttpClient, HttpRequest, JsonObject, ModelRequest, Queryable } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { collectLog, freshDb, household, mocks, OWNER, ownModel, PARTNER, sleep } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { BOARDS, startJobBoards, startRecorder } from './recorder.ts';
import type { JobBoards, Recorder } from './recorder.ts';
import { builtNodes, evaluate, nodeOf, nodeView } from './tool_bench.ts';

const CRON = 'career.score_jobs';
const KEYS = { ADZUNA_APP_ID: 'test-fake-adzuna-id', ADZUNA_APP_KEY: 'test-fake-adzuna-key', JSEARCH_API_KEY: 'test-fake-jsearch-key' };
const LIB_KEYS = { adzunaId: KEYS.ADZUNA_APP_ID, adzunaKey: KEYS.ADZUNA_APP_KEY, jsearchKey: KEYS.JSEARCH_API_KEY };

// ---- Börsen -------------------------------------------------------------------------------------------------------
const FETCH: Record<Source, string> = { bundesagentur: 'Fetch BA', adzuna: 'Fetch Adzuna', jsearch: 'Fetch JSearch' };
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

// ---- Gebauter Ablauf ----------------------------------------------------------------------------------------------
const flow = builtNodes('career', 'agent.career.cron_score_jobs');
function shippedPostings(search: JsonObject, replies: Partial<Replies>) {
  const query = runCode(flow, 'Build query', [search])[0]!;
  const fetched = Object.fromEntries(Object.entries(replies).map(([source, reply]) => [FETCH[source as Source], [reply]]));
  const found = runCode(flow, 'Normalize postings', [], { 'Build query': [query], ...fetched })[0]!;
  return { query, found, postings: found.postings as JsonObject[] };
}
// Bewertete Stellen des Ablaufs; answer = Text des Modells.
const shippedScores = (found: JsonObject, answerText: string): JsonObject[] => runCode(flow, 'Apply scores', [], { 'Normalize postings': [found],
  'Score postings': [{ content: [{ type: 'text', text: answerText }], stop_reason: 'end_turn' }] });
async function shippedCard(chat: number, start: JsonObject) {
  const { t } = await admin.fn<JsonObject>('core.fn_ui_texts_for', { chat_id: String(chat), keys: [...JOB_CARD_KEYS] });
  return shippedSend('career', 'agent.career.sub_send_job_card', 'Send card', { Start: { ...start, chat_id: String(chat) } }, { t: t! });
}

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
const TWO = { kern_erika: OWNER, kern_lena: PARTNER };
const scores = (...list: number[]): string => JSON.stringify({ scores: list.map((score, i) => ({ i, score, reasoning: `Grund ${i}` })) });
const rated = (final: string, more: JsonObject = {}) => m.scenarios([{ match: 'Score each posting now.', final, ...more }]);
const matches = () => admin.many<JsonObject>('SELECT source, external_id, score FROM career.job_matches ORDER BY id');

// ---- Quellen ------------------------------------------------------------------------------------------------------
const signal = new AbortController().signal;
const ON = { bundesagentur: true, adzuna: true, jsearch: true };

test('Quellen: Adressen, Kopfzeilen und Stellen wie im gebauten Ablauf; bekannt gilt nur je Quelle', async () => {
  const searches: Search[] = [
    { planning: { target_roles: [{ title: ' Töpfer/in & Glas ' }, { title: 'zweite' }], target_locations: ['Bad Musterstadt', 'zweiter'], search_radius_km: 30.4 },
      employment_filter: { ba_arbeitszeit: 'vz;tz', adzuna_param: 'full_time', jsearch_employment_types: 'FULLTIME,PARTTIME' }, sources_enabled: ON, known: { bundesagentur: ['bekannt', '3'], jsearch: ['kern-1'] } },
    { planning: { target_roles: [{ title: 'Töpfer/in' }], search_radius_km: '12' }, employment_filter: {}, sources_enabled: ON, known: {} },
    { planning: { target_roles: [{}], target_locations: ['Musterstadt'], search_radius_km: 0 }, employment_filter: null, sources_enabled: ON, known: {} },
    { planning: { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'], search_radius_km: 300 }, employment_filter: {}, sources_enabled: ON, known: {} },
  ];
  for (const search of searches) {
    calls = [];
    const { query, postings } = shippedPostings(search as unknown as JsonObject, REPLIES);
    const got = await fetchPostings({ http: board, signal }, search, LIB_KEYS);
    assert.deepEqual(got, postings.map(({ i: _i, ...posting }) => posting));
    assert.ok(got.length >= 7, 'die Beispiele kommen an');
    assert.equal(got.find((p) => p.external_id === 'kern/2 ü')?.url, 'https://www.arbeitsagentur.de/jobsuche/jobdetail/kern%252F2%20%C3%BC', 'die Seite nimmt einen Schrägstrich nur doppelt verschlüsselt');
    const headers = (source: Source) => Object.fromEntries((nodeOf(flow, FETCH[source]).parameters as unknown as { headerParameters: { parameters: { name: string; value: string }[] } })
      .headerParameters.parameters.map((h) => [h.name, h.value]));
    // Die Zugangsdaten setzt n8n erst beim Senden ein.
    assert.deepEqual(calls.map((c) => [c.url, c.headers, c.timeoutMs]), [
      [query.ba_url, headers('bundesagentur'), 15_000],
      [`${String(query.adzuna_url)}&app_id=${LIB_KEYS.adzunaId}&app_key=${LIB_KEYS.adzunaKey}`, undefined, 15_000],
      [query.jsearch_url, { ...headers('jsearch'), 'x-rapidapi-key': LIB_KEYS.jsearchKey }, 60_000]]);
  }
  // Über 200 km lehnt die Bundesagentur die Anfrage ab, und ohne Reihenfolge kämen jeden Tag dieselben Stellen.
  const [agency, adzuna, jsearch] = calls.map((c) => new URL(c.url));
  assert.deepEqual([agency!.searchParams.get('umkreis'), agency!.searchParams.get('sort'), adzuna!.searchParams.get('distance'), jsearch!.pathname], ['200', 'veroeffdatum', '300', '/search-v2']);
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

// ---- Auswahl und Karte --------------------------------------------------------------------------------------------
test('Auswahl wie im gebauten Ablauf: die besten bis zur Höchstzahl, bei Gleichstand die erste, dazu genau eine darunter', () => {
  for (const [list, threshold, max, want] of [
    [[1, 3, 4, 2, 3, 2], 3, 2, [1, 2, 3]], [[3, 3, 3], 3, 2, [0, 1]], [[2, 1, 2], 3, 7, [0]], [[1, 4], 1, 7, [0, 1]], [[9, 0, 9], 3, 7, []], [[2, 9, 3], 4, 0, [2]],
  ] as const) {
    const built = shippedScores({ postings: list.map((_, i) => ({ i })), threshold, max_per_run: max }, scores(...list));
    const { shown, stretch } = choose(built.map((s, i) => ({ i, score: s.score as number | null })), threshold, max);
    const chosen = (field: string) => built.flatMap((s, i) => (s[field] === true ? [i] : []));
    assert.deepEqual([...shown].sort(), want, String(list));
    assert.deepEqual([want, stretch === null ? [] : [stretch]], [chosen('surface'), chosen('is_serendipity')], String(list));
  }
});

test('Karte in de, en und ko wie im gebauten Ablauf; Sonderzeichen kommen unverändert an', async () => {
  const whole = { score: 4, title: 'Daten *Beispiel* [x]', employer: 'Beispiel_GmbH', location: 'Musterstadt', board: 'Beispiel-Börse', url: 'https://example.org/job_1', reasoning: 'Passt `gut` {score}.' };
  const none = { employer: null, location: null, board: null, url: null, reasoning: null };
  for (const lang of ['de', 'en', 'ko']) {
    await bare.setLang(1, lang);
    const texts = await textAccess(admin).texts({ chatId: String(PARTNER), keys: JOB_CARD_KEYS });
    assert.equal(texts.lang, lang);
    for (const card of [{ ...whole, stretch: false }, { ...whole, stretch: true }, { ...whole, ...none, stretch: false }]) {
      const got = jobCard(texts, { id: 999999, ...card });
      const want = await shippedCard(PARTNER, { job_match_id: 999999, is_serendipity: card.stretch, ...card });
      assert.deepEqual([got.text, got.buttons.map((row) => row.map((x) => [x.text, x.data]))], [want.text, want.buttons], lang);
      assert.ok(got.text.includes(whole.title));
    }
  }
});

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
test('Zwei Personen: Anfrage, gespeicherte Zeilen und Karten wie im gebauten Ablauf, jede in ihrer Sprache; der zweite Lauf schickt nichts', async () => {
  await seeker('kern_erika', { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'], employment_types: ['Teilzeit'] });
  await seeker('kern_lena');
  // Ohne eigenes Ja keine Suche.
  await context('career_planning__kern_kim', { target_roles: [{ title: 'Nie gesucht' }] });
  await context('career_profile__kern_erika', { skills: [{ name: 'Glasur', level: 'gut', since: '2015' }] });
  await context('career_preferences__kern_erika', { preferred_aspects: ['ruhig, hell', 'Garten'] });
  await full.setLang(1, 'en');
  // Eine gewählte Stelle ohne Titel (Adzuna 5) lehnt die Datenbank ab: keine Zeile, keine Karte.
  const final = { kern_erika: scores(3, 1, 4, 2, 4, 2, 4, 1, 3, 2), kern_lena: scores(1, 1, 1, 1, 1, 2, 1, 1, 1, 1) };
  await m.scenarios([{ match: 'reasoning sentences: de', final: final.kern_erika }, { match: 'reasoning sentences: en', final: final.kern_lena }]);

  const persons = await admin.many<JsonObject>(nodeOf(flow, 'Enumerate persons').parameters.query!.replace(/^=/, ''));
  assert.deepEqual(persons.map((p) => p.person_id).sort(), Object.keys(TWO));
  const { sent, rows, ran } = await full.run(CRON);
  assert.equal(ran, true);
  assert.equal(calls.length, 6);
  for (const { url, headers } of calls) {
    const { host, searchParams: q } = new URL(url);
    assert.deepEqual([q.get('app_id'), q.get('app_key'), headers?.['x-rapidapi-key']], host === 'api.adzuna.com' ? [KEYS.ADZUNA_APP_ID, KEYS.ADZUNA_APP_KEY, undefined]
      : host === 'jsearch.p.rapidapi.com' ? [null, null, KEYS.JSEARCH_API_KEY] : [null, null, undefined], host);
  }

  const wanted: unknown[] = [];
  for (const [n, person] of persons.entries()) {
    const id = person.person_id as keyof typeof TWO;
    const { found } = shippedPostings(person, REPLIES);
    const request = JSON.parse(String(evaluate((nodeOf(flow, 'Score postings').parameters as unknown as { jsonBody: string }).jsonBody,
      { 'Loop persons': person, 'Load model config': { model: { job_scorer: 'claude-sonnet-latest' } } }, { $json: found }))) as JsonObject;
    const { stream: _stream, system, ...body } = recorder.calls[n]!.body;
    assert.deepEqual({ ...body, system: (system as { text: string }[]).map((s) => s.text).join('') }, { ...request, model }, id);

    const built = shippedScores(found, final[id]).filter((s) => String(s.title).trim());
    const stored = await admin.many<JsonObject>(`SELECT id, source, board, person_id, external_id, title, employer, location, url, score, score_reasoning, is_serendipity, raw
      FROM career.job_matches WHERE person_id = $1 ORDER BY id`, [id]);
    assert.deepEqual(stored.map(({ id: _id, ...row }) => row), built.map(({ chat_id: _chat, surface: _surface, ...row }) => row), id);
    for (const [i, s] of built.entries()) {
      if (s.surface === true) wanted.push(await shippedCard(TWO[id], { ...s, job_match_id: stored[i]!.id!, reasoning: s.score_reasoning! }));
    }
  }
  assert.deepEqual(sent, wanted);
  assert.deepEqual([sent.filter((s) => s.chat === String(OWNER)).length, sent.filter((s) => s.chat === String(PARTNER)).length], [5, 1]);
  assert.ok(JSON.stringify(recorder.calls).includes('Wichtig: ruhig, hell; Garten'), 'Vorlieben einzeln erkennbar');
  assert.deepEqual(rows.filter((r) => r.event === 'model_call').map((r) => r.fields.wf), ['agent.career.cron_score_jobs', 'agent.career.cron_score_jobs']);

  recorder.calls.length = 0;
  const count = (await matches()).length;
  // Adzuna 5 wurde nie gespeichert und bleibt deshalb neu.
  answer = (source) => (source === 'adzuna' ? { results: (REPLIES.adzuna.results as JsonObject[]).filter((j) => j.id !== 5) } : REPLIES[source]);
  const again = await full.run(CRON);
  assert.deepEqual([again.sent, recorder.calls.length, again.ran, (await matches()).length], [[], 0, true, count]);
});

test('Ohne brauchbare Bewertung ist alles gespeichert und nichts geschickt; der nächste Lauf bewertet eine Woche lang nach', async (t) => {
  // Ein Modell, das nicht rechtzeitig antwortet: dieselbe Grenze, nur kürzer.
  const real = AbortSignal.timeout.bind(AbortSignal);
  t.mock.method(AbortSignal, 'timeout', (ms: number) => real(ms === 120_000 ? 1_000 : ms));
  await seeker('kern_lena');
  answer = () => ({ ergebnisliste: [{ referenznummer: 'neu', stellenangebotsTitel: 'Töpferin' }, { referenznummer: 'alt', stellenangebotsTitel: 'Glaserin' }] });
  for (const [final, more] of [['x', { http_status: 400 }], [scores(4, 4), { stop_reason: 'max_tokens' }], [scores(4, 4), { delay_ms: 5_000 }], [JSON.stringify({ andere: [] }), {}]] as const) {
    await rated(final, more);
    const { sent, ran, prompts } = await bare.run(CRON);
    assert.deepEqual([sent, ran, prompts.length], [[], true, 1], JSON.stringify([final, more]));
    assert.deepEqual(await matches(), [{ source: 'bundesagentur', external_id: 'neu', score: null }, { source: 'bundesagentur', external_id: 'alt', score: null }]);
  }
  // Ohne Zugangsdaten fragt der Zeitplan nur die offene Quelle, und niemand bekommt einen Alarm.
  assert.deepEqual([...new Set(called())], ['bundesagentur']);

  await admin.many("UPDATE career.job_matches SET created_at = now() - interval '8 days' WHERE external_id = 'alt'");
  await rated(scores(4, 4));
  const { sent } = await bare.run(CRON);
  assert.deepEqual([sent.length, sent[0]?.chat, sent[0]?.text.includes('Töpferin')], [1, String(PARTNER), true]);
  assert.deepEqual((await matches()).map((r) => r.score), [4, null]);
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
  assert.deepEqual([unset.ran, unset.sent.map((s) => s.chat), calls.length], [false, [String(OWNER)], 0]);

  await bare.setConfig('cron_enable', 'score_jobs', 'false');
  const off = await bare.run(CRON);
  await bare.setConfig('cron_enable', 'score_jobs', 'true');
  assert.deepEqual([off.ran, off.sent, calls.length, off.rows.find((r) => r.event === 'schedule_skipped')?.fields.reason], [false, [], 0, 'switched_off']);
});

test('Lehnt Telegram die Karte der ersten Person ab, bekommt die zweite ihre; der Lauf gilt als gescheitert, mit einem Alarm', async () => {
  for (const person of Object.keys(TWO)) await seeker(person);
  answer = () => ({ ergebnisliste: [{ referenznummer: 'a', stellenangebotsTitel: 'Töpferin' }, { referenznummer: 'b', stellenangebotsTitel: 'Glaserin' }] });
  await rated(scores(4, 3));
  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  const { sent, code } = await bare.run(CRON);
  assert.equal(code, 'tg_400');
  const cards = sent.filter((s) => s.buttons.length);
  assert.equal(new Set(cards.map((s) => s.chat)).size, 2);
  assert.deepEqual(cards.map((s) => s.chat === cards[0]!.chat), [true, false, false], 'die erste Person bekommt keinen zweiten Versuch');
  assert.deepEqual(sent.filter((s) => !s.buttons.length).map((s) => s.chat), [String(OWNER)]);
  assert.equal((await matches()).length, 4);
});

test('Hat eine Börse ihre Antwort umgebaut, erfährt es der Owner einmal; keine Treffer und ein Ausfall sind kein Alarm', async () => {
  await seeker('kern_lena');
  await rated(scores(1, 1));
  for (const [reply, wanted] of [
    [{ maxErgebnisse: 3, stellenangebote: [{ refnr: 'a' }] }, 'job_answer_bundesagentur'], [{ ergebnisliste: [{ nummer: 'a' }, null] }, 'job_answer_bundesagentur'],
    [{ maxErgebnisse: 0, page: 1 }, null], [{ ergebnisliste: [] }, null], [500, null], [429, null], [400, 'job_answer_bundesagentur'], ['<html>', 'job_answer_bundesagentur'], [null, 'job_answer_bundesagentur']] as const) {
    answer = () => reply as never;
    const { sent, code } = await bare.run(CRON);
    assert.deepEqual([code ?? null, sent.map((s) => s.chat)], [wanted, wanted ? [String(OWNER)] : []], JSON.stringify(reply));
  }
});

test('Eine abgelehnte Börse kostet weder die übrigen Börsen noch eine Person etwas; ein echter Fehler geht in der Meldung vor', async () => {
  for (const person of Object.keys(TWO)) await seeker(person);
  answer = (source) => ({ adzuna: 401, jsearch: { data: [] }, bundesagentur: { ergebnisliste: [{ referenznummer: 'a', stellenangebotsTitel: 'Töpferin' }] } })[source];
  await rated(scores(4));
  const first = await full.run(CRON);
  assert.equal(first.code, 'job_answer_adzuna');
  assert.equal(new Set(first.sent.filter((s) => s.buttons.length).map((s) => s.chat)).size, 2, 'beide Personen bekommen ihre Karte');
  assert.deepEqual([...new Set(first.rows.filter((r) => r.event === 'tool_error').map((r) => r.fields.code))].sort(), ['job_answer_adzuna', 'job_answer_jsearch']);

  await admin.many('DELETE FROM career.job_matches');
  await rated(scores(4));
  await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
  assert.equal((await full.run(CRON)).code, 'tg_400');
});

test('Ist unklar, ob ein Treffer gespeichert ist, oder endet der Lauf beim Bewerten: nichts wird mehr geschrieben oder geschickt, auch nicht für die zweite Person', async () => {
  for (const person of Object.keys(TWO)) await seeker(person);
  let writes = 0;
  const ctx = { ...textAccess(admin), db, http: board, signal, secret: () => undefined, tg: { sendText: () => assert.fail('unerwartete Karte') }, model: { create: async () => { throw new KernError('model', 'overloaded'); } },
    write: async () => { writes++; throw new KernError('run', 'write_unknown'); } } as unknown as CronContext;
  await assert.rejects(scoreJobs.run(ctx), { code: 'write_unknown' });
  assert.equal(writes, 1);

  const run = new AbortController();
  let reason: unknown;
  const create = async (req: ModelRequest) => { run.abort(new KernError('run', 'stopped')); reason = req.signal!.reason; throw reason; };
  await assert.rejects(scoreJobs.run({ ...ctx, signal: run.signal, model: { ...ctx.model, create } }), { code: 'stopped' });
  assert.deepEqual([writes, reason], [1, run.signal.reason], 'auch die Anfrage ans Modell endet');
});

test('Zeitgrenze während des Sendens: keine weitere Karte', async () => {
  await seeker('kern_lena');
  // Der Kern lässt zwischen zwei Nachrichten an denselben Chat eine Sekunde.
  answer = () => ({ ergebnisliste: ['a', 'b', 'c', 'd', 'e', 'f'].map((id) => ({ referenznummer: id, stellenangebotsTitel: id })) });
  await rated(scores(4, 4, 4, 4, 4, 4));
  const limit = scoreJobs.timeoutS;
  scoreJobs.timeoutS = 3;
  try {
    const cards = () => m.tgCalls('sendMessage').filter((c) => c.body.reply_markup).length;
    const start = cards();
    const { code } = await bare.run(CRON);
    const sent = cards() - start;
    assert.equal(code, 'run_timeout');
    assert.ok(sent >= 1 && sent < 6, `${sent} Karten`);
    await sleep(2_000);
    // Eine Karte kann beim Abbruch schon unterwegs gewesen sein.
    assert.ok(cards() - start <= sent + 1, 'nach der Zeitgrenze läuft nichts weiter');
  } finally { scoreJobs.timeoutS = limit; }
});

test('Die Schlüssel der Börsen stehen in keinem Protokoll und in keinem Lauf-Schritt', async () => {
  await seeker('kern_lena');
  await rated(scores(4));
  const { log, rows } = collectLog();
  // Der echte Zugang lehnt die Adresse vor dem Verbinden ab; nur die offene Quelle antwortet.
  const real = makeHttp({ allow: [] }, { log, resolve: async () => [{ address: '127.0.0.1', family: 4 }] });
  const http: HttpClient = { request: (req) => (sourceOf(req) === 'bundesagentur' ? board.request(req) : real.request(req)) };
  const run = await cronBench({ db, admin }, m, { http, secrets: KEYS }).run(CRON);
  assert.equal(run.sent.length, 1);
  assert.deepEqual([...new Set(rows.map((r) => r.fields.host))].sort(), ['api.adzuna.com', 'jsearch.p.rapidapi.com']);
  const stored = await admin.many('SELECT to_jsonb(r) AS run, (SELECT jsonb_agg(to_jsonb(s)) FROM agent.run_steps s WHERE s.run_id = r.run_id) AS steps FROM agent.runs r');
  const kept = JSON.stringify([rows, run.rows, stored]);
  assert.ok(kept.includes('write_finished'), 'das Protokoll ist nicht leer');
  for (const key of Object.values(KEYS)) assert.ok(!kept.includes(key), key);
});

// ---- Markt-Zahlen -------------------------------------------------------------------------------------------------
test('Markt-Zahlen: Such-Paare, Adressen und Zahlen wie im gebauten Ablauf; ein Ausfall kostet nur sein Paar', async () => {
  await context('career_planning__kern_erika', { target_roles: [{ title: ' Töpfer/in & Glas ' }, { title: 'zweite' }], target_locations: ['Bad Musterstadt', 'zweiter'] });
  await context('career_planning__kern_lena', { target_roles: [{ title: 'Glaserin' }] });
  await context('career_planning__kern_max', { target_roles: [{ title: 'Glaserin' }], target_locations: ['Remote'] });
  await context('career_planning__kern_kim', { target_roles: [{ title: 'Weberin' }], target_locations: ['Musterstadt'] });
  const asked: Record<'built' | 'kern', HttpRequest[]> = { built: [], kern: [] };
  const reply = (side: keyof typeof asked, req: HttpRequest): JsonObject => {
    asked[side].push(req);
    if (new URL(req.url).searchParams.get('was') === 'Weberin') throw new KernError('http', 'http_timeout');
    // Kennt die Bundesagentur den Ort nicht, ist die Null keine Zahl.
    return new URL(req.url).searchParams.get('wo') === 'Remote' ? { maxErgebnisse: 0, woOutput: { suchmodus: 'UNGUELTIG' } } : { maxErgebnisse: 42, woOutput: { suchmodus: 'UMKREISSUCHE' } };
  };

  const nodes = builtNodes('career', 'agent.career.cron_refresh_market_signals');
  const pairs = await admin.one<JsonObject>(nodeOf(nodes, 'Load context').parameters.query!.replace(/^=/, ''));
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (...args: unknown[]) => Promise<{ json: { signals: JsonObject[] } }[]>;
  const helpers = { httpRequest: async (o: { url: string; headers: Record<string, string>; timeout: number }) => reply('built', { url: o.url, headers: o.headers, timeoutMs: o.timeout }) };
  const built = (await new AsyncFunction('$', nodeOf(nodes, 'Fetch market data').parameters.jsCode!).call({ helpers }, (from: string) => nodeView({ 'Load context': pairs! }, from)))[0]!.json;

  let written: JsonObject = {};
  const http = { request: async (req: HttpRequest) => { const body = reply('kern', req); return { status: 200, json: () => body }; } };
  const ran = await refreshSignals.run({ db, http, write: async (_to: unknown, p: JsonObject) => { written = p; return { ok: true, upserted: 2 }; } } as unknown as CronContext);

  // Die Datenbank ordnet die Paare je Abfrage anders.
  const sorted = (list: unknown[]) => list.map((v) => JSON.stringify(v)).sort();
  const read = (list: HttpRequest[]) => sorted(list.map(({ url, headers, timeoutMs }) => { const { origin, pathname, searchParams } = new URL(url); return [origin + pathname, [...searchParams].sort(), headers, timeoutMs]; }));
  assert.deepEqual(read(asked.kern), read(asked.built));
  assert.deepEqual(sorted(written.signals as JsonObject[]), sorted(built.signals));
  assert.deepEqual([asked.built.length, built.signals.map((s) => [s.primary, s.secondary, s.postings_count]).sort(), ran], [4, [['Glaserin', '', 42], ['Töpfer/in & Glas', 'Bad Musterstadt', 42]], { pairs: 4, upserted: 2 }]);
  // Gleich gelesen, verschieden geschrieben: das Leerzeichen.
  assert.deepEqual([asked.built, asked.kern].map((list) => list.flatMap(({ url }) => /Bad.*Musterstadt/.exec(url) ?? [])), [['Bad%20Musterstadt'], ['Bad+Musterstadt']]);
});
